import SwiftUI
import VantageCore

/// Set Up a Computer: four steps in the order a new person meets them, each with a live state that
/// turns into a check by itself, one clear action, and the finish inside the first session.
///
/// 1. Install Casement Host (the download link, Send Link, and the Mac's Dock through Handoff).
/// 2. Tailscale on this device (Open or Get), with the optional key that lists the tailnet.
/// 3. Add the computer (Add from Tailscale or Add Manually), checked for Casement Host as it lands.
/// 4. Pair and connect: where the code is on that computer, then Connect, which opens the session
///    that asks for it.
///
/// Leaving for Safari, the App Store, Tailscale or the computer is expected: `SetupMemory` keeps
/// what can't be read again, and every state is re-read when the app comes back to the front.
struct SetupGuide: View {
    /// Opens the first session; the flow ends there.
    let onConnect: (SavedDevice) -> Void
    /// Later: closes setup, which waits in Settings › Help and on the empty list.
    let onLater: () -> Void

    @Environment(DeviceStore.self) private var store
    @Environment(TailscaleReachability.self) private var reachability
    @Environment(TailscaleAccount.self) private var account
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    @State private var memory = SetupMemory.load()
    @State private var availability: HostAvailability?
    /// The computer needs pairing and this device holds its Apple Account pairing secret: Connect pairs it.
    @State private var pairsThroughAccount = false
    /// Computers saved when setup opened: one that appears after is the one being set up.
    @State private var knownComputers: Set<UUID>?
    @State private var tailscaleInstalled = TailscaleReachability.isAppInstalled
    @State private var showsAddFromTailscale = false
    @State private var showsAddManually = false
    /// Check Again bumps this to start a fresh check.
    @State private var checks = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                header
                VStack(spacing: 12) {
                    ForEach(ComputerSetupStep.allCases) { step in
                        SetupStepCard(step: step, state: state(of: step), title: title(of: step), detail: detail(of: step)) {
                            actions(for: step)
                        }
                    }
                }
            }
            .padding(.horizontal, horizontalPadding)
            .padding(.top, 8)
            .padding(.bottom, 32)
            .frame(maxWidth: 620)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.5, bounce: 0.18), value: progress)
        .haptic(trigger: progress.doneCount) { old, new in new > old ? .stepDone : nil }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Later", action: onLater)
                    .accessibilityIdentifier("setup.later")
            }
        }
        // The bar's title is for VoiceOver (it read the stack's type name with an empty one); the
        // page's own large header is what shows.
        .navigationTitle("Set Up a Computer")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(removing: .title)
        #endif
        .offersHostDownloadThroughHandoff(progress.current == .host)
        .sheet(isPresented: $showsAddFromTailscale) { TailscaleDevicesSheet().appLockCurtain() }
        .sheet(isPresented: $showsAddManually) { AddDeviceSheet().appLockCurtain() }
        .onAppear {
            if knownComputers == nil {
                // A computer remembered from before a relaunch still counts; otherwise only new ones do.
                knownComputers = Set(store.devices.map(\.id)).subtracting([memory.computerID].compactMap { $0 })
            }
        }
        .onChange(of: store.devices.map(\.id)) { _, ids in adoptNewComputer(ids) }
        .onChange(of: memory) { _, memory in memory.save() }
        .onChange(of: scenePhase) { _, phase in
            // Back from Safari, the App Store or Tailscale: read everything again.
            if phase == .active {
                reachability.refresh()
                tailscaleInstalled = TailscaleReachability.isAppInstalled
            }
        }
        .task(id: probeKey) { await watchComputer() }
        .accessibilityIdentifier("setup")
    }

    // MARK: Header

    private var stepText: String {
        progress.canConnect && progress.hostSeen ? "Ready to connect" : "Step \(progress.current.number) of \(ComputerSetupStep.allCases.count)"
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Set Up a Computer")
                .font(.largeTitle.weight(.bold))
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 10) {
                ProgressView(value: Double(progress.doneCount), total: Double(ComputerSetupStep.allCases.count - 1))
                    .tint(.green)
                    .frame(maxWidth: 120)
                    .accessibilityHidden(true)
                Text(stepText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .contentTransition(.numericText())
            }
            // The bar alone read "33%" at step 1 and again at step 3; this says what's on screen.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(stepText)
        }
        .padding(.top, 4)
    }

    // MARK: State

    private var computer: SavedDevice? {
        memory.computerID.flatMap { id in store.devices.first { $0.id == id } }
    }

    private var progress: SetupProgress {
        SetupProgress(memory: memory, tailscaleActive: reachability.isActive,
                      computerName: computer?.name, availability: availability)
    }

    private func state(of step: ComputerSetupStep) -> SetupStepState {
        if progress.isDone(step) { return .done }
        if step == progress.current { return .current }
        if step == .host && memory.hostAcknowledged { return .waiting }
        return .upcoming
    }

    /// Changes whenever the computer should be checked afresh.
    private var probeKey: String {
        guard let computer, scenePhase == .active else { return "idle" }
        return "\(computer.id):\(computer.host):\(computer.port):\(reachability.isActive):\(checks)"
    }

    private var host: HostNoun { computer?.hostNoun ?? .mac }

    // MARK: Words

    private func title(of step: ComputerSetupStep) -> String {
        switch step {
        case .host: "Install Casement Host"
        case .tailscale: tailscaleInstalled || reachability.isActive ? "Turn On Tailscale" : "Get Tailscale"
        case .computer: "Add the Computer"
        case .connect: "Pair and Connect"
        }
    }

    private func detail(of step: ComputerSetupStep) -> String {
        switch step {
        case .host:
            if progress.hostSeen, let computer { return "Running on \(computer.name)." }
            if memory.hostAcknowledged { return "Casement looks for it once the computer is added." }
            return "Free, for a Mac or a Windows PC. Open the link there."
        case .tailscale:
            if reachability.isActive { return "Connected on \(LocalDevice.this)." }
            if reachability.otherVPNActive { return "Another VPN is active on \(LocalDevice.this) and may have disconnected Tailscale." }
            return "Your private network to the computer. Sign in with the same account on both."
        case .computer:
            if let computer { return computer.name }
            return "Pick it from your Tailscale devices, or type its name."
        case .connect:
            return connectDetail
        }
    }

    private var connectDetail: String {
        guard let computer else { return "On the computer, Casement Host shows a code to enter here, once." }
        switch availability {
        case .ready, .online: return "\(computer.name) is paired and ready."
        case .needsPermission:
            return "Casement Host on \(computer.name) still needs \(host.isWindows ? "its permissions" : "Screen Recording and Accessibility"). Its setup window shows how."
        case .incompatible: return "Casement Host on \(computer.name) needs an update."
        case .identityChanged: return "\(computer.name) answered with a different identity. Check it in Edit Computer."
        case .unavailable: return "\(computer.name) isn't answering yet. Check that Casement Host and Tailscale are running on it."
        case .pairingRequired where pairsThroughAccount: return "\(computer.name) pairs through your Apple Account."
        default: return "On \(computer.name), \(host.pairingInstruction) Then connect and enter the code."
        }
    }

    // MARK: Actions

    @ViewBuilder private func actions(for step: ComputerSetupStep) -> some View {
        switch step {
        case .host:
            VStack(alignment: .leading, spacing: 12) {
                GetHostLink()
                #if os(iOS)
                Text("While this is open, your Mac's Dock offers the link too.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                #endif
                Button("Continue") { memory.hostAcknowledged = true }
                    .buttonStyle(.onCard)
                    .accessibilityHint("Moves on; this step checks itself once the computer is added")
            }
        case .tailscale:
            VStack(alignment: .leading, spacing: 14) {
                Button(tailscaleInstalled ? "Open Tailscale" : "Get Tailscale") { TailscaleReachability.openTailscaleApp() }
                    .buttonStyle(.onCardProminent)
                    .prominentFill()
                tailscaleKeyRow
            }
        case .computer:
            if computer == nil {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { addButtons(wraps: false) }
                    VStack(alignment: .leading, spacing: 10) { addButtons(wraps: false) }
                    VStack(alignment: .leading, spacing: 10) { addButtons(wraps: true) }
                }
            }
        case .connect:
            connectActions
        }
    }

    /// The optional key: lists the tailnet's computers in Add from Tailscale. Clearly optional.
    private var tailscaleKeyRow: some View {
        NavigationLink {
            TailscaleAccountScreen()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: account.isSignedIn ? "checkmark.circle.fill" : "key.horizontal")
                    .foregroundStyle(account.isSignedIn ? Color.green : Color.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(account.isSignedIn ? "Tailscale Key Added" : "Add a Tailscale Key (Optional)")
                        .font(.subheadline.weight(.medium))
                    Text("Lets Casement list your computers by name.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("setup.tailscaleKey")
    }

    /// Titles stay on one line unless even a stack of them doesn't fit (the largest text sizes).
    @ViewBuilder private func addButtons(wraps: Bool) -> some View {
        Button { showsAddFromTailscale = true } label: {
            Text("Add from Tailscale…").fixedSize(horizontal: !wraps, vertical: true)
        }
        .buttonStyle(.onCardProminent)
        .prominentFill()
        .accessibilityIdentifier("setup.addFromTailscale")
        Button { showsAddManually = true } label: {
            Text("Add Manually…").fixedSize(horizontal: !wraps, vertical: true)
        }
        .buttonStyle(.onCard)
        .accessibilityIdentifier("setup.addManually")
    }

    @ViewBuilder private var connectActions: some View {
        if let computer {
            VStack(alignment: .leading, spacing: 12) {
                if availability == nil || availability == .checking {
                    HStack(spacing: 12) {
                        ComputerSearchAnimation(computerSymbol: computer.hostNoun.symbol,
                                                accessibilityText: "Checking \(computer.name)")
                            .scaleEffect(0.7, anchor: .leading)
                            .frame(height: 60, alignment: .leading)
                    }
                    .transition(.opacity)
                }
                Button {
                    SetupMemory.forget()
                    onConnect(computer)
                } label: {
                    Text("Connect to \(computer.name)")
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.onCardProminent)
                .prominentFill()
                .controlSize(.large)
                .disabled(!progress.canConnect)
                .accessibilityIdentifier("setup.connect")
                if availability == .unavailable {
                    Button("Check Again") {
                        availability = nil
                        checks += 1
                    }
                        .buttonStyle(.onCard)
                }
            }
        }
    }

    // MARK: Watching

    /// The newest computer saved since setup opened becomes the one it's working towards.
    private func adoptNewComputer(_ ids: [UUID]) {
        if let id = memory.computerID, !ids.contains(id) {
            memory.computerID = nil // removed meanwhile
            availability = nil
        }
        guard memory.computerID == nil, let known = knownComputers,
              let newest = ids.last(where: { !known.contains($0) }) else { return }
        memory.computerID = newest
        availability = nil
    }

    /// Checks the computer for Casement Host while setup is in front: every few seconds until it
    /// answers, then now and then, so pairing done meanwhile shows up. Stops with the view.
    private func watchComputer() async {
        guard let computer, scenePhase == .active else { return }
        let identity = (try? KeychainStore(service: "com.benjaminlevinson.vantage.client").loadOrCreateIdentity()) ?? DeviceIdentity()
        while !Task.isCancelled {
            let result = await HostAvailabilityProbe.probe(computer, identity: identity, timeout: .seconds(4))
            guard !Task.isCancelled else { return }
            availability = result.availability
            pairsThroughAccount = result.pairsThroughAccount
            if let platform = result.platform { store.recordPlatforms([computer.id: platform]) }
            if let model = result.model { store.recordModel(model, for: computer.id) }
            let settled = [.ready, .online, .pairingRequired].contains(result.availability)
            do { try await Task.sleep(for: .seconds(settled ? 10 : 3)) } catch { return }
        }
    }

    private var horizontalPadding: CGFloat {
        #if os(iOS)
        horizontalSizeClass == .compact ? 20 : 32
        #else
        32
        #endif
    }
}

/// One step: a number that becomes a green check, the title and one line under it, and, while it's
/// the step to work on, its actions. Finished steps settle to a single line; the next one opens.
/// Where a step stands, as its card shows it.
enum SetupStepState: Equatable {
    /// Not reached yet.
    case upcoming
    /// The one to work on now.
    case current
    /// Moved past, waiting to check itself (Casement Host, until the computer answers).
    case waiting
    case done
}

struct SetupStepCard<Actions: View>: View {
    let step: ComputerSetupStep
    let state: SetupStepState
    let title: String
    let detail: String
    @ViewBuilder var actions: Actions

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 14) {
                SetupStepBadge(number: step.number, state: state)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 6 }
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(state == .upcoming ? .secondary : .primary)
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .contentTransition(.opacity)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Text("Step \(step.number), \(title), \(stateWords)"))
            .accessibilityValue(Text(detail))
            if state == .current {
                actions
                    .padding(.leading, SetupStepBadge.size + 14)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(background, in: .rect(cornerRadius: 22, style: .continuous))
        .overlay {
            if state == .current {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.35), lineWidth: 1)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("setup.step.\(step.number)")
    }

    private var stateWords: String {
        switch state {
        case .done: "done"
        case .current: "to do now"
        case .waiting: "waiting"
        case .upcoming: "not started"
        }
    }

    private var background: some ShapeStyle {
        #if os(visionOS)
        AnyShapeStyle(.regularMaterial)
        #else
        state == .current ? AnyShapeStyle(.fill.tertiary) : AnyShapeStyle(.fill.quaternary)
        #endif
    }
}

