import SwiftUI
import Network
import VantageCore

/// What a session shows until its picture arrives: which computer, what's being tried, and,
/// when it doesn't answer, why in plain words and the ways forward (Try Again, Check Connection,
/// Log In where that applies, Close), within a couple of seconds rather than after thirty.
/// Attempts carry on underneath with `ClientSession`'s backoff; the first that gets through
/// takes the card away.
struct ConnectingCard<LogInOffer: View>: View {
    let device: SavedDevice
    let session: ClientSession
    let host: HostNoun
    let isConnected: Bool
    /// "Fitting display…" or "Starting screen capture…" once signed in but before the picture.
    let preparingText: String
    let onRetry: () -> Void
    let onClose: () -> Void
    let onPairingCode: (String) -> Void
    /// Log In (or Save Password to Log In) is on the card: its sentence then says why.
    var offersLogIn = false
    /// What Casement Host said about going away, this session or an earlier one (`ScreenSessionModel.hostGoingAway`).
    var goingAway: HostGoingAway?
    @ViewBuilder var logInOffer: () -> LogInOffer

    @Environment(TailscaleReachability.self) private var reachability: TailscaleReachability?
    @Environment(DeviceStore.self) private var store: DeviceStore?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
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
    @State private var confirmsForgettingIdentity = false
    @State private var scanning = false

