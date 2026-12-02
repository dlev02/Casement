import SwiftUI
import Network
import VantageCore

/// Everything a screen session shows until its picture arrives, in one glass card in the middle of
/// the screen: which computer and which way, the steps on the way there with how long each took
/// (reaching it, the encrypted sign-in, unlocking a computer found locked, starting the screen),
/// and when something stops it, why in plain words and the ways forward: Cancel and Try Again,
/// with the rest (Check Connection, Log In, Forget Identity, Report a Problem) one tap down under
/// Other Options. A screen that never started or a display asleep before the first picture, and
/// another device taking the screen over (`SessionHandoff`), are said here too, so nothing else
/// (the control strip, the lock banner, "Unlocking…") shows over the screen until it's live.
/// Attempts carry on underneath with `ClientSession`'s backoff; the first that gets through takes
/// the card away.
struct ConnectingCard: View {
    let model: ScreenSessionModel

    @Environment(TailscaleReachability.self) private var reachability: TailscaleReachability?
    @Environment(DeviceStore.self) private var store: DeviceStore?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #endif
    @State private var check = ConnectionCheck()
    @State private var showsCheck = false
    /// The first attempt has been going long enough that the person should see the ways forward.
    @State private var isSlow = false
    /// A reconnection has been failing long enough to stop calling it one.
    @State private var hasGivenUpCallingItReconnecting = false
    /// The last attempt before signing in was a reconnection, so the screen starting is one too.
    @State private var isReconnecting = false
    @State private var confirmsForgettingIdentity = false
    @State private var showsReport = false
    @State private var scanning = false

    /// How long before the ways forward appear on a first attempt that hasn't failed yet.
    static var slowAfter: Duration { .milliseconds(2500) }

    private var session: ClientSession { model.session }
    private var device: SavedDevice { model.device }
    private var host: HostNoun { model.host }