/// The step's number in a ring; a spinner while it waits on something; a green check once done.
struct SetupStepBadge: View {
    static let size: CGFloat = 30
    let number: Int
    let state: SetupStepState

    var body: some View {
        ZStack {
            switch state {
            case .done:
                Image(systemName: "checkmark")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: Self.size, height: Self.size)
                    .background(Color.green.gradient, in: .circle)
                    // A checkmark symbol reads as "Selected" wherever it surfaces (the badge's
                    // hiding didn't reach it inside the step's combined element): it says Done.
                    .accessibilityLabel("Done")
                    .accessibilityRemoveTraits(.isSelected)
                    .transition(.scale(scale: 0.5).combined(with: .opacity))
            case .waiting:
                ProgressView()
                    .controlSize(.small)
                    .frame(width: Self.size, height: Self.size)
                    .transition(.opacity)
            case .current, .upcoming:
                Text("\(number)")
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                    .foregroundStyle(state == .current ? Color.accentColor : .secondary)
                    .frame(width: Self.size, height: Self.size)
                    .overlay(Circle().strokeBorder(state == .current ? Color.accentColor : Color.secondary.opacity(0.4), lineWidth: 1.5))
                    .transition(.opacity)
            }
        }
        .accessibilityHidden(true)
    }
}
