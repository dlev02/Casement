import CoreGraphics
import Foundation
import VantageCore

/// Where an action aims: an element from `read_ui`, or a point in the latest screenshot.
nonisolated enum AgentAim: Sendable, Equatable {
    case element(String)
    case point(CGPoint)
}

nonisolated enum AgentScrollDirection: String, Sendable, CaseIterable {
    case up, down, left, right
}

nonisolated enum AgentWaitCondition: String, Sendable {
    case screenChanges = "screen_changes"
    case appReady = "app_ready"
}

/// One tool call, decoded and checked.
nonisolated enum AgentCommand: Sendable, Equatable {
    case status
    case screenshot(display: String?, large: Bool, format: AgentImageFormat)
    case zoom(region: CGRect, screenshot: String?)
    case readUI(app: String?, window: AgentWindowChoice, query: String?, maxNodes: Int, maxDepth: Int)
    case listApps
    case click(AgentAim, button: PointerButton, clicks: Int, modifiers: KeyModifiers, screenshot: String?)
    case drag(path: [CGPoint], modifiers: KeyModifiers, screenshot: String?)
    case scroll(AgentAim, direction: AgentScrollDirection, amount: Int, screenshot: String?)
    case movePointer(CGPoint, screenshot: String?)
    case typeText(String, element: String?, replace: Bool, app: String?)
    case pressKeys([AgentChord], repeatCount: Int, app: String?)
    case open(AgentOpenTarget, background: Bool)
    case focus(app: String, window: String?)
    case clipboard(write: String?)
    case wait(seconds: Double, until: AgentWaitCondition?, app: String?)
    case waitForApproval(String)
    case reportProblem(summary: String, details: String, tool: String?, expected: String?, attachScreenshot: Bool)

    /// Changes something on the Mac (rather than looking or waiting).
    var isActing: Bool {
        switch self {
        case .status, .screenshot, .zoom, .readUI, .listApps, .wait, .waitForApproval, .reportProblem: false
        case .clipboard(let write): write != nil
        default: true
        }
    }

    /// Takes a picture (rate-limited as screenshots).
    var isCapture: Bool {
        switch self {
        case .screenshot, .zoom: true
        default: false
        }
    }
}

nonisolated struct AgentCommandError: Error, Equatable {
    var message: String
}