    var body: some View {
        card
        .animation(motion, value: phase)
        .animation(motion, value: showsCheck)
        .animation(motion, value: check.steps)
        .animation(motion, value: model.connectingStages)
        .animation(motion, value: showsWaysForward)
        .haptic(trigger: phase == .notAnswering) { old, new in new && !old ? .warning : nil }
        .onAppear { reachability?.refresh() }
        .onChange(of: phase, initial: true) { _, phase in
            if phase == .connecting { isReconnecting = false }
            if phase == .reconnecting { isReconnecting = true }
        }
        .task(id: session.state) {
            isSlow = false
            guard session.state == .connecting || session.state == .reconnecting else { return }
            try? await Task.sleep(for: Self.slowAfter)
            isSlow = true
        }
        .task(id: session.failingSince) {
            hasGivenUpCallingItReconnecting = false
            guard let since = session.failingSince else { return }
            let wait = max(0, 8 - Date().timeIntervalSince(since))
            try? await Task.sleep(for: .seconds(wait))
            hasGivenUpCallingItReconnecting = true
        }
        .confirmationDialog("Forget \(device.name)'s identity?", isPresented: $confirmsForgettingIdentity, titleVisibility: .visible) {
            Button("Forget Identity", role: .destructive) {
                store?.forgetHostKey(for: device.id)
                model.retry()
            }
        } message: {
            Text(forgetIdentityMessage)
        }
        .sheet(isPresented: $showsReport) {
            SheetStack("Report a Problem") {
                ReportProblemScreen()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { showsReport = false }
                        }
                    }
            }
            #if os(macOS)
            .frame(minWidth: 460, minHeight: 520)
            #endif
        }
        #if os(iOS)
        .sheet(isPresented: $scanning) {
            PairingCodeScanner { link in
                scanning = false
                PairingLinkInbox.shared.opened = link
            }
        }
        #endif
    }

    #if os(macOS)
    /// On the Mac the glass sits on the card's own content at its natural height, and a scroll
    /// view around the whole card scrolls it only in a window shorter than the card. With the
    /// scroll view inside the glass, sized to hug its content (`HuggingScrollView`), the card shook
    /// from Connect until it settled: each animated change of height re-measured an AppKit scroll
    /// view under the glass, which redrew its lens on every pass.
    private var card: some View {
        ScrollView {
            paddedContent
                .frame(maxWidth: maxCardWidth)
                .platformGlass(in: .rect(cornerRadius: 28))
                .environment(\.colorScheme, .dark)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.center, for: .alignment)
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
    }
    #else
    /// As tall as what it says while that fits; scrolling inside the height only when it doesn't
    /// (accessibility sizes on a phone), always the same scroll view.
    private var card: some View {
        HuggingScrollView { paddedContent }
            .frame(maxWidth: maxCardWidth)
            .dynamicTypeSize(...DynamicTypeSize.accessibility3)
            .platformGlass(in: .rect(cornerRadius: 28))
            .environment(\.colorScheme, .dark)
    }
    #endif

    // At accessibility sizes the card takes the width it's given, and stops growing at
    // accessibility3: past it "Check Connection" broke inside the word on a phone, and the
    // title cut off.
    private var paddedContent: some View {
        content
            .padding(.horizontal, dynamicTypeSize.isAccessibilitySize ? 16 : 24)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity)
    }

    private var motion: Animation {
        reduceMotion ? .easeInOut(duration: 0.15) : .smooth(duration: 0.3)
    }

    /// 380 pt; at accessibility sizes the width it's given on a phone, and at most 560 pt on a
    /// wide screen (an iPad sideways stretched it across the whole display).
    private var maxCardWidth: CGFloat {
        guard dynamicTypeSize.isAccessibilitySize else { return 380 }
        #if os(iOS)
        return horizontalSizeClass == .regular ? 560 : .infinity
        #else
        return 560
        #endif
    }

    /// The picture at the top, except at accessibility sizes on a short screen (a phone sideways),
    /// where its room keeps the buttons in view instead of half under the card's edge.
    private var showsPicture: Bool {
        #if os(iOS)
        !(dynamicTypeSize.isAccessibilitySize && verticalSizeClass == .compact)
        #else
        true
        #endif
    }

    // MARK: Phases

    private enum Phase: Equatable {
        case connecting, reconnecting, preparing, notAnswering, pairing, failed
        /// Signed in, but the computer has no picture of its screen and none has come yet.
        case screenMissing
        /// Signed in, and the computer's display went to sleep before the first picture.
        case displayAsleep
        /// Another device took the screen over.
        case handedOff
    }

    private var phase: Phase {
        switch session.state {
        case .handedOff: return .handedOff
        case .pairingRequired: return .pairing
        case .failed: return .failed
        case .connected:
            return switch model.screenNote {
            case .unavailable?: .screenMissing
            case .asleep?: .displayAsleep
            case nil: .preparing
            }
        case .authenticating:
            return session.hasConnected ? .reconnecting : .connecting
        case .connecting, .reconnecting, .suspended, .idle:
            if session.lastFailure != nil, !session.hasConnected || hasGivenUpCallingItReconnecting { return .notAnswering }
            return session.hasConnected ? .reconnecting : .connecting
        }
    }

    /// The steps show while the connection is under way.
    private var showsStages: Bool {
        switch phase {
        case .connecting, .reconnecting, .preparing: true
        default: false
        }
    }

    private var isFailure: Bool {
        switch phase {
        case .notAnswering, .failed, .screenMissing: true
        default: false
        }
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        if phase == .pairing {
            VStack(spacing: 18) {
                PairingPrompt(host: host, computerName: device.name, errorMessage: session.pairingError,
                              onSubmit: { model.submitPairingCode($0) })
                    .padding(.top, 4)
                cancelPill
            }
        } else {
            VStack(spacing: 18) {
                if showsPicture { picture }
                heading
                if phase == .notAnswering { stillTrying }
                if showsStages { stageList }
                if let progress = ScreenSharingLogIn.shared.progress(for: device.id) {
                    LogInProgressLine(progress: progress)
                        .transition(.opacity)
                }
                if showsCheck { checkResults }
                actions
            }
        }
    }

    /// The computer and this device (or the one the screen went to), with dots between them that
    /// carry the picture across while it's on its way.
    private var picture: some View {
        ConnectionLinkPicture(computerSymbol: host.symbol, deviceSymbol: model.handoff?.symbol ?? LocalDevice.symbol,
                              state: linkState)
            .padding(.top, 2)
    }

    private var linkState: ConnectionLinkPicture.LinkState {
        switch phase {
        case .connecting, .reconnecting, .preparing: .flowing
        case .handedOff: .moved
        default: .stopped
        }
    }

    private var heading: some View {
        VStack(spacing: 6) {
            // The dot is part of the title's text, so when the title wraps it stays beside the
            // first word instead of standing alone to the left of the lines.
            Group {
                if isFailure {
                    Text("\(Text(Image(systemName: "circle.fill")).font(.caption2).baselineOffset(1).foregroundStyle(.orange)) \(title)")
                } else {
                    Text(title)
                }
            }
            .font(.headline)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .contentTransition(.opacity)
            .accessibilityLabel(title)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier(phase == .handedOff ? "session.handoffTitle" : "session.connectingTitle")
            if phase != .handedOff, let route {
                Label(route.text, systemImage: route.symbol)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .labelStyle(RouteLabelStyle())
                    .accessibilityIdentifier("session.connectingRoute")
            }
            if let reason {
                Text(reason)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)
                    .contentTransition(.opacity)
                    .accessibilityIdentifier("session.connectingReason")
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var stillTrying: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("Still trying…").font(.footnote).foregroundStyle(.secondary)
        }
        .padding(.top, -8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Still trying")
    }

    private var title: String {
        switch phase {
        case .reconnecting: "Reconnecting to \(device.name)…"
        case .preparing: isReconnecting ? "Reconnecting to \(device.name)…" : "Connecting to \(device.name)…"
        case .notAnswering: session.lastFailure == .refused ? "\(device.name) Isn't Ready" : "\(device.name) Isn't Answering"
        case .failed: "Couldn't Connect to \(device.name)"
        case .screenMissing: "The Screen Didn't Start"
        case .displayAsleep: "\(host.thePossessiveCapitalized) Display Is Asleep"
        case .handedOff: "Now on \(model.handoff?.deviceName ?? "Another Device")"
        case .connecting, .pairing: "Connecting to \(device.name)…"
        }
    }

    /// Why it isn't working, or where the screen went, in one or two plain sentences; nil while
    /// all is going to plan.
    private var reason: String? {
        switch phase {
        case .handedOff:
            let there = model.handoff?.deviceName ?? "another device"
            return "\(device.name) moved to \(there). Use it here again whenever you like."
        case .screenMissing:
            return model.isWakeRequested ? "Trying again…"
                : "\(device.name) is on, but Casement Host can't see its screen yet. Casement keeps trying."
        case .displayAsleep:
            return "Wake it to see its screen."
        default:
            break
        }
        if case .pairingPaused(let until)? = session.refusal, case .failed = session.state {
            return "Too many wrong pairing codes. Pairing with \(device.name) opens again at \(until.formatted(date: .omitted, time: .shortened))."
        }
        if case .failed(let message) = session.state { return message }
        if tailscaleIsOff, usesTailscale {
            return otherVPNActive
                ? "Tailscale isn't connected on \(LocalDevice.this). Another VPN is active and may have disconnected it."
                : "Tailscale isn't connected on \(LocalDevice.this)."
        }
        guard phase == .notAnswering, let failure = session.lastFailure else { return nil }
        // Never "Casement Host isn't running" beside a Log In without saying why logging in helps.
        if model.logInOffer.offer != nil {
            return switch model.hostGoingAway {
            case .restarting?: "\(device.name) is restarting. Log in to start Casement Host."
            case .loggingOut?: "\(device.name) logged out. Log in to start Casement Host."
            default: "If \(device.name) restarted, log in to start Casement Host."
            }
        }
        if model.hostGoingAway == .quitting { return "Casement Host was quit on \(host.the). Open it there to connect." }
        switch failure {
        case .noAnswer:
            return "It may be asleep or turned off, or not on \(usesTailscale ? "Tailscale" : "this network") right now."
        case .refused:
            return "It answered, but Casement Host isn't running there."
        case .dropped:
            return "Casement Host on \(host.the) closed the connection before it was ready."
        }
    }

    // MARK: Route

    private struct Route {
        let text: String
        let symbol: String
    }

    /// The way the open connection went, or, before one is open, the ways being tried.
    private var route: Route? {
        if let name = ConnectionHistory.Route.testHostName(device.host) { return Route(text: "On \(name)", symbol: LocalDevice.symbol) }
        if session.route != nil {
            let open: ConnectionHistory.Route = session.route?.kind == .privateAddress ? .privateAddress
                : session.isOffTailnet == true ? .localNetwork : .tailscale
            return Route(text: Self.through(open), symbol: open.symbol)
        }
        guard let address = try? ConnectionAddress(host: device.host, port: String(device.port)),
              let port = NWEndpoint.Port(rawValue: address.port) else { return nil }
        var saved = device
        saved.host = address.host
        let kinds = HostRoute.candidates(for: saved, port: port).map(\.kind)
        guard usesTailscale else {
            return kinds.contains(.bonjour) ? Route(text: "Through Your Local Network", symbol: ConnectionHistory.Route.localNetwork.symbol)
                : Route(text: "At \(address.host)", symbol: ConnectionHistory.Route.privateAddress.symbol)
        }
        if kinds.contains(.bonjour) {
            return Route(text: "Through Your Local Network or Tailscale", symbol: ConnectionHistory.Route.localNetwork.symbol)
        }
        if kinds.contains(.privateAddress) {
            return Route(text: "Through Its Private Address or Tailscale", symbol: ConnectionHistory.Route.privateAddress.symbol)
        }
        return Route(text: Self.through(.tailscale), symbol: ConnectionHistory.Route.tailscale.symbol)
    }

    private static func through(_ route: ConnectionHistory.Route) -> String {
        switch route {
        case .tailscale: "Through Tailscale"
        case .localNetwork: "On Your Local Network"
        case .privateAddress: "Through Its Private Address"
        }
    }

    private var usesTailscale: Bool {
        guard let address = try? ConnectionAddress(host: device.host, port: String(device.port)) else { return true }
        return VantageNetwork.isTailscaleAddress(NWEndpoint.Host(address.host))
    }

    private var tailscaleIsOff: Bool { reachability.map { !$0.isActive } ?? false }
    private var otherVPNActive: Bool { reachability?.otherVPNActive ?? false }

    // MARK: Steps

    private var stageList: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(model.connectingStages) { stage in
                ConnectingStageRow(title: stageTitle(stage), status: stage.status, caption: stageCaption(stage))
                    .accessibilityIdentifier("session.connectingStage.\(stage.id.rawValue)")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.fill.tertiary, in: .rect(cornerRadius: 16))
        .transition(.opacity)
    }

    private func stageTitle(_ stage: ConnectingStages.Stage) -> String {
        let active = if case .active = stage.status { true } else { false }
        let ellipsis = active ? "…" : ""
        switch (stage.id, stage.status) {
        case (.reach, .done): return "Reached \(host.the)"
        case (.reach, _): return "Reaching \(host.the)\(ellipsis)"
        case (.secure, .done): return "Encrypted"
        case (.secure, _): return "Encrypting\(ellipsis)"
        case (.unlock, .done): return "Unlocked"
        case (.unlock, .needsYou): return "\(host.theCapitalized) is locked"
        case (.unlock, _):
            if model.isConfirmingUnlock, PasswordConfirmation.willAsk, let biometry = PasswordConfirmation.biometryName {
                return "Waiting for \(biometry)…"
            }
            return "Unlocking\(ellipsis)"
        case (.screen, .done): return "Screen started"
        case (.screen, _): return "Starting the screen\(ellipsis)"
        }
    }

    /// Under Starting the screen, while the computer fits its display to this device.
    private func stageCaption(_ stage: ConnectingStages.Stage) -> String? {
        guard stage.id == .screen, case .active = stage.status, model.isFittingDisplay else { return nil }
        return host.isWindows
            ? "Adjusting \(host.thePossessive) display to fit \(LocalDevice.this)."
            : "\(host.theCapitalized) is making a screen the size of \(LocalDevice.this)."
    }

    // MARK: Ways forward

    /// The buttons show at once for a failure; on a first attempt only once it has been slow.
    private var showsWaysForward: Bool {
        switch phase {
        case .connecting, .reconnecting: isSlow || tailscaleIsOff
        default: true
        }
    }

    private var actions: some View {
        VStack(spacing: 12) {
            if case .pairingPaused(let until)? = session.refusal, phase == .failed {
                pillPair { pairingPausedButton(until: until) }
            } else if let primary {
                pillPair {
                    Button(action: primary.action) {
                        ZStack {
                            Text(primary.title)
                                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                                .minimumScaleFactor(0.8)
                                .opacity(primary.isBusy ? 0 : 1) // keeps the button's width while busy
                            if primary.isBusy { ProgressView().controlSize(.small) }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.onCardProminent)
                    .prominentFill()
                    .disabled(primary.isBusy)
                    .accessibilityLabel(primary.accessibilityLabel ?? primary.title)
                    .accessibilityIdentifier(primary.identifier)
                }
            } else {
                cancelPill
            }
            if showsWaysForward, hasOtherOptions { otherOptions }
        }
        .controlSize(.large)
    }

    /// Cancel (Close once the screen moved) beside the card's one prominent action.
    private func pillPair(@ViewBuilder _ prominent: () -> some View) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            Button(action: { model.disconnect() }) { Text(cancelTitle).frame(maxWidth: .infinity) }
                .buttonStyle(.onCard)
                .accessibilityIdentifier("session.close")
            prominent()
        }
    }

    private var cancelPill: some View {
        Button(action: { model.disconnect() }) {
            Text(cancelTitle).padding(.horizontal, 18)
        }
        .buttonStyle(.onCard)
        .controlSize(.large)
        .accessibilityIdentifier("session.close")
    }

    private var cancelTitle: String { phase == .handedOff ? "Close" : "Cancel" }

    private struct Primary {
        let title: String
        let identifier: String
        var accessibilityLabel: String?
        var isBusy = false
        let action: () -> Void
    }

    /// The card's one prominent action for where things stand; nil leaves Cancel on its own.
    private var primary: Primary? {
        switch phase {
        case .handedOff:
            return Primary(title: "Use Here", identifier: "session.useHere",
                           accessibilityLabel: "Use \(device.name) here", action: retry)
        case .displayAsleep:
            return Primary(title: "Wake", identifier: "session.wakeDisplay", accessibilityLabel: "Wake \(host.thePossessive) display",
                           isBusy: model.isWakeRequested, action: model.wakeDisplay)
        case .screenMissing:
            return Primary(title: "Try Again", identifier: "session.retryScreen",
                           accessibilityLabel: "Try to show \(host.thePossessive) screen again",
                           isBusy: model.isWakeRequested, action: model.wakeDisplay)
        case .preparing:
            // A lock Casement won't unlock by itself, found before the picture: its button is here
            // rather than in a banner at the top.
            guard model.connectingStages.contains(where: { $0.id == .unlock && $0.status == .needsYou }),
                  let offer = model.unlockOffer else { return nil }
            return Primary(title: offer.title(confirmation: PasswordConfirmation.willAsk ? PasswordConfirmation.biometryName : nil),
                           identifier: "session.unlock", isBusy: offer.isBusy, action: { model.typePassword() })
        case .connecting, .reconnecting, .notAnswering, .failed, .pairing:
            if tailscaleIsOff, usesTailscale {
                return Primary(title: "Open Tailscale", identifier: "session.openTailscale",
                               action: { TailscaleReachability.openTailscaleApp() })
            }
            if phase == .failed, session.refusal == .identityChanged {
                #if os(iOS)
                if PairingCodeScanner.isAvailable {
                    return Primary(title: "Scan Pairing QR Code", identifier: "session.scanPairingCode", action: { scanning = true })
                }
                #endif
                return nil
            }
            guard phase == .notAnswering || phase == .failed else { return nil }
            return Primary(title: "Try Again", identifier: "session.tryAgain", action: retry)
        }
    }

    /// Nothing pairs until then, the pairing QR code included: the button says when.
    private func pairingPausedButton(until: Date) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let left = until.timeIntervalSince(context.date)
            Button(action: retry) {
                Text(left > 0 ? "Try Again in \(Duration.seconds(left.rounded(.up)).formatted(.time(pattern: .minuteSecond)))" : "Try Again")
                    .monospacedDigit()
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.onCardProminent)
            .prominentFill()
            .disabled(left > 0)
            .accessibilityIdentifier("session.tryAgain")
        }
    }

    // MARK: Other Options

    /// Checking the network can't help a refusal the network has nothing to do with, nor a
    /// computer that answered and has no picture.
    private var offersCheck: Bool {
        session.refusal == nil && phase != .screenMissing && phase != .displayAsleep && phase != .handedOff
    }

    /// Log In (or Save Password to Log In) for a Mac that seems to be at its login window.
    private var logInOffer: LogInOffer.Offer? {
        guard let offer = model.logInOffer.offer, !model.isConnected else { return nil }
        let progress = ScreenSharingLogIn.shared.progress(for: device.id)
        return progress.map({ !$0.phase.isBusy && $0.phase != .ready }) ?? true ? offer : nil
    }

    private var hasOtherOptions: Bool {
        switch phase {
        case .handedOff, .displayAsleep, .pairing: false
        default: true
        }
    }

    private var otherOptions: some View {
        Menu {
            if primary?.identifier != "session.tryAgain", isFailure, session.refusal != .identityChanged,
               !(phase == .screenMissing) {
                Button("Try Again", systemImage: "arrow.clockwise", action: retry)
                    .accessibilityIdentifier("session.tryAgain")
            }
            if offersCheck {
                Button {
                    showsCheck = true
                    Task { await runCheck() }
                } label: {
                    Label(check.steps.isEmpty ? "Check Connection" : "Check Again", systemImage: "stethoscope")
                }
                .disabled(check.isRunning)
                .accessibilityIdentifier("session.checkConnection")
            }
            switch logInOffer {
            case .logIn?:
                Button("Log In with Screen Sharing…", systemImage: "person.badge.key") { model.logInFromConnectingScreen() }
                    .accessibilityIdentifier("session.logIn")
            case .savePassword?:
                Button("Save Password to Log In…", systemImage: "key") { model.savePasswordForLogIn() }
                    .accessibilityIdentifier("session.logIn.savePassword")
            case nil:
                EmptyView()
            }
            if phase == .failed, session.refusal == .identityChanged, store != nil {
                Button("Forget Identity…", systemImage: "trash", role: .destructive) { confirmsForgettingIdentity = true }
                    .accessibilityIdentifier("session.forgetIdentity")
            }
            Divider()
            Button("Report a Problem…", systemImage: "exclamationmark.bubble") { showsReport = true }
                .accessibilityIdentifier("session.reportProblem")
        } label: {
            Label("Other Options", systemImage: "ellipsis.circle")
                .font(.subheadline.weight(.medium))
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .accessibilityIdentifier("session.otherOptions")
        .transition(.opacity)
    }

    /// What forgetting leads to, said truthfully: only a connection over Tailscale trusts an identity
    /// it has never seen (Local network and Private address in connection.md); anywhere else the
    /// computer's pairing QR code is the way back.
    private var forgetIdentityMessage: String {
        let first = "Do this only if Casement Host was reinstalled or reset on \(device.name)."
        guard Self.savedOnTailscale(device.host) else {
            return first + " Casement trusts a new identity only over Tailscale or from \(host.the)'s pairing QR code, so pair it one of those ways afterwards."
        }
        if device.privateAddress != nil {
            return first + " The next connection over Tailscale trusts the identity it finds there; its private address waits until then."
        }
        return first + " The next connection over Tailscale trusts the identity it finds there."
    }

    /// The saved address is on Tailscale: a `.ts.net` name or a Tailscale address, a short MagicDNS
    /// name, or (in tests) loopback standing in for one.
    static func savedOnTailscale(_ address: String) -> Bool {
        let host = NWEndpoint.Host(address)
        if VantageNetwork.isTailscaleAddress(host) { return true }
        if VantageNetwork.isLoopback(host) { return !ClientOptions.loopbackIsPrivate }
        let isLiteral = IPv4Address(address) != nil || IPv6Address(address) != nil
        return !isLiteral && !address.contains(".")
    }

    private func retry() {
        Haptics.play(.press)
        model.retry()
    }

    private func runCheck() async {
        reachability?.refresh()
        await check.run(device, tailscaleActive: reachability?.isActive ?? true,
                        otherVPNActive: reachability?.otherVPNActive ?? false)
    }

    private var checkResults: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let network = check.network, !check.steps.isEmpty {
                Text("Checked on \(network)")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            ForEach(check.steps) { step in CheckStepRow(step: step) }
            if let summary = check.summary {
                Text(summary)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("session.checkSummary")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.fill.tertiary, in: .rect(cornerRadius: 16))
        .transition(.opacity)
    }
}

