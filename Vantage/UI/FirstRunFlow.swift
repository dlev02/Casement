import SwiftUI

/// The first-launch flow in one place: the greeting resolves into the welcome card, Continue opens
/// the setup steps, and Connect ends it inside the first session. Full height on iPhone; a centred
/// card on iPad, in a Mac sheet and in a visionOS sheet.
struct FirstRunFlow: View {
    @Bindable var firstRun: FirstRun
    let onConnect: (SavedDevice) -> Void

    @Namespace private var markSpace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    var body: some View {
        ZStack {
            FirstRunBackdrop()
            if usesCard {
                content
                    .frame(maxWidth: 580, maxHeight: 780)
                    .background(cardBackground, in: .rect(cornerRadius: 36, style: .continuous))
                    .clipShape(.rect(cornerRadius: 36, style: .continuous))
                    .shadow(color: .black.opacity(0.12), radius: 30, y: 12)
                    .padding(32)
            } else {
                content
            }
        }
    }

    @ViewBuilder private var content: some View {
        NavigationStack {
            Group {
                switch firstRun.phase {
                case .greeting:
                    OpeningGreeting(markNamespace: markSpace) {
                        withAnimation(transition) { firstRun.greetingEnded() }
                    }
                    .transition(.opacity)
                case .welcome:
                    WelcomeCard(markNamespace: markSpace) {
                        withAnimation(transition) { firstRun.startSetup() }
                    }
                    .transition(.opacity)
                case .setup, nil:
                    SetupGuide(onConnect: onConnect, onLater: { firstRun.finish() })
                        .transition(reduceMotion ? .opacity : .asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity), removal: .opacity))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            #if os(iOS)
            // The stack paints its own background; in a card it must be the card's.
            .containerBackground(usesCard ? AnyShapeStyle(cardBackground) : AnyShapeStyle(.background), for: .navigation)
            #endif
            #if !os(macOS)
            .toolbar(firstRun.phase == .setup ? .visible : .hidden, for: .navigationBar)
            #endif
        }
        #if os(iOS)
        .scrollContentBackground(.hidden)
        #endif
    }

    private var transition: Animation {
        reduceMotion ? .easeInOut(duration: 0.25) : .spring(duration: 0.7, bounce: 0.15)
    }

    /// A card on a wide screen; the whole screen on a phone.
    private var usesCard: Bool {
        #if os(iOS)
        horizontalSizeClass == .regular
        #else
        false // a Mac or visionOS sheet is already a card
        #endif
    }

    private var cardBackground: some ShapeStyle {
        #if os(iOS)
        // White in light; the raised grey in dark, so the card stands off the black behind it.
        AnyShapeStyle(Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? .secondarySystemBackground : .systemBackground }))
        #else
        AnyShapeStyle(.background)
        #endif
    }
}

/// The welcome: the name, one line, four plain points with glyphs, and one button.
struct WelcomeCard: View {
    let markNamespace: Namespace.ID
    let onContinue: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pointsShown = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 30) {
                    CasementMark()
                        .matchedGeometryEffect(id: "mark", in: markNamespace)
                        .frame(width: 84, height: 84)
                    VStack(spacing: 8) {
                        Text("Welcome to Casement")
                            .font(.largeTitle.weight(.bold))
                            .accessibilityAddTraits(.isHeader)
                        Text("Your Mac or PC, wherever you are.")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                    }
                    .multilineTextAlignment(.center)
                    VStack(alignment: .leading, spacing: 24) {
                        ForEach(Array(Self.points.enumerated()), id: \.offset) { index, point in
                            WelcomePoint(point: point)
                                .opacity(pointsShown ? 1 : 0)
                                .offset(y: pointsShown || reduceMotion ? 0 : 10)
                                .animation(reduceMotion ? .easeOut(duration: 0.2)
                                           : .spring(duration: 0.5, bounce: 0.1).delay(0.15 + 0.07 * Double(index)),
                                           value: pointsShown)
                        }
                    }
                    .frame(maxWidth: 460, alignment: .leading)
                }
                .padding(.horizontal, 28)
                .padding(.top, 52)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            Button(action: onContinue) {
                Text("Continue").frame(maxWidth: .infinity)
            }
            .buttonStyle(.onCardProminent)
            .prominentFill()
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .frame(maxWidth: 460)
            .padding(.horizontal, 28)
            .padding(.top, 8)
            .padding(.bottom, 24)
            .accessibilityIdentifier("welcome.continue")
        }
        .onAppear { pointsShown = true }
        .accessibilityIdentifier("welcome")
    }

    struct Point {
        let symbol: String
        let title: String
        let detail: String
    }

    static let points: [Point] = [
        Point(symbol: thisDeviceSymbol, title: "Your Computer, Here",
              detail: "See its screen and work on it from \(LocalDevice.this), at home or away."),
        Point(symbol: "arrow.down.app", title: "Casement Host, Free",
              detail: "A small app on the Mac or PC shares its screen. Setup shows where to get it."),
        Point(symbol: "lock.shield", title: "Just Your Devices",
              detail: "No account and no server in between. Encrypted end to end."),
        Point(symbol: "doc.on.doc", title: "Files and Dictation",
              detail: "Send files either way, and dictate into any app on the computer."),
    ]

    private static var thisDeviceSymbol: String {
        #if os(iOS)
        LocalDevice.noun == "iPhone" ? "macbook.and.iphone" : "macbook.and.ipad"
        #elseif os(visionOS)
        "visionpro"
        #else
        "macbook"
        #endif
    }
}

