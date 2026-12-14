#if os(iOS) || os(visionOS)
import GameController
import SwiftUI
import UIKit
@preconcurrency import VisionKit
import VantageCore

/// Select Text: the computer's picture frozen as it was, with Apple's Live Text over it, so text the
/// computer won't let you select (a serial number in About This Mac, a label, a dialog, a video)
/// can be selected and copied here. It covers the whole session over black, the picture exactly
/// where it was, and the strip gives way to one Done. VoiceOver stays inside it (modal) until it
/// closes. The session model owns when it opens and closes (`ScreenSessionModel.beginSelectText`).
struct SelectTextScreen: View {
    let model: ScreenSessionModel
    /// Where the live picture was fitted (`PictureLayout.area`, or the half above the fold), so the
    /// frozen one opens exactly over it; nil fits the whole screen.
    let pictureArea: CGRect?
    /// Done sits where the strip was.
    let doneAlignment: Alignment
    let doneInsets: EdgeInsets

    @State private var reading = SelectTextReading.reading
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let image = model.selectTextImage {
                SelectTextRepresentable(image: image, pictureArea: pictureArea, screenLabel: "Screen of \(model.device.name)",
                                        onReading: { reading = $0 }, onLeave: { model.endSelectText() })
                    .ignoresSafeArea()
                    .transition(.opacity)
            }
            if model.selectTextImage == nil || reading == .reading {
                // VisionKit shows nothing while it reads.
                ProgressView()
                    .controlSize(.large)
                    .tint(.white)
                    .padding(18)
                    .platformGlass(in: .rect(cornerRadius: 20))
                    .accessibilityLabel("Reading text")
                    .transition(.opacity)
            }
            if reading == .nothing {
                Label("No text found", systemImage: "text.viewfinder")
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .platformGlass(in: .capsule)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .padding(.top, 12)
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                    .allowsHitTesting(false)
            }
            Button("Done") { model.endSelectText() }
                .font(.body.weight(.semibold))
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .accessibilityIdentifier("session.selectText.done")
                .padding(doneInsets)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: doneAlignment)
                #if os(iOS)
                .ignoresSafeArea(.container, edges: .horizontal)
                #endif
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .smooth(duration: 0.25), value: reading)
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .smooth(duration: 0.2), value: model.selectTextImage == nil)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .onChange(of: reading) { _, reading in
            if reading == .nothing { AccessibilityNotification.Announcement("No text found").post() }
        }
    }
}

/// How far Live Text has got with the frozen picture.
enum SelectTextReading: Equatable {
    case reading, ready, nothing
}

private struct SelectTextRepresentable: UIViewRepresentable {
    let image: CGImage
    let pictureArea: CGRect?
    let screenLabel: String
    let onReading: (SelectTextReading) -> Void
    let onLeave: () -> Void

    func makeUIView(context: Context) -> SelectTextView {
        SelectTextView()
    }

    func updateUIView(_ view: SelectTextView, context: Context) {
        view.onReading = onReading
        view.onLeave = onLeave
        view.pictureArea = pictureArea
        view.screenLabel = screenLabel
        view.show(image)
    }

    static func dismantleUIView(_ view: SelectTextView, coordinator: ()) {
        view.stopReading()
    }
}

/// The frozen picture in a scroll view that pinches to zoom (small text), with VisionKit's
/// `ImageAnalysisInteraction` on the image: Apple's own selection handles, Copy, Look Up and
/// Translate, and tappable links, phone numbers and dates. The image view always has the picture's
/// exact shape, so VisionKit's idea of where the text is (`contentsRect`) holds at every zoom.
final class SelectTextView: UIView, UIScrollViewDelegate {
    var onReading: (SelectTextReading) -> Void = { _ in }
    var onLeave: () -> Void = {}
    var pictureArea: CGRect? {
        didSet { if pictureArea != oldValue { setNeedsLayout() } }
    }
    var screenLabel = "" {
        didSet { imageView.accessibilityLabel = screenLabel }
    }