/// The route under the title: its glyph beside the words, centred as one line.
private struct RouteLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            configuration.icon.imageScale(.small).accessibilityHidden(true)
            configuration.title
        }
        .multilineTextAlignment(.center)
    }
}

/// One step on the way to the picture: what it is, whether it's done (with how long it took),
/// under way (with the time so far), waiting, or waiting on the person. VoiceOver hears the step
/// and its state, never the running clock.
struct ConnectingStageRow: View {
    let title: String
    let status: ConnectingStages.Status
    var caption: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            glyph
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(isActive ? .semibold : .regular))
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.opacity)
                if let caption {
                    Text(caption)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .transition(.opacity)
                }
            }
            Spacer(minLength: 8)
            time
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .foregroundStyle(status == .waiting ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var isActive: Bool {
        if case .active = status { true } else { false }
    }

    @ViewBuilder private var glyph: some View {
        switch status {
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .transition(.scale.combined(with: .opacity))
        case .active:
            Image(systemName: "circle.dashed")
                .foregroundStyle(Color.accentColor)
                .symbolEffect(.rotate, options: .repeat(.continuous), isActive: !reduceMotion)
        case .needsYou:
            Image(systemName: "lock.fill")
                .foregroundStyle(.orange)
        case .waiting:
            Image(systemName: "circle")
        }
    }

    @ViewBuilder private var time: some View {
        switch status {
        case .done(let seconds):
            Text(ConnectingStages.formatted(seconds))
        case .active(let since):
            TimelineView(.periodic(from: since, by: 0.1)) { context in
                Text(ConnectingStages.formatted(context.date.timeIntervalSince(since)))
            }
        case .waiting, .needsYou:
            EmptyView()
        }
    }

    private var accessibilityText: String {
        let words = [title, caption].compactMap { $0 }.joined(separator: ". ")
        return switch status {
        case .done(let seconds): "\(words), done in \(ConnectingStages.formatted(seconds))"
        case .active: words
        case .waiting: "\(words), not yet"
        case .needsYou: "\(words), needs you"
        }
    }
}

