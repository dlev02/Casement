import Foundation
import Synchronization
import VantageCore
import os

/// The hub's clock, so tests can run its timers without waiting.
nonisolated protocol AgentClock: Sendable {
    var now: ContinuousClock.Instant { get }
    func sleep(for duration: Duration) async throws
}

nonisolated struct SystemAgentClock: AgentClock {
    var now: ContinuousClock.Instant { .now }
    func sleep(for duration: Duration) async throws { try await Task.sleep(for: duration) }
}

/// The person's answer to an approval.
nonisolated enum AgentApprovalAnswer: Sendable, Equatable {
    case allowOnce
    /// Allow, and add an Allow rule for the app.
    case always
    case deny
}

/// How an approval call came out for the agent.
nonisolated enum AgentApprovalOutcome: Sendable, Equatable {
    case allowed
    case denied
    /// Not answered yet; the agent can `wait_for_approval` with this id.
    case pending(String)
}

/// Why a call may not run now.
nonisolated enum AgentGate: Sendable, Equatable {
    case proceed(AgentRecord)
    /// Not an agent any more (removed, or Agents turned off).
    case gone
    case paused(String)
    case slowDown(String)
}

/// What the person sees about an approval on the Mac.
nonisolated struct AgentPendingApproval: Sendable, Equatable, Identifiable {
    var id: String
    var agentID: UUID
    var agentName: String
    var color: Int
    var title: String
    var detail: String
    var bundleID: String?
    var canRemember: Bool
    var expiresAt: Date
}

/// One agent's live state, for Settings and the menu.
nonisolated struct AgentLiveState: Sendable, Equatable {
    var state: AgentRunState
    var activity: String?
    var lastCall: Date?
    /// The last ten calls, newest first.
    var recent: [AgentLogEntry]
}

/// What the Mac's interface shows: the book, each agent's state, approvals, Pause All.
nonisolated struct AgentHubSnapshot: Sendable, Equatable {
    var book: AgentBook
    var live: [UUID: AgentLiveState]
    var approvals: [AgentPendingApproval]
    var isPaused: Bool
    /// An agent holds the Mac's pointer right now.
    var pointerHolder: UUID?
    /// The listener refused everything for a while after too many bad tokens.
    var lockedOutUntil: Date?
    var reportsRevision: Int
}