    private let scrollView = UIScrollView()
    /// What zooms: the whole screen's worth, with the picture where it was.
    private let canvas = UIView()
    private let imageView = UIImageView()
    private let interaction = ImageAnalysisInteraction()
    private var shownImage: CGImage?
    private var reading: Task<Void, Never>?
    /// What the picture was last placed for; a change (a rotation, a new picture) places it again.
    private var placed: Placement?
    private static let log = Log(.session)
    /// One for the app: making one is expensive, and it's only ever asked about one picture at a time.
    private static let analyzer = ImageAnalyzer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        accessibilityViewIsModal = true
        scrollView.delegate = self
        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = 6
        scrollView.bouncesZoom = true
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.backgroundColor = .black
        addSubview(scrollView)
        scrollView.addSubview(canvas)
        imageView.contentMode = .scaleToFill // its frame is already the picture's exact shape
        imageView.isUserInteractionEnabled = true
        imageView.isAccessibilityElement = true
        imageView.accessibilityTraits = .image
        imageView.addInteraction(interaction)
        interaction.preferredInteractionTypes = .automaticTextOnly
        interaction.isSupplementaryInterfaceHidden = true
        canvas.addSubview(imageView)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Reads `image` the first time it's shown here.
    func show(_ image: CGImage) {
        guard image !== shownImage else { return }
        shownImage = image
        imageView.image = UIImage(cgImage: image)
        interaction.analysis = nil
        setNeedsLayout()
        read(image)
    }

    func stopReading() {
        reading?.cancel()
        reading = nil
    }

    private func read(_ image: CGImage) {
        reading?.cancel()
        onReading(.reading)
        let started = ContinuousClock.now
        reading = Task { [weak self] in
            let configuration = ImageAnalyzer.Configuration([.text, .machineReadableCode])
            do {
                let analysis = try await Self.analyzer.analyze(image, orientation: .up, configuration: configuration)
                guard let self, !Task.isCancelled, image === shownImage else { return }
                interaction.analysis = analysis
                let found = analysis.hasResults(for: .text) || analysis.hasResults(for: .machineReadableCode)
                let elapsed = ContinuousClock.now - started
                Self.log.info("select text: read in \(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000, privacy: .public) ms, \(found ? "text found" : "no text", privacy: .public)")
                onReading(found ? .ready : .nothing)
            } catch {
                guard let self, !Task.isCancelled else { return }
                Self.log.error("select text: Live Text failed: \(error.localizedDescription, privacy: .public)")
                onReading(.nothing)
            }
        }
    }

    // MARK: Layout

    private struct Placement: Equatable {
        var size: CGSize
        var area: CGRect?
        var image: ObjectIdentifier?
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if scrollView.frame != bounds { scrollView.frame = bounds }
        let placement = Placement(size: bounds.size, area: pictureArea, image: shownImage.map(ObjectIdentifier.init))
        guard placement != placed, bounds.width > 0, bounds.height > 0 else { return }
        placed = placement
        // A rotation: back to the whole picture, fitted to the new shape, the selection kept.
        scrollView.zoomScale = 1
        canvas.frame = CGRect(origin: .zero, size: bounds.size)
        scrollView.contentSize = bounds.size
        placePicture()
    }

    /// The picture exactly where the live one was drawn before any pan (`PointerMapping`).
    private func placePicture() {
        guard let image = shownImage else { return }
        let size = CGSize(width: image.width, height: image.height)
        let rect = PointerMapping(displaySize: size, viewSize: bounds.size, area: pictureArea).videoRect
        guard imageView.frame != rect else { return }
        imageView.frame = rect
        interaction.setContentsRectNeedsUpdate()
    }

    // MARK: Zoom

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { canvas }

    // MARK: Keys

    /// Only with a hardware keyboard, like the picture: holding first responder without one let
    /// iOS 27's system menus raise the software keyboard (client.md, No system menus).
    override var canBecomeFirstResponder: Bool {
        GCKeyboard.coalesced != nil && !ClientOptions.ignoresHardwareKeyboard
    }

    private var keyboardObserver: (any NSObjectProtocol)?

    /// Takes the keyboard now if one is connected, and whenever one connects while it's up.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        let center = NotificationCenter.default
        guard window != nil else {
            if let keyboardObserver { center.removeObserver(keyboardObserver) }
            keyboardObserver = nil
            return
        }
        if keyboardObserver == nil {
            keyboardObserver = center.addObserver(forName: .GCKeyboardDidConnect, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self, self.window != nil { _ = self.becomeFirstResponder() } }
            }
        }
        DispatchQueue.main.async { [weak self] in _ = self?.becomeFirstResponder() }
    }

    /// Escape goes back to the live session.
    override var keyCommands: [UIKeyCommand]? {
        let escape = UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(leave))
        escape.wantsPriorityOverSystemBehavior = true
        return [escape]
    }

    /// ⌃⌥⌘S too, matched by key code as the picture matches it: as a key command, Option turned
    /// its character into another one and it never matched.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if presses.contains(where: { $0.key.map(RemoteInteractionView.isSelectTextChord) == true }) {
            onLeave()
            return
        }
        super.pressesBegan(presses, with: event)
    }

    @objc private func leave() { onLeave() }

    override func accessibilityPerformEscape() -> Bool {
        onLeave()
        return true
    }
}
#endif