/// The computer, five dots and a device: the picture on its way while connecting (a glow running
/// from the computer to the device), still and dim while it's stopped, and lit when the screen has
/// moved to another device. Still under Reduce Motion; decorative for VoiceOver (the title says it).
struct ConnectionLinkPicture: View {
    enum LinkState: Equatable {
        case flowing, stopped, moved
    }

    let computerSymbol: String
    let deviceSymbol: String
    let state: LinkState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion || state != .flowing)) { context in
            let time = state == .flowing && !reduceMotion ? context.date.timeIntervalSinceReferenceDate : nil
            HStack(spacing: 14) {
                tile(computerSymbol)
                HStack(spacing: 7) {
                    ForEach(0..<5, id: \.self) { dot in
                        Circle()
                            .fill(Color.accentColor.opacity(opacity(dot: dot, time: time)))
                            .frame(width: 7, height: 7)
                    }
                }
                tile(deviceSymbol)
                    .contentTransition(.symbolEffect(.replace))
            }
        }
        .accessibilityHidden(true)
    }

    private func tile(_ symbol: String) -> some View {
        RoundedRectangle(cornerRadius: 13, style: .continuous)
            .fill(Color.accentColor.opacity(0.16))
            .frame(width: 54, height: 54)
            .overlay {
                Image(systemName: symbol)
                    .font(.system(size: 25, weight: .medium))
                    .foregroundStyle(Color.accentColor)
            }
    }

    private func opacity(dot: Int, time: Double?) -> Double {
        switch state {
        case .stopped: return 0.2
        case .moved: return 0.3 + 0.6 * Double(dot) / 4
        case .flowing:
            // A pulse from the computer to the device once every 1.6 s; a still ramp without motion.
            guard let time else { return 0.25 + 0.6 * Double(dot) / 4 }
            let position = (time / 1.6).truncatingRemainder(dividingBy: 1) * 7 - 1
            return 0.22 + 0.78 * max(0, 1 - abs(Double(dot) - position) / 1.5)
        }
    }
}

/// Behind the card: the computer's last screen, blurred and dimmed, so it's plain which computer
/// this is; black when there's none (or the scene isn't active, like every last screen).
struct ConnectingBackdrop: View {
    let device: SavedDevice
    @Environment(\.scenePhase) private var scenePhase
    private let previews = LastScreenStore.shared

    var body: some View {
        // The picture fills the space it's given and never sets its size: drawn as an overlay and
        // clipped, since a `scaledToFill` image in a ZStack made the stack as wide as the picture,
        // and the card beside it (full width at accessibility sizes) ran off both sides.
        Color.black
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFill()
                        .blur(radius: 30, opaque: true)
                        .overlay(.black.opacity(0.4))
                        .transition(.opacity)
                }
            }
            .clipped()
            .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var image: CGImage? {
        _ = previews.revisions[device.id]
        guard scenePhase == .active, previews.isEnabled, previews.hasPicture(device.id) else { return nil }
        return previews.image(for: device.id)
    }
}