private struct WelcomePoint: View {
    let point: WelcomeCard.Point
    @ScaledMetric(relativeTo: .title2) private var glyphWidth: CGFloat = 40

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: point.symbol)
                .font(.title2)
                .foregroundStyle(.tint)
                .frame(width: glyphWidth)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(point.title).font(.headline)
                Text(point.detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Presents the first-launch flow, the setup reopened later, and opens the first session when
/// either finishes. On the root of the device list (iOS, visionOS) and the Mac's main window.
struct FirstRunPresentation: ViewModifier {
    let connect: (SavedDevice) -> Void

    @Environment(DeviceStore.self) private var store
    @Environment(TailscaleReachability.self) private var reachability
    @Environment(TailscaleAccount.self) private var account
    @Bindable private var firstRun = FirstRun.shared
    /// The computer Connect chose, opened once the flow has gone (one cover at a time).
    @State private var pendingDevice: SavedDevice?
    private let pending = PendingConnection.shared

    func body(content: Content) -> some View {
        content
            // Under the flow or setup, the list isn't there for VoiceOver either.
            .accessibilityHidden(firstRun.isShowingSetup || firstRun.phase != nil)
            #if os(iOS)
            .fullScreenCover(isPresented: flowIsPresented, onDismiss: openPendingDevice) {
                flow
            }
            #else
            .sheet(isPresented: flowIsPresented, onDismiss: openPendingDevice) {
                flow
                    #if os(macOS)
                    .frame(width: 560, height: 700)
                    #else
                    .frame(width: 620, height: 760)
                    #endif
                    .interactiveDismissDisabled()
            }
            #endif
            .sheet(isPresented: $firstRun.isShowingSetup, onDismiss: openPendingDevice) {
                NavigationStack {
                    SetupGuide(onConnect: { device in
                        pendingDevice = device
                        firstRun.isShowingSetup = false
                    }, onLater: { firstRun.isShowingSetup = false })
                }
                .environment(store)
                .environment(reachability)
                .environment(account)
                #if os(macOS)
                .frame(width: 540, height: 640)
                #endif
                .appLockCurtain()
            }
            .onAppear {
                // In place at once, not sliding up over a list that flashed first.
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    firstRun.begin(hasComputers: !store.devices.isEmpty, arrivingWithRequest: arrivingWithRequest)
                }
            }
            // iCloud brought the list while the greeting or welcome was up.
            .onChange(of: store.devices.isEmpty) { _, isEmpty in
                if !isEmpty { firstRun.computersArrived() }
            }
            // A widget, Siri or a link never waits for the greeting.
            .onChange(of: pending.destination) { _, destination in
                if destination != nil, firstRun.phase == .greeting { firstRun.greetingEnded() }
            }
    }

    private var flow: some View {
        FirstRunFlow(firstRun: firstRun) { device in
            pendingDevice = device
            firstRun.finish()
        }
        .environment(store)
        .environment(reachability)
        .environment(account)
        .appLockCurtain()
    }

    private var flowIsPresented: Binding<Bool> {
        Binding(get: { firstRun.phase != nil }, set: { if !$0 && firstRun.phase != nil { firstRun.finish() } })
    }

    private var arrivingWithRequest: Bool {
        pending.destination != nil || !SharedFileInbox.shared.pending.isEmpty || ClientOptions.autoConnectHost != nil
    }

    private func openPendingDevice() {
        guard let device = pendingDevice else { return }
        pendingDevice = nil
        connect(device)
    }
}

extension View {
    /// The first-launch flow and Set Up a Computer, opening `connect` for the first session.
    func firstRunPresentation(connect: @escaping (SavedDevice) -> Void) -> some View {
        modifier(FirstRunPresentation(connect: connect))
    }
}