    /// How long before the ways forward appear on a first attempt that hasn't failed yet.
    static var slowAfter: Duration { .milliseconds(2500) }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .platformGlass(in: .circle)
                .accessibilityLabel("Close")
                .accessibilityIdentifier("session.close")
                Spacer()
            }
            .padding([.top, .horizontal], 12)

            // As tall as what it says while that fits; scrolling inside the height only when it
            // doesn't (accessibility sizes on a phone), rather than standing the screen's height.
            ViewThatFits(in: .vertical) {
                paddedContent
                ScrollView { paddedContent }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollIndicators(.hidden)
            }
        }
        // At accessibility sizes the card takes the width it's given and scrolls inside the height,
        // and stops growing at accessibility3: past it "Check Connection" broke inside the word on a
        // phone, and the title cut off.
        .frame(maxWidth: maxCardWidth)
        .fixedSize(horizontal: false, vertical: !dynamicTypeSize.isAccessibilitySize)
        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
        .platformGlass(in: .rect(cornerRadius: 24))
        .environment(\.colorScheme, .dark)
        .animation(.smooth(duration: 0.3), value: phase)
        .animation(.smooth(duration: 0.3), value: showsCheck)
        .animation(.smooth(duration: 0.3), value: check.steps)
        .haptic(trigger: phase == .notAnswering) { old, new in new && !old ? .warning : nil }
        .onAppear { reachability?.refresh() }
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
    }

    /// 360 pt; at accessibility sizes the width it's given on a phone, and at most 560 pt on a
    /// wide screen (an iPad sideways stretched it across the whole display).
    private var maxCardWidth: CGFloat {
        guard dynamicTypeSize.isAccessibilitySize else { return 360 }
        #if os(iOS)
        return horizontalSizeClass == .regular ? 560 : .infinity
        #else
        return 560
        #endif
    }

    /// The computer's icon, except at accessibility sizes on a short screen (a phone sideways),
    /// where its room keeps Try Again in view instead of half under the card's edge.
    private var showsIcon: Bool {
        #if os(iOS)
        !(dynamicTypeSize.isAccessibilitySize && verticalSizeClass == .compact)
        #else
        true
        #endif
    }

    private var paddedContent: some View {
        content
            .padding(.horizontal, dynamicTypeSize.isAccessibilitySize ? 16 : 24)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity)
    }

    // MARK: Phases

    private enum Phase: Equatable {
        case connecting, reconnecting, notAnswering, preparing, pairing, failed
    }

    private var phase: Phase {
        switch session.state {
        case .pairingRequired: return .pairing
        case .failed: return .failed
        case .connected, .authenticating: return isConnected ? .preparing : .connecting
        case .connecting, .reconnecting, .suspended, .idle:
            if session.lastFailure != nil, !session.hasConnected || hasGivenUpCallingItReconnecting { return .notAnswering }
            return session.hasConnected ? .reconnecting : .connecting
        }
    }

    @ViewBuilder private var content: some View {
        switch phase {
        case .pairing:
            PairingPrompt(host: host, computerName: device.name, errorMessage: session.pairingError, onSubmit: onPairingCode)
                .padding(.top, 4)
        case .preparing:
            VStack(spacing: 14) {
                ProgressView().controlSize(.large)
                Text(preparingText)
                    .font(.headline)
                    .contentTransition(.opacity)
            }
            .padding(.vertical, 8)
        default:
            VStack(spacing: 18) {
                header
                if showsWaysForward { waysForward }
                if showsCheck { checkResults }
            }
        }
    }

    private var header: some View {
        VStack(spacing: 10) {
            if showsIcon { DeviceIconTile(os: device.os, size: 44) }
            VStack(spacing: 4) {
                // The dot is part of the title's text, so when the title wraps it stays beside the
                // first word instead of standing alone to the left of the lines.
                Group {
                    if phase == .notAnswering || phase == .failed {
                        Text("\(Text(Image(systemName: "circle.fill")).font(.caption2).baselineOffset(1).foregroundStyle(.orange)) \(title)")
                    } else {
                        Text(title)
                    }
                }
                .font(.headline)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(title)
                .accessibilityIdentifier("session.connectingTitle")
                Text(reason)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.opacity)
                    .accessibilityIdentifier("session.connectingReason")
            }
            .accessibilityElement(children: .combine)
            if phase != .failed {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    if phase == .notAnswering {
                        Text("Still trying…").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(phase == .notAnswering ? "Still trying" : "Connecting")
            }
        }
    }

    private var title: String {
        switch phase {
        case .reconnecting: "Reconnecting to \(device.name)…"
        case .notAnswering: session.lastFailure == .refused ? "\(device.name) isn't ready" : "\(device.name) isn't answering"
        case .failed: "Couldn't connect to \(device.name)"
        default: "Connecting to \(device.name)…"
        }
    }

    /// What's being tried, or why it isn't working, in one or two plain sentences.
    private var reason: String {
        if case .pairingPaused(let until)? = session.refusal, case .failed = session.state {
            return "Too many wrong pairing codes. Pairing with \(device.name) opens again at \(until.formatted(date: .omitted, time: .shortened))."
        }
        if case .failed(let message) = session.state { return message }
        if tailscaleIsOff, usesTailscale {
            return otherVPNActive
                ? "Tailscale isn't connected on \(LocalDevice.this). Another VPN is active and may have disconnected it."
                : "Tailscale isn't connected on \(LocalDevice.this)."
        }
        guard phase == .notAnswering, let failure = session.lastFailure else { return routeLine }
        // Never "Casement Host isn't running" beside a Log In button without saying why logging in helps.
        if offersLogIn {
            return switch goingAway {
            case .restarting?: "\(device.name) is restarting. Log in to start Casement Host."
            case .loggingOut?: "\(device.name) logged out. Log in to start Casement Host."
            default: "If \(device.name) restarted, log in to start Casement Host."
            }
        }
        if goingAway == .quitting { return "Casement Host was quit on \(host.the). Open it there to connect." }
        switch failure {
        case .noAnswer:
            return "It may be asleep or turned off, or not on \(usesTailscale ? "Tailscale" : "this network") right now."
        case .refused:
            return "It answered, but Casement Host isn't running there."
        case .dropped:
            return "Casement Host on \(host.the) closed the connection before it was ready."
        }
    }

    /// "Over Tailscale", "On your local network or over Tailscale", …
    private var routeLine: String {
        guard let address = try? ConnectionAddress(host: device.host, port: String(device.port)),
              let port = NWEndpoint.Port(rawValue: address.port) else { return "" }
        if let name = ConnectionHistory.Route.testHostName(address.host) { return "On \(name)" }
        var saved = device
        saved.host = address.host
        let kinds = HostRoute.candidates(for: saved, port: port).map(\.kind)
        let last = usesTailscale ? "over Tailscale" : "at \(address.host)"
        if kinds.contains(.bonjour) { return "On your local network or \(last)" }
        if kinds.contains(.privateAddress) { return "At its private address or \(last)" }
        return last.prefix(1).uppercased() + last.dropFirst()
    }

    private var usesTailscale: Bool {
        guard let address = try? ConnectionAddress(host: device.host, port: String(device.port)) else { return true }
        return VantageNetwork.isTailscaleAddress(NWEndpoint.Host(address.host))
    }

    private var tailscaleIsOff: Bool { reachability.map { !$0.isActive } ?? false }
    private var otherVPNActive: Bool { reachability?.otherVPNActive ?? false }

    // MARK: Ways forward

    private var showsWaysForward: Bool {
        switch phase {
        case .notAnswering, .failed: true
        case .connecting, .reconnecting: isSlow || tailscaleIsOff
        default: false
        }
    }

    private var waysForward: some View {
        VStack(spacing: 10) {
            if tailscaleIsOff, usesTailscale {
                Button { TailscaleReachability.openTailscaleApp() } label: {
                    Text("Open Tailscale").frame(maxWidth: .infinity)
                }
                .buttonStyle(.onCardProminent)
            }
            if phase == .failed, session.refusal == .identityChanged {
                identityChangedWays
            } else if phase == .failed, case .pairingPaused(let until)? = session.refusal {
                // Nothing pairs until then, the pairing QR code included: the button says when.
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
            } else {
                if phase == .notAnswering || phase == .failed {
                    Button(action: retry) { Text("Try Again").frame(maxWidth: .infinity) }
                        .buttonStyle(.onCardProminent)
                        .prominentFill()
                        .accessibilityIdentifier("session.tryAgain")
                }
                logInOffer()
                // A refusal the network has nothing to do with: checking it can't help.
                if session.refusal == nil {
                    Button {
                        showsCheck = true
                        Task { await runCheck() }
                    } label: {
                        Text(check.steps.isEmpty ? "Check Connection" : "Check Again").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.onCard)
                    .disabled(check.isRunning)
                    .accessibilityIdentifier("session.checkConnection")
                }
            }
            if phase == .failed { ReportProblemButton() }
        }
        .controlSize(.large)
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    /// The computer proved another identity: Try Again would meet the same one. What helps is its
    /// new pairing QR code (which replaces the identity once it proves itself), or forgetting the
    /// old identity so the next connection over Tailscale learns the new one.
    @ViewBuilder private var identityChangedWays: some View {
        #if os(iOS)
        if PairingCodeScanner.isAvailable {
            Button { scanning = true } label: { Text("Scan Pairing QR Code").frame(maxWidth: .infinity) }
                .buttonStyle(.onCardProminent)
                .prominentFill()
                .accessibilityIdentifier("session.scanPairingCode")
                .sheet(isPresented: $scanning) {
                    PairingCodeScanner { link in
                        scanning = false
                        PairingLinkInbox.shared.opened = link
                    }
                }
        }
        #endif
        if store != nil {
            Button { confirmsForgettingIdentity = true } label: { Text("Forget Identity…").frame(maxWidth: .infinity) }
                .buttonStyle(.onCard)
                .accessibilityIdentifier("session.forgetIdentity")
                .confirmationDialog("Forget \(device.name)'s identity?", isPresented: $confirmsForgettingIdentity, titleVisibility: .visible) {
                    Button("Forget Identity", role: .destructive) {
                        store?.forgetHostKey(for: device.id)
                        onRetry()
                    }
                } message: {
                    Text(forgetIdentityMessage)
                }
        }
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
        onRetry()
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
