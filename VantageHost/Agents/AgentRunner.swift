import CoreGraphics
import Foundation
import VantageCore
import os

/// Runs agents' tool calls on the desktop: decodes the arguments, asks the policy, waits for the
/// person or an approval when it must, takes the control lease, acts, and logs every call. Keeps
/// each agent's latest screenshot (its coordinates' meaning) and latest `read_ui` (its element ids).
actor AgentRunner {
    let hub: AgentHub
    let desktop: any AgentDesktop
    let log: AgentLog
    let reports: AgentReports
    let hostVersion: String
    private let logger = Logger(subsystem: "com.benjaminlevinson.vantage.host", category: "agents")

    /// Screenshot sizes: the long edge and the pixel count, standard and large.
    static let standardLimits = (longEdge: 1568.0, pixels: 1_150_000.0)
    static let largeLimits = (longEdge: 2576.0, pixels: 3_750_000.0)

    private struct Shot {
        var id: String
        var display: AgentDisplay
        /// Screenshot pixels per point.
        var scale: Double
        var size: CGSize
        var epoch: UInt64
        var image: Data
        var format: AgentImageFormat
    }

    private struct Tree {
        var app: AgentApp
        var windowTitle: String?
        var nodes: [String: AgentUINode]
    }

    private var shots: [UUID: Shot] = [:]
    private var trees: [UUID: Tree] = [:]
    private var shotCounter = 0

    init(hub: AgentHub, desktop: any AgentDesktop, log: AgentLog, reports: AgentReports, hostVersion: String) {
        self.hub = hub
        self.desktop = desktop
        self.log = log
        self.reports = reports
        self.hostVersion = hostVersion
    }

    /// The agent was removed or Agents turned off: forget what it saw.
    func forget(_ id: UUID) {
        shots[id] = nil
        trees[id] = nil
    }

    private struct Outcome: Error {
        var result: ToolResult
        var outcome: String
        var point: AgentPoint?
        var blocked = false
        var keptScreenshot: Data?

        static func ok(_ result: ToolResult, point: AgentPoint? = nil) -> Outcome { Outcome(result: result, outcome: "ok", point: point) }
        static func error(_ text: String) -> Outcome { Outcome(result: .error(text), outcome: "error") }
        static func refused(_ text: String, blocked: Bool = false) -> Outcome { Outcome(result: .error(text), outcome: "refused", blocked: blocked) }
        static func paused(_ reason: String) -> Outcome {
            Outcome(result: .json(["status": "paused", "reason": .string(reason)]), outcome: "paused")
        }
    }

    // MARK: Calls

    func call(agent id: UUID, tool: String, arguments: [String: JSONValue], client: MCPClientInfo?) async -> ToolResult {
        let started = ContinuousClock.now
        let personActive = hub.isPersonActive
        let command: AgentCommand
        var outcome: Outcome
        do {
            command = try AgentTools.parse(tool: tool, arguments: arguments)
        } catch {
            let message = (error as? AgentCommandError)?.message ?? "Those arguments don't fit \(tool)."
            outcome = Outcome(result: .error(message), outcome: "badArguments")
            await record(id, tool: tool, arguments: arguments, client: client, outcome: outcome, started: started, personActive: personActive)
            return outcome.result
        }
        let ignoresPause = command == .status || { if case .waitForApproval = command { true } else { false } }()
        switch await hub.begin(id, acting: command.isActing, capture: command.isCapture, ignoresPause: ignoresPause,
                               activity: Self.activity(command)) {
        case .gone:
            return .error("This agent was removed from Casement Host, or Agents is off on this Mac.")
        case .paused(let reason):
            outcome = .paused(reason)
            await record(id, tool: tool, arguments: arguments, client: client, outcome: outcome, started: started, personActive: personActive, began: false)
            return outcome.result
        case .slowDown(let message):
            outcome = Outcome(result: .error(message), outcome: "slowDown")
            await record(id, tool: tool, arguments: arguments, client: client, outcome: outcome, started: started, personActive: personActive, began: false)
            return outcome.result
        case .proceed(let record):
            outcome = await run(command, agent: record)
        }
        if Task.isCancelled { outcome.outcome = "cancelled" }
        await self.record(id, tool: tool, arguments: arguments, client: client, outcome: outcome, started: started, personActive: personActive)
        return outcome.result
    }

    private func record(_ id: UUID, tool: String, arguments: [String: JSONValue], client: MCPClientInfo?, outcome: Outcome,
                        started: ContinuousClock.Instant, personActive: Bool, began: Bool = true) async {
        let elapsed = ContinuousClock.now - started
        let record = await hub.agent(id)
        let entry = AgentLogEntry(time: .now, agentID: id, agent: record?.name ?? "Agent", client: client?.description,
                                  signer: record?.signer.map { "\($0.identifier) (\($0.vendor))" }, tool: tool,
                                  arguments: AgentLogEntry.redact(tool: tool, arguments), outcome: outcome.outcome,
                                  detail: String(outcome.result.text.prefix(300)),
                                  milliseconds: Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000),
                                  personActive: personActive)
        let keep = await hub.book.keepScreenshots ? outcome.keptScreenshot : nil
        await log.append(entry, screenshot: keep)
        if began { await hub.end(id, entry: entry, point: outcome.point, blocked: outcome.blocked) }
        // The app's own log: one line, ids only.
        logger.info("agent \(id, privacy: .public) \(tool, privacy: .public) → \(outcome.outcome, privacy: .public) in \(entry.milliseconds) ms")
    }

    /// The banner's line while a call runs.
    static func activity(_ command: AgentCommand) -> String {
        switch command {
        case .status: "Checking in"
        case .screenshot, .zoom: "Looking at the screen"
        case .readUI(let app, _, _, _, _): app.map { "Reading \($0)" } ?? "Reading the screen"
        case .listApps: "Looking at the apps"
        case .click: "Clicking"
        case .drag: "Dragging"
        case .scroll: "Scrolling"
        case .movePointer: "Pointing"
        case .typeText: "Typing"
        case .pressKeys(let chords, _, _): "Pressing \(chords.map(\.text).joined(separator: ", "))"
        case .open(let target, _):
            switch target {
            case .app(let name): "Opening \(name)"
            case .url(let url): "Opening \(url.host() ?? "a page")"
            case .file(let url): "Opening \(url.lastPathComponent)"
            }
        case .focus(let app, _): "Switching to \(app)"
        case .clipboard: "Using the clipboard"
        case .wait: "Waiting"
        case .waitForApproval: "Waiting for you"
        case .reportProblem: "Reporting a problem"
        }
    }

    private func run(_ command: AgentCommand, agent: AgentRecord) async -> Outcome {
        switch command {
        case .status: return await status(agent)
        case .screenshot(let display, let large, let format): return await screenshot(agent, display: display, large: large, format: format)
        case .zoom(let region, let screenshot): return await zoom(agent, region: region, screenshot: screenshot)
        case .readUI(let app, let window, let query, let maxNodes, let maxDepth):
            return await readUI(agent, app: app, window: window, query: query, maxNodes: maxNodes, maxDepth: maxDepth)
        case .listApps: return await listApps(agent)
        case .click(let aim, let button, let clicks, let modifiers, let screenshot):
            return await click(agent, aim: aim, button: button, clicks: clicks, modifiers: modifiers, screenshot: screenshot)
        case .drag(let path, let modifiers, let screenshot): return await drag(agent, path: path, modifiers: modifiers, screenshot: screenshot)
        case .scroll(let aim, let direction, let amount, let screenshot):
            return await scroll(agent, aim: aim, direction: direction, amount: amount, screenshot: screenshot)
        case .movePointer(let point, let screenshot): return await movePointer(agent, to: point, screenshot: screenshot)
        case .typeText(let text, let element, let replace, let app): return await typeText(agent, text, element: element, replace: replace, app: app)
        case .pressKeys(let chords, let repeatCount, let app): return await pressKeys(agent, chords, repeatCount: repeatCount, app: app)
        case .open(let target, let background): return await open(agent, target, background: background)
        case .focus(let app, let window): return await focus(agent, app: app, window: window)
        case .clipboard(let write): return await clipboard(agent, write: write)
        case .wait(let seconds, let until, let app): return await wait(agent, seconds: seconds, until: until, app: app)
        case .waitForApproval(let approval): return await waitForApproval(agent, approval)
        case .reportProblem(let summary, let details, let tool, let expected, let attach):
            return await report(agent, summary: summary, details: details, tool: tool, expected: expected, attachScreenshot: attach)
        }
    }

    // MARK: Looking

    private func status(_ agent: AgentRecord) async -> Outcome {
        let mac = await desktop.macState()
        let displays = await desktop.displays()
        let main = displays.first(where: \.isMain) ?? displays.first
        let paused = await hub.isPaused(agent.id)
        let approvals = await hub.pendingApprovals().filter { $0.agentID == agent.id }
        var screen: JSONValue = .null
        if let main {
            let size = Self.pixelSize(for: main.frame.size, large: false)
            screen = ["display": .string(main.name), "width": .number(size.width), "height": .number(size.height)]
        }
        let permissions = agent.permissions
        var reason: JSONValue = .null
        if paused { reason = "Paused by the Mac's owner until they resume." }
        else if hub.isPersonActive { reason = "The Mac's owner is using it; actions wait until they stop." }
        let value: JSONValue = [
            "agent": .string(agent.name),
            "permissions": ["open_apps_pages_documents": .string(permissions.openThings.rawValue), "use_clipboard": .bool(permissions.useClipboard),
                            "borrow_pointer": .bool(permissions.borrowPointer), "system_shortcuts": .bool(permissions.systemShortcuts),
                            "ask_every_action": .bool(permissions.askEveryAction), "other_apps": .string(agent.otherApps.rawValue)],
            "paused": .bool(paused || hub.isPersonActive),
            "paused_because": reason,
            "screen": screen,
            "approvals": .array(approvals.map { ["approval": .string($0.id), "title": .string($0.title)] }),
            "locked": .bool(mac.isLocked || mac.isScreenSaverRunning),
            "latest_screenshot": shots[agent.id].map { .string($0.id) } ?? .null,
        ]
        return .ok(.json(value))
    }

    static func pixelSize(for points: CGSize, large: Bool) -> CGSize {
        let limits = large ? largeLimits : standardLimits
        let scale = Self.scale(for: points, limits: limits)
        return CGSize(width: (points.width * scale).rounded(), height: (points.height * scale).rounded())
    }

    static func scale(for points: CGSize, limits: (longEdge: Double, pixels: Double)) -> Double {
        let longEdge = max(points.width, points.height)
        guard longEdge > 0 else { return 1 }
        return min(1, limits.longEdge / longEdge, (limits.pixels / (points.width * points.height)).squareRoot())
    }

    private func chooseDisplay(_ name: String?) async -> AgentDisplay? {
        let displays = await desktop.displays()
        guard let name else { return displays.first(where: \.isMain) ?? displays.first }
        return displays.first { String($0.id) == name || $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }
    }

    private func screenshot(_ agent: AgentRecord, display name: String?, large: Bool, format: AgentImageFormat) async -> Outcome {
        let mac = await desktop.macState()
        if case .refuse(let text) = await hub.decide(.look, agent: agent.id, mac: mac) { return .refused(text, blocked: true) }
        guard let display = await chooseDisplay(name) else {
            return .error("There's no display called \(name ?? "that"). Displays: \(await desktop.displays().map(\.name).joined(separator: ", ")).")
        }
        let size = Self.pixelSize(for: display.frame.size, large: large)
        let image: Data
        do {
            image = try await desktop.screenshot(display: display, region: nil, pixelSize: size, format: format)
        } catch {
            return .error(Self.message(error, otherwise: "Couldn't take a screenshot."))
        }
        shotCounter += 1
        let shot = Shot(id: "s\(shotCounter)", display: display, scale: size.width / display.frame.width, size: size,
                        epoch: await hub.screenEpoch, image: image, format: format)
        shots[agent.id] = shot
        let pointer = await desktop.pointerLocation()
        let front = await desktop.apps().first(where: \.isFront)
        var info: [String: JSONValue] = ["screenshot": .string(shot.id), "width": .number(size.width), "height": .number(size.height),
                                         "display": .string(display.name), "front_app": front.map { .string($0.name) } ?? .null,
                                         "paused": .bool(hub.isPersonActive)]
        if display.frame.contains(pointer) {
            let p = Self.toPixels(pointer, shot.display, shot.scale)
            info["pointer"] = [.number(p.x.rounded()), .number(p.y.rounded())]
        }
        var outcome = Outcome.ok(ToolResult(content: [.image(image, mimeType: format.mimeType), .text(JSONValue.object(info).compactText)], isError: false))
        outcome.keptScreenshot = format == .jpeg ? image : nil
        return outcome
    }

    private func zoom(_ agent: AgentRecord, region: CGRect, screenshot name: String?) async -> Outcome {
        guard let shot = shots[agent.id] else { return .error("Take a screenshot first.") }
        if let name, name != shot.id { return .error("That's not your latest screenshot (\(shot.id) is). Use its coordinates.") }
        let mac = await desktop.macState()
        if case .refuse(let text) = await hub.decide(.look, agent: agent.id, mac: mac) { return .refused(text, blocked: true) }
        let global = CGRect(x: shot.display.frame.minX + region.minX / shot.scale, y: shot.display.frame.minY + region.minY / shot.scale,
                            width: region.width / shot.scale, height: region.height / shot.scale).intersection(shot.display.frame)
        guard !global.isEmpty else { return .error("That region is outside the screenshot.") }
        // The region at up to twice its size in points (a Retina display's own pixels), within the limits.
        let wanted = CGSize(width: global.width * 2, height: global.height * 2)
        let fit = Self.scale(for: wanted, limits: Self.standardLimits)
        let size = CGSize(width: (wanted.width * fit).rounded(), height: (wanted.height * fit).rounded())
        do {
            let image = try await desktop.screenshot(display: shot.display, region: global, pixelSize: size, format: shot.format)
            let info: JSONValue = ["zoom_of": .string(shot.id), "region": .array([region.minX, region.minY, region.maxX, region.maxY].map { .number($0.rounded()) }),
                                   "width": .number(size.width), "height": .number(size.height),
                                   "note": "Coordinates stay those of the full screenshot."]
            return .ok(ToolResult(content: [.image(image, mimeType: shot.format.mimeType), .text(info.compactText)], isError: false))
        } catch {
            return .error(Self.message(error, otherwise: "Couldn't zoom."))
        }
    }

    /// Screenshot pixels for a global point.
    private static func toPixels(_ point: CGPoint, _ display: AgentDisplay, _ scale: Double) -> CGPoint {
        CGPoint(x: (point.x - display.frame.minX) * scale, y: (point.y - display.frame.minY) * scale)
    }

    /// The mapping `read_ui` and `list_apps` use: the latest screenshot's, or a standard one of
    /// the main display.
    private func mapping(for agent: UUID) async -> (display: AgentDisplay, scale: Double, shot: String?)? {
        if let shot = shots[agent] { return (shot.display, shot.scale, shot.id) }
        guard let main = await chooseDisplay(nil) else { return nil }
        return (main, Self.pixelSize(for: main.frame.size, large: false).width / main.frame.width, nil)
    }

    private func pixelFrame(_ frame: CGRect?, _ mapping: (display: AgentDisplay, scale: Double, shot: String?)?) -> String? {
        guard let frame, let mapping, frame.intersects(mapping.display.frame) else { return nil }
        let origin = Self.toPixels(frame.origin, mapping.display, mapping.scale)
        return "(\(Int(origin.x.rounded())),\(Int(origin.y.rounded())) \(Int((frame.width * mapping.scale).rounded()))×\(Int((frame.height * mapping.scale).rounded())))"
    }

    private func findApp(_ name: String?) async -> AgentApp? {
        let apps = await desktop.apps()
        guard let name else { return apps.first(where: \.isFront) }
        return apps.first { $0.bundleID?.caseInsensitiveCompare(name) == .orderedSame || $0.name.caseInsensitiveCompare(name) == .orderedSame }
            ?? apps.first { $0.name.localizedCaseInsensitiveContains(name) }
    }

    private func readUI(_ agent: AgentRecord, app name: String?, window: AgentWindowChoice, query: String?, maxNodes: Int, maxDepth: Int) async -> Outcome {
        let mac = await desktop.macState()
        if case .refuse(let text) = await hub.decide(.look, agent: agent.id, mac: mac) { return .refused(text, blocked: true) }
        guard let app = await findApp(name) else {
            return .error(name.map { "No running app called \($0). list_apps shows what's running." } ?? "No app is in front.")
        }
        if AgentPolicy.isNever(AgentAppTarget(bundleID: app.bundleID, name: app.name)) {
            return .refused("Agents can't read \(app.name). Casement keeps every agent out of security prompts, password managers and Casement itself.")
        }
        await hub.setActivity(agent.id, "Reading \(app.name)")
        let tree: AgentUITree
        do {
            tree = try await desktop.readUI(pid: app.pid, window: window, maxNodes: maxNodes, maxDepth: maxDepth)
        } catch {
            return .error(Self.message(error, otherwise: "Couldn't read \(app.name)'s interface."))
        }
        let target = AgentAppTarget(bundleID: app.bundleID, name: app.name, windowTitle: tree.windowTitle)
        if AgentPolicy.isNever(target) {
            return .refused("Agents can't read this part of \(app.name). Casement keeps every agent out of privacy and password settings.")
        }
        let mapping = await mapping(for: agent.id)
        var byID: [String: AgentUINode] = [:]
        var lines = ["\(app.name) — window \"\(tree.windowTitle ?? "untitled")\"\(app.isFront ? " [frontmost]" : "")"]
        lines.append(mapping?.shot.map { "Frames are pixels of screenshot \($0)." } ?? "Frames are pixels of a standard screenshot of the main display (none taken yet).")
        for (index, node) in tree.nodes.enumerated() {
            let id = "e\(index + 1)"
            byID[id] = node
            if let query, !query.isEmpty,
               ![node.role, node.label ?? "", node.value ?? ""].contains(where: { $0.localizedCaseInsensitiveContains(query) }) { continue }
            var line = String(repeating: "  ", count: min(node.depth, 12) + 1) + "\(id) \(node.role)"
            if let label = node.label, !label.isEmpty { line += " \"\(Self.cut(label, 120))\"" }
            if node.isSecure {
                line += " (hidden)"
            } else if let value = node.value, !value.isEmpty {
                line += " = \"\(Self.cut(value, 200))\""
            }
            if let frame = pixelFrame(node.frame, mapping) { line += " @ \(frame)" }
            if !node.isEnabled { line += " disabled" }
            if node.isFocused { line += " focused" }
            if !node.isSecure, !node.actions.isEmpty { line += " " + node.actions.map(\.word).joined(separator: ", ") }
            lines.append(line)
        }
        if tree.truncated { lines.append("(More elements than max_nodes; narrow it with query or window.)") }
        if let note = tree.note { lines.append(note) }
        trees[agent.id] = Tree(app: app, windowTitle: tree.windowTitle, nodes: byID)
        return .ok(.text(lines.joined(separator: "\n")))
    }

    private static func cut(_ text: String, _ limit: Int) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\"", with: "'")
        return flat.count > limit ? String(flat.prefix(limit)) + "…" : flat
    }

    private func listApps(_ agent: AgentRecord) async -> Outcome {
        let mac = await desktop.macState()
        if case .refuse(let text) = await hub.decide(.look, agent: agent.id, mac: mac) { return .refused(text, blocked: true) }
        let mapping = await mapping(for: agent.id)
        let apps = await desktop.apps().map { app -> JSONValue in
            let never = AgentPolicy.isNever(AgentAppTarget(bundleID: app.bundleID, name: app.name))
            var value: [String: JSONValue] = ["name": .string(app.name), "bundle_id": app.bundleID.map { .string($0) } ?? .null,
                                              "front": .bool(app.isFront), "hidden": .bool(app.isHidden)]
            if never {
                value["available"] = false
            } else {
                value["windows"] = .array(app.windows.prefix(20).map { window in
                    var w: [String: JSONValue] = ["title": .string(window.title)]
                    if let mapping, window.frame.intersects(mapping.display.frame) {
                        let origin = Self.toPixels(window.frame.origin, mapping.display, mapping.scale)
                        w["frame"] = .array([origin.x, origin.y, window.frame.width * mapping.scale, window.frame.height * mapping.scale].map { .number($0.rounded()) })
                    }
                    return .object(w)
                })
            }
            return .object(value)
        }
        return .ok(.json(.array(apps)))
    }

    // MARK: Acting

    private enum Go {
        case go
        case stop(Outcome)
    }

    /// The policy's answer, an approval if it asks, then the person and the lease. On `.go` the
    /// caller holds the control lease and must release it.
    private func gate(_ agent: AgentRecord, _ kind: AgentActionKind, idle: Duration?) async -> Go {
        let mac = await desktop.macState()
        switch await hub.decide(kind, agent: agent.id, mac: mac) {
        case .refuse(let text):
            return .stop(.refused(text, blocked: mac.isLocked || mac.isScreenSaverRunning || mac.isDisplayAsleep || mac.blockingPrompt != nil))
        case .ask(let ask):
            switch await hub.ask(agent.id, ask) {
            case .allowed:
                break
            case .denied:
                return .stop(Outcome(result: .error("The Mac's owner said no (\(ask.title)). Don't try another way; ask them or move on."), outcome: "denied"))
            case .pending(let id):
                return .stop(Outcome(result: .json(["status": "waiting_for_approval", "approval": .string(id),
                                                    "message": "The Mac's owner hasn't answered yet. Call wait_for_approval, then repeat this call if it's approved."]),
                                     outcome: "waiting"))
            }
        case .allow:
            break
        }
        if await hub.isPaused(agent.id) { return .stop(.paused("Paused by the Mac's owner. Stop and call status later.")) }
        if let idle, !(await hub.waitForPerson(idle: idle)) {
            return .stop(.paused("The Mac's owner is using it. Call status in a few seconds, then take a new screenshot."))
        }
        guard await hub.takeLease(agent.id) else { return .stop(.error("Another agent is using the Mac; try again shortly.")) }
        // The person may have come back while the lease was being taken.
        if let idle, !hub.personIdle(for: min(idle, hub.timing.resumeAfter)) {
            await hub.releaseLease(agent.id)
            return .stop(.paused("The Mac's owner is using it. Call status in a few seconds, then take a new screenshot."))
        }
        return .go
    }

    /// The agent's latest screenshot, if it still describes the screen.
    private func freshShot(_ agent: UUID, named name: String?) async -> Result<Shot, Outcome> {
        guard let shot = shots[agent] else { return .failure(.error("Take a screenshot first: coordinates are pixels of your latest one.")) }
        if let name, name != shot.id { return .failure(.error("That's not your latest screenshot (\(shot.id) is). Take a new one or use its coordinates.")) }
        if shot.epoch != (await hub.screenEpoch) {
            return .failure(.error("The Mac's owner used it since your screenshot, so the screen may have moved. Take a new screenshot first."))
        }
        let displays = await desktop.displays()
        guard let now = displays.first(where: { $0.id == shot.display.id }), now.frame == shot.display.frame else {
            return .failure(.error("The displays changed since your screenshot. Take a new one first."))
        }
        return .success(shot)
    }

    private func global(_ point: CGPoint, in shot: Shot) -> CGPoint? {
        guard point.x <= shot.size.width, point.y <= shot.size.height else { return nil }
        return CGPoint(x: shot.display.frame.minX + point.x / shot.scale, y: shot.display.frame.minY + point.y / shot.scale)
    }

    private static func agentPoint(_ global: CGPoint, _ display: AgentDisplay) -> AgentPoint {
        AgentPoint(displayID: display.id, x: global.x - display.frame.minX, y: global.y - display.frame.minY)
    }

    private func display(containing point: CGPoint) async -> AgentDisplay? {
        await desktop.displays().first { $0.frame.contains(point) }
    }

    private func node(_ agent: UUID, _ element: String) -> Result<(Tree, AgentUINode), Outcome> {
        guard let tree = trees[agent] else { return .failure(.error("Call read_ui first: element ids come from it.")) }
        guard let node = tree.nodes[element] else {
            return .failure(.error("There's no \(element) in your latest read_ui of \(tree.app.name). Call read_ui again."))
        }
        return .success((tree, node))
    }

    private static func target(_ tree: Tree) -> AgentAppTarget {
        AgentAppTarget(bundleID: tree.app.bundleID, name: tree.app.name, windowTitle: tree.windowTitle)
    }

    private static func name(_ node: AgentUINode) -> String {
        node.label.map { "“\(cut($0, 60))”" } ?? node.role
    }

    private func click(_ agent: AgentRecord, aim: AgentAim, button: PointerButton, clicks: Int, modifiers: KeyModifiers, screenshot: String?) async -> Outcome {
        switch aim {
        case .element(let element):
            let found: (Tree, AgentUINode)
            switch node(agent.id, element) {
            case .success(let value): found = value
            case .failure(let outcome): return outcome
            }
            let (tree, node) = found
            // A password field is out of bounds however it's reached (a click at its centre too).
            if node.isSecure { return .refused(AgentPolicy.secureText) }
            let action: AgentElementAction? = switch (button, clicks) {
            case (.left, 1) where modifiers.isEmpty: node.actions.contains(.press) ? .press : nil
            case (.right, 1): node.actions.contains(.showMenu) ? .showMenu : nil
            case (.left, 2): node.actions.contains(.confirm) ? .confirm : nil
            default: nil
            }
            guard let action else {
                // The element can't do it by itself: a pointer click at its centre.
                guard let frame = node.frame, let display = await display(containing: CGPoint(x: frame.midX, y: frame.midY)) else {
                    return .error("\(Self.name(node)) can't be pressed that way and has no place on screen to click.")
                }
                return await pointerClick(agent, at: CGPoint(x: frame.midX, y: frame.midY), on: display, button: button, clicks: clicks,
                                          modifiers: modifiers, label: "\(Self.name(node)) in \(tree.app.name)")
            }
            if case .stop(let outcome) = await gate(agent, .element(Self.target(tree), isSecure: node.isSecure), idle: hub.timing.resumeAfter) {
                return outcome
            }
            defer { Task { await hub.releaseLease(agent.id) } }
            let verb = action == .showMenu ? "Opened the menu of" : "Pressed"
            await hub.setActivity(agent.id, "\(action == .showMenu ? "Opening the menu of" : "Pressing") \(Self.name(node)) in \(tree.app.name)")
            do {
                try await desktop.perform(action, on: node.ref, value: nil)
            } catch {
                return .error(Self.message(error, otherwise: "\(Self.name(node)) didn't respond."))
            }
            let point = await pointFor(node.frame)
            return .ok(.text("\(verb) \(Self.name(node)) in \(tree.app.name)."), point: point)
        case .point(let point):
            let shot: Shot
            switch await freshShot(agent.id, named: screenshot) {
            case .success(let value): shot = value
            case .failure(let outcome): return outcome
            }
            guard let global = global(point, in: shot) else { return .error("That point is outside your screenshot (\(Int(shot.size.width))×\(Int(shot.size.height))).") }
            return await pointerClick(agent, at: global, on: shot.display, button: button, clicks: clicks, modifiers: modifiers, label: nil)
        }
    }

    private func pointFor(_ frame: CGRect?) async -> AgentPoint? {
        guard let frame else { return nil }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        guard let display = await display(containing: center) else { return nil }
        return Self.agentPoint(center, display)
    }

    /// Borrows the Mac's pointer for one call: puts it where the agent aims, acts, and puts it
    /// back. Gives up the moment the person touches anything.
    private func withPointer(_ agent: AgentRecord, at global: CGPoint, kind: AgentActionKind, keepPointer: Bool,
                             _ body: (any AgentInput, AgentDisplay) async -> Bool) async -> Outcome? {
        guard let display = await display(containing: global) else { return .error("That point isn't on any display.") }
        if case .stop(let outcome) = await gate(agent, kind, idle: hub.timing.idleBefore) { return outcome }
        defer { Task { await hub.releaseLease(agent.id) } }
        let input = desktop.input(for: display)
        let original = await desktop.pointerLocation()
        await hub.setPointerHolder(agent.id)
        await desktop.showLease(agentName: agent.name, color: agent.color)
        let finished = await body(input, display)
        input.releaseAll()
        if !keepPointer || !finished, let back = await self.display(containing: original) {
            // Put the pointer back where the person left it.
            hub.agentInput()
            desktop.input(for: back).pointer(PointerEvent(action: .move, x: Float(original.x - back.frame.minX), y: Float(original.y - back.frame.minY)))
        }
        await desktop.showLease(agentName: nil, color: agent.color)
        await hub.setPointerHolder(nil)
        if !finished {
            return .paused("The Mac's owner started using it, so the action stopped and the pointer went back. Call status in a few seconds, then take a new screenshot.")
        }
        return nil
    }

    private func local(_ global: CGPoint, _ display: AgentDisplay) -> (x: Float, y: Float) {
        (Float(global.x - display.frame.minX), Float(global.y - display.frame.minY))
    }

    private func appTarget(at global: CGPoint) async -> AgentAppTarget {
        let (app, title) = await desktop.app(at: global)
        return AgentAppTarget(bundleID: app?.bundleID, name: app?.name ?? "the desktop", windowTitle: title)
    }

    private func pointerClick(_ agent: AgentRecord, at global: CGPoint, on display: AgentDisplay, button: PointerButton, clicks: Int,
                              modifiers: KeyModifiers, label: String?) async -> Outcome {
        let target = await appTarget(at: global)
        await hub.setActivity(agent.id, "Clicking \(label ?? "in \(target.name)")", point: Self.agentPoint(global, display))
        let stopped = await withPointer(agent, at: global, kind: .pointer(target), keepPointer: false) { input, display in
            let p = local(global, display)
            hub.agentInput(for: .milliseconds(400 + 120 * clicks))
            input.pointer(PointerEvent(action: .move, x: p.x, y: p.y, modifiers: modifiers))
            try? await Task.sleep(for: .milliseconds(30))
            for count in 1...clicks {
                guard !hub.isPersonActive else { return false }
                input.pointer(PointerEvent(action: .down, button: button, x: p.x, y: p.y, clickCount: UInt8(count), modifiers: modifiers))
                try? await Task.sleep(for: .milliseconds(25))
                input.pointer(PointerEvent(action: .up, button: button, x: p.x, y: p.y, clickCount: UInt8(count), modifiers: modifiers))
                try? await Task.sleep(for: .milliseconds(60))
            }
            return true
        }
        if let stopped { return stopped }
        let what = clicks == 2 ? "Double-clicked" : clicks == 3 ? "Triple-clicked" : button == .right ? "Right-clicked" : "Clicked"
        return .ok(.text("\(what) \(label ?? "in \(target.name)"). The pointer went back where it was."), point: Self.agentPoint(global, display))
    }

    private func drag(_ agent: AgentRecord, path: [CGPoint], modifiers: KeyModifiers, screenshot: String?) async -> Outcome {
        let shot: Shot
        switch await freshShot(agent.id, named: screenshot) {
        case .success(let value): shot = value
        case .failure(let outcome): return outcome
        }
        let globals = path.compactMap { global($0, in: shot) }
        guard globals.count == path.count else { return .error("Part of that path is outside your screenshot.") }
        let target = await appTarget(at: globals[0])
        await hub.setActivity(agent.id, "Dragging in \(target.name)", point: Self.agentPoint(globals[0], shot.display))
        let stopped = await withPointer(agent, at: globals[0], kind: .pointer(target), keepPointer: false) { input, display in
            var p = local(globals[0], display)
            hub.agentInput(for: .milliseconds(600 + 200 * globals.count))
            input.pointer(PointerEvent(action: .move, x: p.x, y: p.y, modifiers: modifiers))
            try? await Task.sleep(for: .milliseconds(30))
            input.pointer(PointerEvent(action: .down, x: p.x, y: p.y, modifiers: modifiers))
            for (from, to) in zip(globals, globals.dropFirst()) {
                // About 60 moves a second, a few per segment.
                let steps = max(2, min(30, Int(hypot(to.x - from.x, to.y - from.y) / 20)))
                for step in 1...steps {
                    guard !hub.isPersonActive else { return false }
                    let t = Double(step) / Double(steps)
                    p = local(CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t), display)
                    input.pointer(PointerEvent(action: .move, x: p.x, y: p.y, modifiers: modifiers))
                    try? await Task.sleep(for: .milliseconds(16))
                }
            }
            input.pointer(PointerEvent(action: .up, x: p.x, y: p.y, modifiers: modifiers))
            return true
        }
        if let stopped { return stopped }
        return .ok(.text("Dragged through \(path.count) points in \(target.name)."), point: Self.agentPoint(globals.last!, shot.display))
    }

    private func scroll(_ agent: AgentRecord, aim: AgentAim, direction: AgentScrollDirection, amount: Int, screenshot: String?) async -> Outcome {
        var global: CGPoint
        var display: AgentDisplay
        switch aim {
        case .element(let element):
            let found: (Tree, AgentUINode)
            switch node(agent.id, element) {
            case .success(let value): found = value
            case .failure(let outcome): return outcome
            }
            let (tree, node) = found
            if node.isSecure { return .refused(AgentPolicy.secureText) }
            if node.actions.contains(.scrollToVisible) {
                if case .stop(let outcome) = await gate(agent, .element(Self.target(tree), isSecure: node.isSecure), idle: hub.timing.resumeAfter) { return outcome }
                defer { Task { await hub.releaseLease(agent.id) } }
                do { try await desktop.perform(.scrollToVisible, on: node.ref, value: nil) } catch {
                    return .error(Self.message(error, otherwise: "Couldn't scroll to \(Self.name(node))."))
                }
                return .ok(.text("Scrolled \(Self.name(node)) into view in \(tree.app.name)."), point: await pointFor(node.frame))
            }
            guard let frame = node.frame, let found = await self.display(containing: CGPoint(x: frame.midX, y: frame.midY)) else {
                return .error("\(Self.name(node)) has no place on screen to scroll at.")
            }
            global = CGPoint(x: frame.midX, y: frame.midY)
            display = found
        case .point(let point):
            switch await freshShot(agent.id, named: screenshot) {
            case .success(let shot):
                guard let mapped = self.global(point, in: shot) else { return .error("That point is outside your screenshot.") }
                global = mapped
                display = shot.display
            case .failure(let outcome): return outcome
            }
        }
        let target = await appTarget(at: global)
        await hub.setActivity(agent.id, "Scrolling in \(target.name)", point: Self.agentPoint(global, display))
        // Line units: up and left are positive.
        let (dx, dy): (Float, Float) = switch direction {
        case .up: (0, Float(amount))
        case .down: (0, -Float(amount))
        case .left: (Float(amount), 0)
        case .right: (-Float(amount), 0)
        }
        let stopped = await withPointer(agent, at: global, kind: .pointer(target), keepPointer: false) { input, display in
            let p = local(global, display)
            hub.agentInput(for: .milliseconds(500))
            input.pointer(PointerEvent(action: .move, x: p.x, y: p.y))
            try? await Task.sleep(for: .milliseconds(30))
            guard !hub.isPersonActive else { return false }
            input.scroll(ScrollEvent(phase: .none, isContinuous: false, deltaX: dx, deltaY: dy, x: p.x, y: p.y))
            try? await Task.sleep(for: .milliseconds(60))
            return true
        }
        if let stopped { return stopped }
        return .ok(.text("Scrolled \(direction.rawValue) \(amount) in \(target.name)."), point: Self.agentPoint(global, display))
    }

    private func movePointer(_ agent: AgentRecord, to point: CGPoint, screenshot: String?) async -> Outcome {
        let shot: Shot
        switch await freshShot(agent.id, named: screenshot) {
        case .success(let value): shot = value
        case .failure(let outcome): return outcome
        }
        guard let global = global(point, in: shot) else { return .error("That point is outside your screenshot.") }
        let target = await appTarget(at: global)
        await hub.setActivity(agent.id, "Pointing in \(target.name)", point: Self.agentPoint(global, shot.display))
        let stopped = await withPointer(agent, at: global, kind: .pointer(target), keepPointer: true) { input, display in
            let p = local(global, display)
            hub.agentInput()
            input.pointer(PointerEvent(action: .move, x: p.x, y: p.y))
            return true
        }
        if let stopped { return stopped }
        return .ok(.text("The pointer is over \(target.name) and stays there until the Mac's owner moves it."), point: Self.agentPoint(global, shot.display))
    }

    /// The app keys go to: the one named, which must be in front, or the front app.
    private func keyTarget(_ name: String?) async -> Result<AgentApp, Outcome> {
        guard let front = await desktop.apps().first(where: \.isFront) else { return .failure(.error("No app is in front.")) }
        guard let name else { return .success(front) }
        guard let named = await findApp(name) else { return .failure(.error("No running app called \(name). list_apps shows what's running.")) }
        guard named.pid == front.pid else {
            return .failure(.error("\(named.name) isn't in front (\(front.name) is). Call focus first, or give an element id from read_ui."))
        }
        return .success(front)
    }

    private func typeText(_ agent: AgentRecord, _ text: String, element: String?, replace: Bool, app: String?) async -> Outcome {
        if let element {
            let found: (Tree, AgentUINode)
            switch node(agent.id, element) {
            case .success(let value): found = value
            case .failure(let outcome): return outcome
            }
            let (tree, node) = found
            if case .stop(let outcome) = await gate(agent, .element(Self.target(tree), isSecure: node.isSecure), idle: hub.timing.resumeAfter) { return outcome }
            defer { Task { await hub.releaseLease(agent.id) } }
            await hub.setActivity(agent.id, "Typing in \(Self.name(node)) in \(tree.app.name)")
            if node.actions.contains(.setValue) {
                let value = replace ? text : (node.value ?? "") + text
                do { try await desktop.perform(.setValue, on: node.ref, value: value) } catch {
                    return .error(Self.message(error, otherwise: "\(Self.name(node)) didn't take the text."))
                }
                // The tree now knows the new value, for a second type_text into the same field.
                trees[agent.id]?.nodes[element]?.value = value
                return .ok(.text("\(replace ? "Set" : "Added to") \(Self.name(node)) in \(tree.app.name): \(text.count) characters."),
                           point: await pointFor(node.frame))
            }
            // A field that can't be set directly: focus it, then type at the front app.
            guard node.actions.contains(.focus), tree.app.isFront else {
                return .error("\(Self.name(node)) can't take text directly. Click it (with focus first if \(tree.app.name) isn't in front), then type_text without element.")
            }
            do { try await desktop.perform(.focus, on: node.ref, value: nil) } catch {
                return .error(Self.message(error, otherwise: "Couldn't focus \(Self.name(node))."))
            }
            if (await desktop.macState()).isSecureInputOn { return .refused(AgentPolicy.secureText) }
            guard await typeKeys(agent, text) else {
                return .paused("The Mac's owner started typing, so the agent stopped. Call status in a few seconds.")
            }
            return .ok(.text("Typed \(text.count) characters into \(Self.name(node)) in \(tree.app.name)."), point: await pointFor(node.frame))
        }
        let front: AgentApp
        switch await keyTarget(app) {
        case .success(let value): front = value
        case .failure(let outcome): return outcome
        }
        let target = AgentAppTarget(bundleID: front.bundleID, name: front.name, windowTitle: front.windows.first?.title)
        if case .stop(let outcome) = await gate(agent, .keys(target, chord: .app), idle: hub.timing.resumeAfter) { return outcome }
        defer { Task { await hub.releaseLease(agent.id) } }
        await hub.setActivity(agent.id, "Typing in \(front.name)")
        guard await typeKeys(agent, text) else {
            return .paused("The Mac's owner started typing, so the agent stopped. Call status in a few seconds.")
        }
        return .ok(.text("Typed \(text.count) characters into \(front.name)."))
    }

    /// Types at the front app through the session input path, a little at a time, stopping the
    /// moment the person does anything. Long text is pasted when the agent may use the clipboard
    /// (the clipboard is put back).
    private func typeKeys(_ agent: AgentRecord, _ text: String) async -> Bool {
        guard let display = await chooseDisplay(nil) else { return false }
        let input = desktop.input(for: display)
        if text.count > 200, agent.permissions.useClipboard {
            let previous = await desktop.readClipboard()
            await desktop.writeClipboard(text)
            hub.agentInput(for: .milliseconds(500))
            input.key(KeyEvent(keyCode: 0x09, isDown: true, modifiers: .command))
            input.key(KeyEvent(keyCode: 0x09, isDown: false, modifiers: .command))
            try? await Task.sleep(for: .milliseconds(300))
            if let old = previous.text, !previous.isConcealed { await desktop.writeClipboard(old) }
            return true
        }
        var rest = Substring(text)
        while !rest.isEmpty {
            guard !hub.isPersonActive, !Task.isCancelled else { input.releaseAll(); return false }
            let chunk = rest.prefix(16)
            rest = rest.dropFirst(chunk.count)
            hub.agentInput(for: .milliseconds(200))
            input.type(String(chunk))
            try? await Task.sleep(for: .milliseconds(Int64(8 * chunk.count)))
        }
        return true
    }

    private func pressKeys(_ agent: AgentRecord, _ chords: [AgentChord], repeatCount: Int, app: String?) async -> Outcome {
        let front: AgentApp
        switch await keyTarget(app) {
        case .success(let value): front = value
        case .failure(let outcome): return outcome
        }
        let kinds = chords.map(\.kind)
        let kind: AgentChord.Kind = kinds.contains(.forbidden) ? .forbidden : kinds.contains(.system) ? .system : .app
        let target = AgentAppTarget(bundleID: front.bundleID, name: front.name, windowTitle: front.windows.first?.title)
        if case .stop(let outcome) = await gate(agent, .keys(target, chord: kind), idle: hub.timing.resumeAfter) { return outcome }
        defer { Task { await hub.releaseLease(agent.id) } }
        await hub.setActivity(agent.id, "Pressing \(chords.map(\.text).joined(separator: ", ")) in \(front.name)")
        guard let display = await chooseDisplay(nil) else { return .error("There's no display.") }
        let input = desktop.input(for: display)
        for _ in 0..<repeatCount {
            for chord in chords {
                guard !hub.isPersonActive, !Task.isCancelled else {
                    input.releaseAll()
                    return .paused("The Mac's owner started using it, so the keys stopped. Call status in a few seconds.")
                }
                hub.agentInput(for: .milliseconds(300))
                input.key(KeyEvent(keyCode: chord.keyCode, isDown: true, modifiers: chord.modifiers))
                try? await Task.sleep(for: .milliseconds(20))
                input.key(KeyEvent(keyCode: chord.keyCode, isDown: false, modifiers: chord.modifiers))
                try? await Task.sleep(for: .milliseconds(40))
            }
        }
        input.releaseAll()
        return .ok(.text("Pressed \(chords.map(\.text).joined(separator: ", "))\(repeatCount > 1 ? " \(repeatCount) times" : "") in \(front.name)."))
    }

    private func open(_ agent: AgentRecord, _ target: AgentOpenTarget, background: Bool) async -> Outcome {
        if case .file(let url) = target, !FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
            return .error("There's no file at \(url.path(percentEncoded: false)).")
        }
        guard let handler = await desktop.handler(for: target) else { return .error("Nothing on this Mac opens that.") }
        let what: String = switch target {
        case .app: handler.name
        case .url(let url): url.scheme == "mailto" ? "an email in \(handler.name)" : "\(url.host() ?? "a page") in \(handler.name)"
        case .file(let url): "\(url.lastPathComponent) in \(handler.name)"
        }
        let app = AgentAppTarget(bundleID: handler.bundleID, name: handler.name)
        if case .stop(let outcome) = await gate(agent, .open(app, what: what), idle: background ? nil : hub.timing.idleBefore) { return outcome }
        defer { Task { await hub.releaseLease(agent.id) } }
        await hub.setActivity(agent.id, "Opening \(what)")
        do {
            let result = try await desktop.open(target, activate: !background)
            return .ok(.text(result))
        } catch {
            return .error(Self.message(error, otherwise: "Couldn't open \(what)."))
        }
    }

    private func focus(_ agent: AgentRecord, app name: String, window: String?) async -> Outcome {
        guard let app = await findApp(name) else { return .error("No running app called \(name). Open it first.") }
        let target = AgentAppTarget(bundleID: app.bundleID, name: app.name, windowTitle: window ?? app.windows.first?.title)
        if case .stop(let outcome) = await gate(agent, .focus(target), idle: hub.timing.idleBefore) { return outcome }
        defer { Task { await hub.releaseLease(agent.id) } }
        await hub.setActivity(agent.id, "Switching to \(app.name)")
        do {
            try await desktop.activate(pid: app.pid)
            if let window, let ref = try? await desktop.readUI(pid: app.pid, window: .title(window), maxNodes: 1, maxDepth: 1).nodes.first?.ref {
                try? await desktop.perform(.raise, on: ref, value: nil)
            }
        } catch {
            return .error(Self.message(error, otherwise: "\(app.name) didn't come forward."))
        }
        return .ok(.text("\(app.name) is in front."))
    }

    private func clipboard(_ agent: AgentRecord, write: String?) async -> Outcome {
        if let write {
            if case .stop(let outcome) = await gate(agent, .clipboardWrite, idle: hub.timing.resumeAfter) { return outcome }
            defer { Task { await hub.releaseLease(agent.id) } }
            await desktop.writeClipboard(write)
            return .ok(.text("The clipboard holds your text (\(write.count) characters)."))
        }
        let mac = await desktop.macState()
        switch await hub.decide(.clipboardRead, agent: agent.id, mac: mac) {
        case .refuse(let text): return .refused(text)
        case .ask(let ask):
            switch await hub.ask(agent.id, ask) {
            case .allowed: break
            case .denied: return Outcome(result: .error("The Mac's owner said no."), outcome: "denied")
            case .pending(let id): return Outcome(result: .json(["status": "waiting_for_approval", "approval": .string(id)]), outcome: "waiting")
            }
        case .allow: break
        }
        let clip = await desktop.readClipboard()
        if clip.isConcealed { return .refused("The clipboard holds something a password manager marked private, so agents can't read it.") }
        guard let text = clip.text else { return .ok(.text("The clipboard has no text.")) }
        return .ok(.text(String(text.prefix(20_000))))
    }

    private func wait(_ agent: AgentRecord, seconds: Double, until: AgentWaitCondition?, app: String?) async -> Outcome {
        let deadline = ContinuousClock.now + .milliseconds(Int64(seconds * 1000))
        let started = ContinuousClock.now
        func elapsed() -> String { String(format: "%.1f s", Double((ContinuousClock.now - started).components.attoseconds) / 1e18 + Double((ContinuousClock.now - started).components.seconds)) }
        switch until {
        case nil:
            try? await Task.sleep(until: deadline, clock: .continuous)
            return .ok(.text("Waited \(elapsed())."))
        case .screenChanges:
            guard let display = await chooseDisplay(nil) else { return .error("There's no display.") }
            let small = CGSize(width: 64, height: max(1, (64 * display.frame.height / display.frame.width).rounded()))
            let first = try? await desktop.screenshot(display: display, region: nil, pixelSize: small, format: .png)
            while ContinuousClock.now < deadline, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                let next = try? await desktop.screenshot(display: display, region: nil, pixelSize: small, format: .png)
                if next != first { return .ok(.text("The screen changed after \(elapsed()).")) }
            }
            return .ok(.text("The screen didn't change in \(elapsed())."))
        case .appReady:
            guard let app else { return .error("wait until app_ready needs app.") }
            while ContinuousClock.now < deadline, !Task.isCancelled {
                if let found = await findApp(app), !found.windows.isEmpty { return .ok(.text("\(found.name) is ready (after \(elapsed())).")) }
                try? await Task.sleep(for: .milliseconds(500))
            }
            return .ok(.text("\(app) wasn't ready after \(elapsed())."))
        }
    }

    private func waitForApproval(_ agent: AgentRecord, _ approval: String) async -> Outcome {
        switch await hub.waitForApproval(agent.id, approval: approval) {
        case nil: return .error("No approval \(approval) is waiting: it was answered, expired, or isn't yours.")
        case .allowed?: return Outcome(result: .text("Approved. Make the same call again now."), outcome: "approved")
        case .denied?: return Outcome(result: .error("The Mac's owner said no. Don't try another way; ask them or move on."), outcome: "denied")
        case .pending(let id)?:
            return Outcome(result: .json(["status": "waiting_for_approval", "approval": .string(id),
                                          "message": "Still not answered. Wait again, or carry on with something else."]), outcome: "waiting")
        }
    }

    private func report(_ agent: AgentRecord, summary: String, details: String, tool: String?, expected: String?, attachScreenshot: Bool) async -> Outcome {
        guard await hub.book.reportsAllowed else { return .refused("Agent reports are off on this Mac.") }
        let recent = await log.entries(agent: agent.id, limit: 20).reversed().map { entry in
            "\(entry.time.formatted(date: .omitted, time: .standard)) \(entry.summary)\(entry.outcome == "ok" ? "" : " — \(entry.detail ?? "")")"
        }
        let front = await desktop.apps().first(where: \.isFront)
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let report = AgentReport(id: UUID(), agentID: agent.id, agentName: agent.name, client: agent.client?.description, created: .now,
                                 summary: summary, details: details, tool: tool, expected: expected, recentCalls: Array(recent),
                                 macOSVersion: "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)",
                                 hostVersion: hostVersion, frontApp: front?.name, hasScreenshot: false, isRead: false)
        let image = attachScreenshot ? shots[agent.id].flatMap { $0.format == .jpeg ? $0.image : nil } : nil
        if let problem = await reports.file(report, screenshot: image) { return .refused(problem) }
        await hub.reportsChanged()
        return .ok(.text("Thanks. The report is on the Mac for its owner to read and send."))
    }

    private static func message(_ error: any Error, otherwise: String) -> String {
        if case AgentDesktopError.failed(let text) = error { return text }
        return otherwise
    }
}
