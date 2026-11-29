import SwiftUI

/// Asks for the six-digit pairing code shown on the Mac or PC: the computer's name in the title,
/// six boxes the code fills, sent on the sixth digit. One transparent field over the boxes takes
/// the typing, so the number pad, AutoFill and Paste all work, and VoiceOver hears one field
/// named "Pairing code". A refused code shakes the boxes (not under Reduce Motion), clears them,
/// and shows the computer's own reason.
struct PairingPrompt: View {
    var host = HostNoun.mac
    /// The saved computer's name, for "Pair with ⟨name⟩".
    var computerName: String?
    var errorMessage: String? = nil
    let onSubmit: (String) -> Void
    @State private var code = ""
    @State private var sent = false
    @State private var shakes = 0
    @FocusState private var isCodeFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let length = 6

    var body: some View {
        VStack(spacing: 16) {
            PairingPicture(host: host).frame(maxWidth: 260).accessibilityHidden(true) // the line below says it
            VStack(spacing: 6) {
                Text(computerName.map { "Pair with \($0)" } ?? "Enter Pairing Code")
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Text("On your \(host.name), \(host.pairingInstruction)")
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("pairingError")
            }
            boxes
                .modifier(Shake(amount: reduceMotion ? 0 : 6, shakes: CGFloat(shakes)))
                .animation(reduceMotion ? nil : .linear(duration: 0.3), value: shakes)
            // For VoiceOver and a hardware keyboard's Return; a finger never needs it.
            Button("Pair") { send() }
                .buttonStyle(.onCardProminent)
                .prominentFill()
                .keyboardShortcut(.defaultAction)
                .disabled(code.count != Self.length || sent)
        }
        #if os(macOS)
        .frame(maxWidth: 360) // a session window can be far wider than an iPad; keep the prompt compact
        #endif
        .onAppear {
            isCodeFocused = true
            // A refused code comes back as a fresh prompt with the computer's reason.
            if errorMessage != nil { refused() }
        }
        .onChange(of: errorMessage) { _, message in
            if message != nil { refused() }
        }
    }

    private var boxes: some View {
        HStack(spacing: 8) {
            ForEach(0..<Self.length, id: \.self) { index in
                let digit = index < code.count ? String(Array(code)[index]) : ""
                let isActive = isCodeFocused && index == min(code.count, Self.length - 1) && !sent
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(.fill.tertiary)
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(isActive ? AnyShapeStyle(.tint) : AnyShapeStyle(.clear), lineWidth: 2)
                    }
                    .overlay {
                        Text(digit)
                            .font(.title.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.primary)
                            .contentTransition(.numericText())
                    }
                    .frame(width: 44, height: 56)
            }
        }
        .animation(.snappy(duration: 0.15), value: code)
        .accessibilityHidden(true)
        .overlay {
            // The real field: clear text and caret over the boxes, so a tap focuses it and a long
            // press offers Paste.
            TextField("", text: $code)
                .textFieldStyle(.plain)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .foregroundStyle(.clear)
                .tint(.clear)
                .font(.title)
                #if canImport(UIKit)
                .keyboardType(UIKeyboardType.digits)
                .textContentType(.oneTimeCode)
                .autocorrectionDisabled() // no word suggestions over iPad's full keyboard
                #endif
                .focused($isCodeFocused)
                .onChange(of: code) { _, value in
                    let digits = String(value.filter { $0.isASCII && $0.isNumber }.prefix(Self.length))
                    if digits != value { code = digits }
                    if digits.count < Self.length { sent = false }
                    if digits.count == Self.length, !sent { send() }
                }
                .onSubmit { send() }
                .accessibilityLabel("Pairing code")
                .accessibilityValue("\(code.count) of \(Self.length) digits")
                .accessibilityIdentifier("pairingCode")
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    private func send() {
        guard code.count == Self.length, !sent else { return }
        sent = true
        onSubmit(code)
    }

    private func refused() {
        shakes += 1
        code = ""
        sent = false
        Haptics.play(.error)
        if let errorMessage { AccessibilityNotification.Announcement(errorMessage).post() }
    }
}

/// Three quick sideways shakes as `shakes` goes up by one.
private struct Shake: GeometryEffect {
    var amount: CGFloat
    var shakes: CGFloat
    var animatableData: CGFloat {
        get { shakes }
        set { shakes = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: amount * sin(shakes * .pi * 6), y: 0))
    }
}

#if canImport(UIKit)
extension UIKeyboardType {
    /// The keyboard for a field that takes only digits. An iPhone's number pad; on an iPad the full
    /// keyboard's numbers. iPadOS shows `.numberPad` as a small pad in a popover pointing at the field
    /// (with a hardware keyboard, or the keyboard floating), which sat over the pairing prompt's
    /// title and instructions and over Add Computer's Pairing Link row.
    @MainActor static var digits: UIKeyboardType {
        UIDevice.current.userInterfaceIdiom == .pad ? .numbersAndPunctuation : .numberPad
    }
}
#endif