/// The tools the endpoint lists, and how their arguments are read.
nonisolated enum AgentTools {
    static let instructions = """
    Casement lets you see and use this Mac while its owner watches. Start with read_ui or screenshot. Prefer element ids from read_ui over coordinates: they work without taking the owner's pointer. Coordinates are pixels in your latest screenshot. If a call says you're paused or waiting for approval, stop and call status later; never try to work around it. If something doesn't work, call report_problem.
    """

    private static let point: JSONValue = ["type": "array", "items": ["type": "number"], "minItems": 2, "maxItems": 2,
                                           "description": "[x, y] in pixels of your latest screenshot, from its top left."]
    private static let screenshotRef: JSONValue = ["type": "string", "description": "The screenshot id you aimed at (optional; a stale one fails)."]
    private static let element: JSONValue = ["type": "string", "description": "An element id from your latest read_ui, such as \"e12\"."]
    private static let appArg: JSONValue = ["type": "string", "description": "App name or bundle id."]

    private static func tool(_ name: String, _ title: String, _ description: String, properties: [String: JSONValue] = [:],
                             required: [String] = [], readOnly: Bool = false, destructive: Bool = false) -> JSONValue {
        var schema: [String: JSONValue] = ["type": "object", "properties": .object(properties), "additionalProperties": false]
        if !required.isEmpty { schema["required"] = .array(required.map { .string($0) }) }
        var annotations: [String: JSONValue] = ["title": .string(title)]
        if readOnly { annotations["readOnlyHint"] = true } else {
            annotations["destructiveHint"] = .bool(destructive)
            annotations["openWorldHint"] = false
        }
        return ["name": .string(name), "title": .string(title), "description": .string(description),
                "inputSchema": .object(schema), "annotations": .object(annotations)]
    }

    static let definitions: [JSONValue] = [
        tool("status", "Status", "Your name, your permissions, whether you're paused and why, the screen you work on, approvals waiting, and whether the Mac is locked.", readOnly: true),
        tool("screenshot", "Take a screenshot", "A picture of the screen you work on (the main display unless you name another). Coordinates in other tools are pixels of the latest one. Take a new one after you've been paused.",
             properties: ["display": ["type": "string", "description": "Display name or id."],
                          "size": ["type": "string", "enum": ["standard", "large"]],
                          "format": ["type": "string", "enum": ["jpeg", "png"]]], readOnly: true),
        tool("zoom", "Zoom in", "A closer picture of a region of your latest screenshot. Coordinates stay those of the full screenshot.",
             properties: ["region": ["type": "array", "items": ["type": "number"], "minItems": 4, "maxItems": 4,
                                     "description": "[x0, y0, x1, y1] in pixels of your latest screenshot."],
                          "screenshot": screenshotRef], required: ["region"], readOnly: true),
        tool("read_ui", "Read the interface", "An outline of one app's accessibility tree: each control's id, role, label, value, frame (in screenshot pixels) and what it can do. Use the ids with click, type_text and scroll; they work without taking the owner's pointer. Ids last until your next read_ui.",
             properties: ["app": appArg, "window": ["type": "string", "description": "\"front\" (default), a window index from 0, or a window title."],
                          "query": ["type": "string", "description": "Only elements whose role or label contains this."],
                          "max_nodes": ["type": "integer", "minimum": 10, "maximum": 1500],
                          "max_depth": ["type": "integer", "minimum": 1, "maximum": 25]], readOnly: true),
        tool("list_apps", "List apps", "Running apps (name, bundle id, front, hidden) and their windows (title and frame in screenshot pixels).", readOnly: true),
        tool("click", "Click", "Press an element (preferred), or click at a point with the Mac's pointer, which waits until nobody is using it and puts it back afterwards.",
             properties: ["element": element, "coordinate": point,
                          "button": ["type": "string", "enum": ["left", "right", "middle"]],
                          "clicks": ["type": "integer", "minimum": 1, "maximum": 3],
                          "modifiers": ["type": "string", "description": "Held keys, such as \"cmd+shift\"."],
                          "screenshot": screenshotRef]),
        tool("drag", "Drag", "Drag along a path with the Mac's pointer (left button), from the first point to the last.",
             properties: ["path": ["type": "array", "items": point, "minItems": 2, "maxItems": 20],
                          "modifiers": ["type": "string"], "screenshot": screenshotRef], required: ["path"]),
        tool("scroll", "Scroll", "Scroll an element into view, or scroll at a point with the Mac's pointer.",
             properties: ["element": element, "coordinate": point,
                          "scroll_direction": ["type": "string", "enum": ["up", "down", "left", "right"]],
                          "scroll_amount": ["type": "integer", "minimum": 1, "maximum": 25, "description": "Wheel clicks (default 3)."],
                          "screenshot": screenshotRef], required: ["scroll_direction"]),
        tool("move_pointer", "Hover", "Move the Mac's pointer to a point and leave it there (to show a tooltip or a hover menu).",
             properties: ["coordinate": point, "screenshot": screenshotRef], required: ["coordinate"]),
        tool("type_text", "Type text", "Put text into an element (setting its value, no keys), or type it into the app in front. Never into password fields.",
             properties: ["text": ["type": "string", "maxLength": 2000], "element": element,
                          "replace": ["type": "boolean", "description": "With element: replace its text rather than add to it."],
                          "app": appArg], required: ["text"], destructive: true),
        tool("press_keys", "Press keys", "Press a key or shortcut in the app in front, such as \"cmd+s\", \"return\" or \"ctrl+left\"; an array runs in order.",
             properties: ["keys": ["oneOf": [["type": "string"], ["type": "array", "items": ["type": "string"], "minItems": 1, "maxItems": 20]]],
                          "repeat": ["type": "integer", "minimum": 1, "maximum": 20], "app": appArg], required: ["keys"], destructive: true),
        tool("open", "Open", "Open an app, a web page (http, https or mailto) or a file (absolute path). In the background unless background is false.",
             properties: ["app": appArg, "url": ["type": "string"], "file": ["type": "string"],
                          "background": ["type": "boolean"]]),
        tool("focus", "Bring an app forward", "Bring an app (and a window) to the front, for keys that must go to it. Waits until nobody is using the Mac.",
             properties: ["app": appArg, "window": ["type": "string", "description": "Window title."]], required: ["app"]),
        tool("clipboard", "Clipboard", "Read or write the clipboard's plain text, if the owner allows it.",
             properties: ["action": ["type": "string", "enum": ["read", "write"]], "text": ["type": "string", "maxLength": 20000]],
             required: ["action"]),
        tool("wait", "Wait", "Wait up to 30 seconds, or until the screen changes or an app is ready.",
             properties: ["seconds": ["type": "number", "minimum": 0.1, "maximum": 30],
                          "until": ["type": "string", "enum": ["screen_changes", "app_ready"]], "app": appArg],
             required: ["seconds"], readOnly: true),
        tool("wait_for_approval", "Wait for approval", "Wait up to 45 seconds for the owner's answer to an approval a previous call returned.",
             properties: ["approval": ["type": "string"]], required: ["approval"], readOnly: true),
        tool("report_problem", "Report a problem", "Tell the Mac's owner something didn't work as expected, so Casement can get better. Stays on the Mac until the owner reads and sends it.",
             properties: ["summary": ["type": "string", "maxLength": 200], "details": ["type": "string", "maxLength": 8000],
                          "tool": ["type": "string"], "expected": ["type": "string", "maxLength": 2000],
                          "attach_screenshot": ["type": "boolean"]], required: ["summary", "details"], readOnly: true),
    ]

    static let names: Set<String> = Set(definitions.compactMap { $0["name"]?.stringValue })

    // MARK: Arguments

    static func parse(tool name: String, arguments: [String: JSONValue]) throws -> AgentCommand {
        guard let definition = definitions.first(where: { $0["name"]?.stringValue == name }) else {
            throw AgentCommandError(message: "There's no tool named \(name).")
        }
        let allowed = Set(definition["inputSchema"]?["properties"]?.objectValue?.keys.map { $0 } ?? [])
        if let extra = arguments.keys.first(where: { !allowed.contains($0) }) {
            throw AgentCommandError(message: "\(name) doesn't take \(extra).")
        }
        let a = Arguments(values: arguments, tool: name)
        switch name {
        case "status": return .status
        case "screenshot":
            let size = try a.string("size", in: ["standard", "large"])
            let format = try a.string("format", in: ["jpeg", "png"])
            return .screenshot(display: try a.string("display"), large: size == "large", format: format == "png" ? .png : .jpeg)
        case "zoom":
            let r = try a.numbers("region", count: 4)
            guard r[2] > r[0], r[3] > r[1] else { throw AgentCommandError(message: "region needs x1 > x0 and y1 > y0.") }
            return .zoom(region: CGRect(x: r[0], y: r[1], width: r[2] - r[0], height: r[3] - r[1]), screenshot: try a.string("screenshot"))
        case "read_ui":
            let window: AgentWindowChoice
            switch try a.string("window") {
            case nil, "front": window = .front
            case let value? where Int(value) != nil: window = .index(Int(value)!)
            case let value?: window = .title(value)
            }
            return .readUI(app: try a.string("app"), window: window, query: try a.string("query"),
                           maxNodes: try a.int("max_nodes", in: 10...1500) ?? 300, maxDepth: try a.int("max_depth", in: 1...25) ?? 25)
        case "list_apps": return .listApps
        case "click":
            let aim = try a.aim(required: true)!
            let button: PointerButton = switch try a.string("button", in: ["left", "right", "middle"]) {
            case "right": .right
            case "middle": .middle
            default: .left
            }
            return .click(aim, button: button, clicks: try a.int("clicks", in: 1...3) ?? 1, modifiers: try a.modifiers("modifiers"),
                          screenshot: try a.string("screenshot"))
        case "drag":
            guard let raw = arguments["path"]?.arrayValue, (2...20).contains(raw.count) else {
                throw AgentCommandError(message: "path needs 2 to 20 points.")
            }
            let path = try raw.map { try Arguments.point($0, name: "path") }
            return .drag(path: path, modifiers: try a.modifiers("modifiers"), screenshot: try a.string("screenshot"))
        case "scroll":
            let direction = AgentScrollDirection(rawValue: try a.string("scroll_direction", in: AgentScrollDirection.allCases.map(\.rawValue)) ?? "")
            guard let direction else { throw AgentCommandError(message: "scroll needs scroll_direction.") }
            return .scroll(try a.aim(required: true)!, direction: direction, amount: try a.int("scroll_amount", in: 1...25) ?? 3,
                           screenshot: try a.string("screenshot"))
        case "move_pointer":
            guard let coordinate = arguments["coordinate"] else { throw AgentCommandError(message: "move_pointer needs coordinate.") }
            return .movePointer(try Arguments.point(coordinate, name: "coordinate"), screenshot: try a.string("screenshot"))
        case "type_text":
            guard let text = try a.string("text"), !text.isEmpty else { throw AgentCommandError(message: "type_text needs text.") }
            guard text.count <= 2000 else { throw AgentCommandError(message: "type_text takes at most 2000 characters per call.") }
            return .typeText(text, element: try a.string("element"), replace: try a.bool("replace") ?? false, app: try a.string("app"))
        case "press_keys":
            let names: [String]
            if let one = arguments["keys"]?.stringValue { names = [one] }
            else if let many = arguments["keys"]?.arrayValue, (1...20).contains(many.count), many.allSatisfy({ $0.stringValue != nil }) {
                names = many.compactMap(\.stringValue)
            } else { throw AgentCommandError(message: "keys needs a string such as \"cmd+s\", or an array of 1 to 20 of them.") }
            let chords = try names.map { name throws -> AgentChord in
                switch AgentChord.parse(name) {
                case .success(let chord): return chord
                case .failure(let error): throw AgentCommandError(message: "Couldn't read \"\(error.part)\" in \"\(name)\". Use names like cmd, shift, ctrl, opt with a key: \"cmd+shift+t\", \"return\", \"left\", \"f5\".")
                }
            }
            return .pressKeys(chords, repeatCount: try a.int("repeat", in: 1...20) ?? 1, app: try a.string("app"))
        case "open":
            let app = try a.string("app"), url = try a.string("url"), file = try a.string("file")
            let given = [app, url, file].compactMap { $0 }
            guard given.count == 1 else { throw AgentCommandError(message: "open takes exactly one of app, url or file.") }
            let target: AgentOpenTarget
            if let app { target = .app(app) }
            else if let url {
                guard let parsed = URL(string: url), let scheme = parsed.scheme?.lowercased(), ["http", "https", "mailto"].contains(scheme) else {
                    throw AgentCommandError(message: "open only takes http, https and mailto addresses.")
                }
                target = .url(parsed)
            } else {
                guard let file, file.hasPrefix("/") else { throw AgentCommandError(message: "file needs an absolute path.") }
                target = .file(URL(fileURLWithPath: file).standardizedFileURL)
            }
            return .open(target, background: try a.bool("background") ?? true)
        case "focus":
            guard let app = try a.string("app") else { throw AgentCommandError(message: "focus needs app.") }
            return .focus(app: app, window: try a.string("window"))
        case "clipboard":
            switch try a.string("action", in: ["read", "write"]) {
            case "read": return .clipboard(write: nil)
            case "write":
                guard let text = try a.string("text") else { throw AgentCommandError(message: "clipboard write needs text.") }
                return .clipboard(write: text)
            default: throw AgentCommandError(message: "clipboard needs action read or write.")
            }
        case "wait":
            guard let seconds = arguments["seconds"]?.doubleValue, (0.1...30).contains(seconds) else {
                throw AgentCommandError(message: "wait needs seconds from 0.1 to 30.")
            }
            let until = try a.string("until", in: ["screen_changes", "app_ready"]).flatMap(AgentWaitCondition.init(rawValue:))
            return .wait(seconds: seconds, until: until, app: try a.string("app"))
        case "wait_for_approval":
            guard let id = try a.string("approval") else { throw AgentCommandError(message: "wait_for_approval needs approval.") }
            return .waitForApproval(id)
        case "report_problem":
            guard let summary = try a.string("summary"), !summary.isEmpty, let details = try a.string("details") else {
                throw AgentCommandError(message: "report_problem needs summary and details.")
            }
            return .reportProblem(summary: String(summary.prefix(200)), details: String(details.prefix(8000)), tool: try a.string("tool"),
                                  expected: try a.string("expected").map { String($0.prefix(2000)) },
                                  attachScreenshot: try a.bool("attach_screenshot") ?? false)
        default:
            throw AgentCommandError(message: "There's no tool named \(name).")
        }
    }

    private struct Arguments {
        let values: [String: JSONValue]
        let tool: String

        func string(_ key: String, in choices: [String]? = nil) throws -> String? {
            guard let value = values[key], value != .null else { return nil }
            guard let text = value.stringValue else { throw AgentCommandError(message: "\(key) must be a string.") }
            if let choices, !choices.contains(text) {
                throw AgentCommandError(message: "\(key) must be one of \(choices.joined(separator: ", ")).")
            }
            return text
        }

        func int(_ key: String, in range: ClosedRange<Int>) throws -> Int? {
            guard let value = values[key], value != .null else { return nil }
            guard let number = value.intValue, range.contains(number) else {
                throw AgentCommandError(message: "\(key) must be a whole number from \(range.lowerBound) to \(range.upperBound).")
            }
            return number
        }

        func bool(_ key: String) throws -> Bool? {
            guard let value = values[key], value != .null else { return nil }
            guard let flag = value.boolValue else { throw AgentCommandError(message: "\(key) must be true or false.") }
            return flag
        }

        func numbers(_ key: String, count: Int) throws -> [Double] {
            guard let array = values[key]?.arrayValue, array.count == count else {
                throw AgentCommandError(message: "\(key) needs \(count) numbers.")
            }
            let numbers = array.compactMap(\.doubleValue)
            guard numbers.count == count, numbers.allSatisfy({ $0.isFinite && $0 >= 0 && $0 < 100_000 }) else {
                throw AgentCommandError(message: "\(key) needs \(count) numbers.")
            }
            return numbers
        }

        func modifiers(_ key: String) throws -> KeyModifiers {
            guard let text = try string(key), !text.isEmpty else { return [] }
            switch AgentChord.parse(text + "+a") {
            case .success(let chord): return chord.modifiers
            case .failure: throw AgentCommandError(message: "\(key) takes names like \"cmd+shift\".")
            }
        }

        func aim(required: Bool) throws -> AgentAim? {
            let element = try string("element")
            let coordinate = values["coordinate"]
            switch (element, coordinate) {
            case (let element?, nil): return .element(element)
            case (nil, let coordinate?): return .point(try Self.point(coordinate, name: "coordinate"))
            case (nil, nil):
                if required { throw AgentCommandError(message: "\(tool) needs element (from read_ui) or coordinate.") }
                return nil
            default: throw AgentCommandError(message: "\(tool) takes element or coordinate, not both.")
            }
        }

        static func point(_ value: JSONValue, name: String) throws -> CGPoint {
            guard let pair = value.arrayValue, pair.count == 2, let x = pair[0].doubleValue, let y = pair[1].doubleValue,
                  x.isFinite, y.isFinite, x >= 0, y >= 0, x < 100_000, y < 100_000 else {
                throw AgentCommandError(message: "\(name) must be [x, y] in screenshot pixels.")
            }
            return CGPoint(x: x, y: y)
        }
    }
}