/// Agents' shared state, in one place: who they are (the `AgentBook`), what each is doing, Pause
/// and the person's own input, approvals, the one control lease on the shared display, rate
/// limits, and the `agentState` every subscribed device hears. The tool runner asks it before
/// acting; sessions tell it about input from devices; the Mac's interface answers approvals and
/// pauses through it.
actor AgentHub {
    nonisolated struct Timing: Sendable {
        /// Agents carry on this long after the person's last input.
        var resumeAfter: Duration = .seconds(2)
        /// A borrow of the pointer needs this long without the person's input first.
        var idleBefore: Duration = .seconds(3)
        /// An unanswered approval is denied after this.
        var approvalLifetime: Duration = .seconds(120)
        /// A call waits this long for an answer, the person, or the lease, then returns.
        var callWait: Duration = .seconds(40)
        /// An agent with no calls this long drops off the device's banner.
        var activeWindow: Duration = .seconds(600)
        /// The control lease queue limit.
        var leaseWait: Duration = .seconds(30)
    }

    private let log = Logger(subsystem: "com.benjaminlevinson.vantage.host", category: "agents")
    let clock: any AgentClock
    let timing: Timing
    private let store: any AgentBookStore
    private(set) var book: AgentBook
    /// The book couldn't be read: nothing is saved over it, and every token is refused.
    private var bookUnreadable = false

    private struct Runtime {
        var activity: String?
        var point: AgentPoint?
        var lastCall: ContinuousClock.Instant?
        var lastCallDate: Date?
        var inFlight = 0
        var paused = false
        var blocked = false
        var grants: Set<String> = []
        var recent: [AgentLogEntry] = []
        var acting = TokenBucket(capacity: 10, perSecond: 4)
        var capture = TokenBucket(capacity: 4, perSecond: 4)
        var any = TokenBucket(capacity: 300, perSecond: 5)
    }

    private var runtime: [UUID: Runtime] = [:]
    private var pauseAll = false

    private struct Approval {
        var pending: AgentPendingApproval
        /// What an Allow does besides letting the call through.
        var effect: Effect
        var grantKey: String?
        var waiters: [CheckedContinuation<AgentApprovalAnswer?, Never>] = []
        var answer: AgentApprovalAnswer?
        var expiry: Task<Void, Never>?

        enum Effect: Equatable {
            case action
            /// A different program presented the agent's token; Allow ties the token to it.
            case repin(AgentSigner)
        }
    }

    private var approvals: [String: Approval] = [:]
    private var approvalOrder: [String] = []
    private var nextApproval = 1

    /// The one acting call on the shared display, and those waiting their turn.
    private var leaseHolder: UUID?
    private var leaseWaiters: [(id: UUID, ticket: Int, continuation: CheckedContinuation<Bool, Never>)] = []
    private var nextTicket = 0
    private(set) var pointerHolder: UUID?

    /// Bumps whenever the screen may have moved under the agents (the person's input).
    private(set) var screenEpoch: UInt64 = 0
    private var resumeTask: Task<Void, Never>?

    private var subscribers: [ObjectIdentifier: @Sendable (AgentState) -> Void] = [:]
    private var revision: UInt32 = 0
    private var broadcastPending = false
    private var observer: (@Sendable (AgentHubSnapshot) -> Void)?
    private var lockedOutUntil: Date?
    /// Goes up when a report is filed, so the interface reloads the list.
    private var reportsRevision = 0
    private var unreadReports: [UUID: Int] = [:]

    /// The last moment the person used the computer or a device; read and written off the actor
    /// so per-event input costs a lock, not a hop.
    private let lastHumanInput = Mutex<ContinuousClock.Instant?>(nil)
    private let lastNotified = Mutex<ContinuousClock.Instant?>(nil)
    private let enabledFlag = Mutex(false)
    /// While the agents' own input is going out, the Mac's input listener ignores what it hears
    /// (a virtual HID device's events can't be told from a person's there).
    private let ownInputUntil = Mutex<ContinuousClock.Instant?>(nil)

    init(store: any AgentBookStore, clock: any AgentClock = SystemAgentClock(), timing: Timing = Timing()) {
        self.store = store
        self.clock = clock
        self.timing = timing
        var loaded = AgentBook()
        var unreadable = false
        do {
            loaded = try store.load() ?? AgentBook()
        } catch {
            unreadable = true
            Logger(subsystem: "com.benjaminlevinson.vantage.host", category: "agents")
                .error("couldn't read the agents: \(String(describing: error), privacy: .public); Agents stays off until they can be")
        }
        book = loaded
        bookUnreadable = unreadable
        enabledFlag.withLock { $0 = loaded.enabled && !unreadable }
    }

    // MARK: The book

    func setObserver(_ observer: (@Sendable (AgentHubSnapshot) -> Void)?) {
        self.observer = observer
        observer?(snapshot())
    }

    nonisolated var isEnabled: Bool { enabledFlag.withLock { $0 } }

    /// `persist` false (DEBUG `--agents` on a real host) turns it on for this run only.
    func setEnabled(_ on: Bool, persist: Bool = true) {
        guard !bookUnreadable else { return }
        book.enabled = on
        enabledFlag.withLock { $0 = on }
        if persist { save() }
        if !on {
            // Off ends everything in flight: approvals are denied, nobody holds the Mac.
            for id in approvalOrder { answer(id, .deny, from: "Agents turned off") }
            pauseAll = false
        }
        publish()
    }

    /// A new agent and its token. Nil past `AgentBook.maxAgents`.
    func addAgent(kind: AgentKind, name: String, token: String = AgentToken.mint()) -> AgentRecord? {
        guard !bookUnreadable, book.agents.count < AgentBook.maxAgents else { return nil }
        let record = AgentRecord(name: name.isEmpty ? kind.defaultName : String(name.prefix(60)), kind: kind, token: token, color: book.nextColor())
        book.agents.append(record)
        save()
        publish()
        log.info("agent \(record.id, privacy: .public) added (\(kind.rawValue, privacy: .public))")
        return record
    }

    func updateAgent(_ id: UUID, _ change: @Sendable (inout AgentRecord) -> Void) {
        guard let index = book.agents.firstIndex(where: { $0.id == id }) else { return }
        var record = book.agents[index]
        change(&record)
        // Apps on the fixed Never list never get a rule of their own.
        record.appRules = record.appRules.filter { !AgentPolicy.isNever(bundleID: $0.key) }
        record.id = id
        guard record != book.agents[index] else { return }
        book.agents[index] = record
        save()
        publish()
    }

    func removeAgent(_ id: UUID) {
        book.agents.removeAll { $0.id == id }
        runtime[id] = nil
        for approvalID in approvalOrder where approvals[approvalID]?.pending.agentID == id { answer(approvalID, .deny, from: "agent removed") }
        save()
        publish()
        log.info("agent \(id, privacy: .public) removed")
    }

    /// A new token for an agent; the old one stops working at once.
    func rotateToken(_ id: UUID) -> String? {
        guard let index = book.agents.firstIndex(where: { $0.id == id }) else { return nil }
        let token = AgentToken.mint()
        book.agents[index].token = token
        book.agents[index].signer = nil
        save()
        publish()
        return token
    }

    func updateLogSettings(keepDays: Int? = nil, keepScreenshots: Bool? = nil, reportsAllowed: Bool? = nil) {
        if let keepDays { book.keepLogDays = keepDays }
        if let keepScreenshots { book.keepScreenshots = keepScreenshots }
        if let reportsAllowed { book.reportsAllowed = reportsAllowed }
        save()
        publish()
    }

    func agent(_ id: UUID) -> AgentRecord? { book.agents.first { $0.id == id } }

    private func save() {
        guard !bookUnreadable else { return }
        do { try store.save(book) } catch {
            log.error("couldn't save the agents: \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: Tokens and programs

    nonisolated enum Authentication: Sendable, Equatable {
        case agent(UUID)
        case badToken
        /// The token is right, the program isn't: answer 403 with this.
        case wrongProgram(String)
        case off
    }

    private let digests = Mutex<[(id: UUID, digest: Data)]>([])

    /// Which agent a token belongs to, and whether the program presenting it is the one it's tied
    /// to. The first program to use a token is pinned to it; another one raises an approval on the
    /// Mac (Allow ties the token to the new program).
    func authenticate(token: String, signer: AgentSigner?, programName: String) -> Authentication {
        guard isEnabled else { return .off }
        let digest = AgentToken.digest(token)
        guard let index = book.agents.firstIndex(where: { AgentToken.same(AgentToken.digest($0.token), digest) }) else { return .badToken }
        let record = book.agents[index]
        guard let signer else {
            log.error("agent \(record.id, privacy: .public): refused an unsigned program (\(programName, privacy: .public))")
            return .wrongProgram("Casement only accepts signed agent programs, and \(programName) isn't signed.")
        }
        guard let pinned = record.signer else {
            book.agents[index].signer = signer
            save()
            publish()
            log.info("agent \(record.id, privacy: .public) tied to \(signer.identifier, privacy: .public) (\(signer.vendor, privacy: .public))")
            return .agent(record.id)
        }
        if pinned.matches(signer) { return .agent(record.id) }
        if !approvals.values.contains(where: { $0.pending.agentID == record.id && $0.effect == .repin(signer) }) {
            _ = raise(agentID: record.id, title: "\(record.name)'s token was used by \(programName)",
                      detail: "It was tied to \(pinned.identifier) (\(pinned.vendor)). Allow \(programName) (\(signer.vendor)) to use it instead?",
                      bundleID: nil, canRemember: false, effect: .repin(signer), grantKey: nil)
        }
        log.error("agent \(record.id, privacy: .public): token presented by \(signer.identifier, privacy: .public), tied to \(pinned.identifier, privacy: .public)")
        return .wrongProgram("This token belongs to another program. The Mac's owner has been asked whether \(programName) may use it.")
    }

    func clientSeen(_ id: UUID, client: MCPClientInfo) {
        guard let index = book.agents.firstIndex(where: { $0.id == id }), book.agents[index].client != client else { return }
        book.agents[index].client = client
        save()
        publish()
    }

    /// Too many bad tokens: the endpoint refuses everything until then.
    func reportsChanged() {
        reportsRevision += 1
        publish()
    }

    /// Unread reports per agent, for the banner's count.
    func setUnreadReports(_ counts: [UUID: Int]) {
        guard counts != unreadReports else { return }
        unreadReports = counts
        publish()
    }

    func setLockout(until: Date?) {
        lockedOutUntil = until
        publish()
    }

    // MARK: Calls

    /// Whether a call may start: the agent exists, isn't paused (looking still works unless
    /// paused by the person), and is within its rates.
    func begin(_ id: UUID, acting: Bool, capture: Bool, ignoresPause: Bool = false, activity: String) -> AgentGate {
        guard isEnabled, let record = agent(id) else { return .gone }
        var live = runtime[id] ?? Runtime()
        let now = clock.now
        if !ignoresPause, pauseAll || live.paused {
            return .paused("Paused by the Mac's owner. Stop and call status later; don't try to work around it.")
        }
        guard live.any.take(at: now) else { return .slowDown("Slow down: at most 300 calls a minute.") }
        if acting, !live.acting.take(at: now) { return .slowDown("Slow down: at most 4 actions a second.") }
        if capture, !live.capture.take(at: now) { return .slowDown("Slow down: at most 4 screenshots a second.") }
        live.inFlight += 1
        live.lastCall = now
        live.lastCallDate = .now
        live.activity = activity
        live.blocked = false
        runtime[id] = live
        if let index = book.agents.firstIndex(where: { $0.id == id }) {
            // Kept to the minute, so the book isn't rewritten on every call.
            if book.agents[index].lastSeen.map({ Date.now.timeIntervalSince($0) > 60 }) ?? true {
                book.agents[index].lastSeen = .now
                save()
            }
        }
        publish()
        return .proceed(record)
    }

    func end(_ id: UUID, entry: AgentLogEntry, point: AgentPoint?, blocked: Bool) {
        guard var live = runtime[id] else { return }
        live.inFlight = max(0, live.inFlight - 1)
        if let point { live.point = point }
        live.blocked = blocked
        live.recent.insert(entry, at: 0)
        if live.recent.count > 10 { live.recent.removeLast(live.recent.count - 10) }
        runtime[id] = live
        publish()
    }

    func setActivity(_ id: UUID, _ text: String?, point: AgentPoint? = nil) {
        guard var live = runtime[id] else { return }
        live.activity = text
        if let point { live.point = point }
        runtime[id] = live
        publish()
    }

    /// The policy's decision, using up an Allow Once the agent was waiting to retry with.
    func decide(_ kind: AgentActionKind, agent id: UUID, mac: AgentMacState) -> AgentDecision {
        guard let record = agent(id) else { return .refuse("This agent was removed.") }
        var grants = runtime[id]?.grants ?? []
        let decision = AgentPolicy.decide(kind, agent: record, mac: mac, grants: &grants)
        runtime[id, default: Runtime()].grants = grants
        return decision
    }

    // MARK: The person

    /// Input from the person: a device's touch, key or click (from its session), or the Mac's
    /// own keyboard and mouse (`AgentDesktop.watchPerson`). Every agent pauses at once and
    /// carries on `resumeAfter` after the last input. Cheap enough to call for every event.
    nonisolated func humanInput() {
        let now = clock.now
        lastHumanInput.withLock { $0 = now }
        let notify = lastNotified.withLock { last -> Bool in
            if let last, now - last < .milliseconds(150) { return false }
            last = now
            return true
        }
        if notify { Task { await self.personActed() } }
    }

    /// The Mac's own listener heard input; ignored while the agents' own input is going out.
    nonisolated func macInput() {
        let now = clock.now
        if let until = ownInputUntil.withLock({ $0 }), now < until { return }
        humanInput()
    }

    /// The agents' input is going out for this long (plus a margin for the events in flight).
    nonisolated func agentInput(for duration: Duration = .milliseconds(300)) {
        let until = clock.now + duration
        ownInputUntil.withLock { current in
            if current.map({ $0 < until }) ?? true { current = until }
        }
    }

    private func personActed() {
        screenEpoch &+= 1
        publish()
        resumeTask?.cancel()
        resumeTask = Task { [clock, timing] in
            do { try await clock.sleep(for: timing.resumeAfter + .milliseconds(50)) } catch { return }
            self.publish()
        }
    }

    nonisolated func personIdle(for duration: Duration) -> Bool {
        guard let last = lastHumanInput.withLock({ $0 }) else { return true }
        return clock.now - last >= duration
    }

    nonisolated var isPersonActive: Bool { !personIdle(for: timing.resumeAfter) }

    /// Waits until the person has left the computer alone for `idle`, at most `timing.callWait`.
    func waitForPerson(idle: Duration) async -> Bool {
        let deadline = clock.now + timing.callWait
        while !personIdle(for: idle) {
            guard clock.now < deadline, !Task.isCancelled else { return false }
            do { try await clock.sleep(for: .milliseconds(200)) } catch { return false }
        }
        return true
    }

    // MARK: Pause

    func setPauseAll(_ on: Bool, from source: String) {
        guard pauseAll != on else { return }
        pauseAll = on
        if !on { for id in runtime.keys { runtime[id]?.paused = false } }
        log.info("Pause All \(on ? "on" : "off", privacy: .public) from \(source, privacy: .public)")
        publish()
    }

    func setPaused(_ id: UUID, _ on: Bool, from source: String) {
        runtime[id, default: Runtime()].paused = on
        log.info("agent \(id, privacy: .public) \(on ? "paused" : "resumed", privacy: .public) from \(source, privacy: .public)")
        publish()
    }

    var isPausedForAll: Bool { pauseAll }

    func isPaused(_ id: UUID) -> Bool { pauseAll || runtime[id]?.paused == true }

    // MARK: Approvals

    /// Asks the person (on the Mac and every device that listens) and waits up to `callWait`.
    func ask(_ id: UUID, _ ask: AgentAsk) async -> AgentApprovalOutcome {
        guard agent(id) != nil else { return .denied }
        // The same request still up from an earlier call: wait on that one, don't stack another.
        if let existing = approvalOrder.first(where: { approvals[$0]?.pending.agentID == id && approvals[$0]?.grantKey == ask.grantKey }) {
            return await wait(existing, for: timing.callWait)
        }
        let approvalID = raise(agentID: id, title: ask.title, detail: ask.detail, bundleID: ask.bundleID,
                               canRemember: ask.canRemember, effect: .action, grantKey: ask.grantKey)
        return await wait(approvalID, for: timing.callWait)
    }

    /// Waits for an approval a previous call returned.
    func waitForApproval(_ id: UUID, approval approvalID: String) async -> AgentApprovalOutcome? {
        guard let approval = approvals[approvalID] else { return nil }
        guard approval.pending.agentID == id else { return nil }
        return await wait(approvalID, for: .seconds(45))
    }

    private func wait(_ approvalID: String, for duration: Duration) async -> AgentApprovalOutcome {
        guard approvals[approvalID] != nil else { return .denied }
        let timeout = Task { [clock] in
            do { try await clock.sleep(for: duration) } catch { return }
            self.stopWaiting(approvalID)
        }
        defer { timeout.cancel() }
        let answer: AgentApprovalAnswer? = await withCheckedContinuation { (continuation: CheckedContinuation<AgentApprovalAnswer?, Never>) in
            guard approvals[approvalID] != nil else { continuation.resume(returning: .deny); return }
            approvals[approvalID]?.waiters.append(continuation)
        }
        switch answer {
        case .allowOnce?, .always?: return .allowed
        case .deny?: return .denied
        case nil: return .pending(approvalID)
        }
    }

    /// The call stops waiting but the approval stays up: its waiters hear "not yet".
    private func stopWaiting(_ approvalID: String) {
        guard var approval = approvals[approvalID] else { return }
        let waiters = approval.waiters
        approval.waiters = []
        approvals[approvalID] = approval
        // A waiter resumed with no answer goes back as pending.
        for waiter in waiters { waiter.resume(returning: nil) }
    }

    private func raise(agentID: UUID, title: String, detail: String, bundleID: String?, canRemember: Bool,
                       effect: Approval.Effect, grantKey: String?) -> String {
        let id = "a\(nextApproval)"
        nextApproval += 1
        let record = agent(agentID)
        let lifetime = timing.approvalLifetime
        var approval = Approval(pending: AgentPendingApproval(id: id, agentID: agentID, agentName: record?.name ?? "Agent", color: record?.color ?? 0,
                                                              title: title, detail: detail, bundleID: bundleID, canRemember: canRemember,
                                                              expiresAt: .now.addingTimeInterval(Double(lifetime.components.seconds))),
                                effect: effect, grantKey: grantKey)
        approval.expiry = Task { [clock] in
            do { try await clock.sleep(for: lifetime) } catch { return }
            self.answer(id, .deny, from: "expired")
        }
        approvals[id] = approval
        approvalOrder.append(id)
        log.info("approval \(id, privacy: .public) for agent \(agentID, privacy: .public): \(title, privacy: .public)")
        publish()
        return id
    }

    /// The person's answer, from the Mac or a device. The first answer wins.
    @discardableResult
    func answer(_ approvalID: String, _ answer: AgentApprovalAnswer, from source: String) -> Bool {
        guard let approval = approvals.removeValue(forKey: approvalID) else { return false }
        approvalOrder.removeAll { $0 == approvalID }
        approval.expiry?.cancel()
        let agentID = approval.pending.agentID
        log.info("approval \(approvalID, privacy: .public): \(String(describing: answer), privacy: .public) from \(source, privacy: .public)")
        if answer != .deny {
            switch approval.effect {
            case .repin(let signer):
                if let index = book.agents.firstIndex(where: { $0.id == agentID }) {
                    book.agents[index].signer = signer
                    save()
                }
            case .action:
                if answer == .always, let bundleID = approval.pending.bundleID, !AgentPolicy.isNever(bundleID: bundleID),
                   let index = book.agents.firstIndex(where: { $0.id == agentID }) {
                    book.agents[index].appRules[bundleID] = .allow
                    save()
                }
                // A call still waiting goes ahead now; otherwise the agent's next try does.
                if approval.waiters.isEmpty, let key = approval.grantKey { runtime[agentID, default: Runtime()].grants.insert(key) }
            }
        }
        for waiter in approval.waiters { waiter.resume(returning: answer) }
        publish()
        return true
    }

    func pendingApprovals() -> [AgentPendingApproval] { approvalOrder.compactMap { approvals[$0]?.pending } }

    // MARK: The control lease

    /// One acting call at a time on the shared display, first come first served, waiting at
    /// most `leaseWait`.
    func takeLease(_ id: UUID) async -> Bool {
        if leaseHolder == nil || leaseHolder == id {
            leaseHolder = id
            return true
        }
        let ticket = nextTicket
        nextTicket += 1
        let timeout = Task { [clock, timing] in
            do { try await clock.sleep(for: timing.leaseWait) } catch { return }
            self.dropWaiter(ticket)
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { continuation in
            leaseWaiters.append((id, ticket, continuation))
        }
    }

    private func dropWaiter(_ ticket: Int) {
        guard let index = leaseWaiters.firstIndex(where: { $0.ticket == ticket }) else { return }
        leaseWaiters.remove(at: index).continuation.resume(returning: false)
    }

    func releaseLease(_ id: UUID) {
        guard leaseHolder == id else { return }
        if pointerHolder == id { pointerHolder = nil; publish() }
        if leaseWaiters.isEmpty {
            leaseHolder = nil
        } else {
            let next = leaseWaiters.removeFirst()
            leaseHolder = next.id
            next.continuation.resume(returning: true)
        }
    }

    func setPointerHolder(_ id: UUID?) {
        pointerHolder = id
        publish()
    }

    // MARK: Devices

    func subscribe(_ holder: ObjectIdentifier, send: @escaping @Sendable (AgentState) -> Void) {
        subscribers[holder] = send
        send(deviceState())
    }

    func unsubscribe(_ holder: ObjectIdentifier) {
        subscribers[holder] = nil
    }

    /// Pause, Resume, Stop, or an approval's answer from a device.
    func control(_ control: AgentControl, from device: String) {
        let agentID = control.agentID.flatMap(UUID.init(uuidString:))
        switch control.action {
        case .pause, .stop:
            if let agentID { setPaused(agentID, true, from: device) } else { setPauseAll(true, from: device) }
        case .resume:
            if let agentID { setPaused(agentID, false, from: device) } else { setPauseAll(false, from: device) }
        case .approve:
            if let approvalID = control.approvalID {
                let canRemember = approvals[approvalID]?.pending.canRemember == true
                answer(approvalID, control.remember == true && canRemember ? .always : .allowOnce, from: device)
            }
        case .deny:
            if let approvalID = control.approvalID { answer(approvalID, .deny, from: device) }
        default:
            log.info("ignored agent control \(control.action.rawValue, privacy: .public) from \(device, privacy: .public)")
        }
    }

    // MARK: Publishing

    private func state(of id: UUID, now: ContinuousClock.Instant) -> AgentRunState {
        let live = runtime[id]
        if pauseAll || live?.paused == true { return .paused }
        if approvals.values.contains(where: { $0.pending.agentID == id }) { return .waiting }
        let recentlyActive = live?.lastCall.map { now - $0 < .seconds(60) } ?? false
        if recentlyActive, isPersonActive { return .pausedForYou }
        if live?.blocked == true { return .blocked }
        if (live?.inFlight ?? 0) > 0 || (live?.lastCall.map { now - $0 < .seconds(3) } ?? false) { return .working }
        return .idle
    }

    private func deviceState() -> AgentState {
        guard isEnabled else { return AgentState(agents: [], approvals: [], isPaused: false, revision: revision) }
        let now = clock.now
        // Most recently active first, so a device's banner leads with the one that just acted.
        let ordered = book.agents.sorted { (runtime[$0.id]?.lastCall ?? now - .seconds(86_400)) > (runtime[$1.id]?.lastCall ?? now - .seconds(86_400)) }
        let agents = ordered.compactMap { record -> AgentSummary? in
            let live = runtime[record.id]
            let active = live?.lastCall.map { now - $0 < timing.activeWindow } ?? false
            let waiting = approvals.values.contains { $0.pending.agentID == record.id }
            let unread = unreadReports[record.id] ?? 0
            guard active || waiting || unread > 0 else { return nil }
            let state = state(of: record.id, now: now)
            return AgentSummary(id: record.id.uuidString, name: record.name, kind: record.kind.rawValue, color: record.color, state: state,
                                activity: state == .working || state == .waiting ? live?.activity : nil, point: live?.point,
                                unreadReports: unread > 0 ? unread : nil)
        }
        let approvals = approvalOrder.compactMap { self.approvals[$0]?.pending }.map { pending in
            AgentApproval(id: pending.id, agentID: pending.agentID.uuidString, title: pending.title, detail: pending.detail,
                          bundleID: pending.bundleID, canRemember: pending.canRemember,
                          expiresIn: max(0, Int(pending.expiresAt.timeIntervalSinceNow.rounded())))
        }
        return AgentState(agents: agents, approvals: approvals, isPaused: pauseAll, revision: revision)
    }

    func snapshot() -> AgentHubSnapshot {
        let now = clock.now
        var live: [UUID: AgentLiveState] = [:]
        for record in book.agents {
            let runtime = runtime[record.id]
            live[record.id] = AgentLiveState(state: state(of: record.id, now: now), activity: runtime?.activity,
                                             lastCall: runtime?.lastCallDate ?? record.lastSeen, recent: runtime?.recent ?? [])
        }
        return AgentHubSnapshot(book: book, live: live, approvals: pendingApprovals(), isPaused: pauseAll,
                                pointerHolder: pointerHolder, lockedOutUntil: lockedOutUntil, reportsRevision: reportsRevision)
    }

    /// Everyone hears the change within 100 ms, once however many changes there were.
    private func publish() {
        guard !broadcastPending else { return }
        broadcastPending = true
        Task { [clock] in
            try? await clock.sleep(for: .milliseconds(100))
            self.broadcast()
        }
    }

    private func broadcast() {
        broadcastPending = false
        revision &+= 1
        let state = deviceState()
        for send in subscribers.values { send(state) }
        observer?(snapshot())
    }
}

/// A token bucket: `capacity` at once, refilled at `perSecond`.
nonisolated struct TokenBucket: Sendable {
    let capacity: Double
    let perSecond: Double
    private var tokens: Double
    private var updated: ContinuousClock.Instant?

    init(capacity: Double, perSecond: Double) {
        self.capacity = capacity
        self.perSecond = perSecond
        self.tokens = capacity
    }

    mutating func take(at now: ContinuousClock.Instant) -> Bool {
        if let updated {
            let elapsed = now - updated
            let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            tokens = min(capacity, tokens + seconds * perSecond)
        }
        updated = now
        guard tokens >= 1 else { return false }
        tokens -= 1
        return true
    }
}
