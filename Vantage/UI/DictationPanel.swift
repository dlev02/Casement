import SwiftUI
import VantageCore
#if canImport(Speech)
import Speech
#endif

/// The glass card that shows a dictation. The words are the card: large and live as they are
/// recognised, a one-line prompt before the first, editable once listening stops. Under them,
/// compact round buttons: Cancel, the microphone (one tap mutes and unmutes, the words stay), the
/// language, then Undo, Send + Return and Send. After Send the card stays a moment with Undo, which
/// takes the text back off the computer and puts it back here.
struct DictationPanel: View {
    @Bindable var dictation: DictationController
    /// macOS drops typed text while a secure field has focus; offer Copy instead of Send then.
    let isTypingBlocked: Bool
    /// What was last sent and how it can be taken back (nil: nothing, or other input since).
    var undo: DictationUndo?
    /// The engine this device would use now, for the language button's choices.
    var route: DictationRoute = .iPad
    var host = HostNoun(.macOS)
    let onCopy: (String) -> Void
    /// Opens the recent dictations (hidden while Settings has the history off).
    let onShowHistory: () -> Void
    var onMicrophone: () -> Void = {}
    var onUndo: () -> Void = {}
    var onLanguageChanged: () -> Void = {}

    @AppStorage(DictationHistory.enabledKey) private var savesHistory = true
    @AppStorage(DictationLanguage.key) private var languageIdentifier = ""

    @FocusState.Binding var editorFocused: Bool
    @State private var isChoosingLanguage = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.openURL) private var openURL
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #endif

    /// Keep the field and its actions above a landscape phone's keyboard.
    private var compactEditor: Bool {
        #if os(iOS)
        editorFocused && verticalSizeClass == .compact
        #else
        false
        #endif
    }

    private var compactReview: Bool {
        #if os(iOS)
        dictation.phase == .review && (compactEditor || dynamicTypeSize.isAccessibilitySize)
        #else
        false
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compactReview ? 6 : 12) {
            if !compactEditor { topLine }
            words
            if isTypingBlocked, canSend, !compactReview {
                Label("A password field on \(host.the) is blocking typing. Copy the text instead.", systemImage: "key.fill")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            buttons
                .dynamicTypeSize(...(compactReview ? DynamicTypeSize.accessibility2 : .accessibility5))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, compactReview ? 8 : 16)
        .frame(maxWidth: compactReview ? 800 : 520, alignment: .leading)
        .platformGlass(in: .rect(cornerRadius: 28))
        .animation(dictation.isActive ? (reduceMotion ? .easeInOut(duration: 0.15) : .smooth(duration: 0.25)) : nil,
                   value: dictation.phase)
        .disabled(!dictation.isActive)
        .onDisappear { isChoosingLanguage = false }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Dictation")
        .accessibilityIdentifier("dictation.panel")
    }

    // MARK: Top line

    /// What the card is doing, small, with the clock while recording, and History on the right.
    /// Engine names show only once there is text, and only when they say something.
    private var topLine: some View {
        HStack(spacing: 6) {
            statusIndicator
            Text(statusTitle)
                .lineLimit(2)
                .contentTransition(.opacity)
            if let startedAt = dictation.startedAt, dictation.phase == .listening {
                TimelineView(.periodic(from: startedAt, by: 1)) { context in
                    elapsedTime(dictation.elapsed(at: context.date))
                }
            } else if dictation.phase == .paused {
                elapsedTime(dictation.elapsedBeforePause)
            }
            Spacer(minLength: 8)
            if let engineName {
                Label(engineName, systemImage: dictation.route.symbol)
                    .labelStyle(.titleAndIcon)
                    .lineLimit(1)
            }
            if savesHistory {
                Button {
                    if dictation.isActive { onShowHistory() }
                } label: {
                    Image(systemName: "clock")
                        .font(.body)
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(.borderless)
                .tint(.secondary)
                #if os(iOS)
                .frame(minWidth: 44, minHeight: 36)
                .contentShape(.rect)
                #endif
                .accessibilityLabel("Dictation History")
                .help("Dictation History")
                .accessibilityIdentifier("dictation.history")
            }
        }
        .font(.footnote.weight(.medium))
        .foregroundStyle(.secondary)
        .frame(minHeight: 30)
        // A status line, not reading matter: past this size "Listening" broke inside the word
        // beside the clock and History.
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }

    private func elapsedTime(_ seconds: TimeInterval) -> some View {
        Text(Duration.seconds(seconds), format: .time(pattern: .minuteSecond))
            .monospacedDigit()
    }

    private var engineName: String? {
        switch dictation.phase {
        case .transcribing: dictation.route == .iPad ? nil : dictation.route.label
        case .review: dictation.resultEngine.map(DictationRoute.label(for:))
        default: nil
        }
    }

    @ViewBuilder private var statusIndicator: some View {
        switch dictation.phase {
        case .listening:
            Circle()
                .fill(.red)
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)
        case .paused:
            Image(systemName: "mic.slash.fill")
                .accessibilityHidden(true)
        case .preparing, .transcribing:
            ProgressView().controlSize(.mini)
        case .review:
            Image(systemName: "text.cursor")
                .accessibilityHidden(true)
        case .sent:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .accessibilityHidden(true)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                .accessibilityHidden(true)
        case .idle:
            EmptyView()
        }
    }

    private var statusTitle: String {
        switch dictation.phase {
        case .idle: ""
        case .preparing(let progress?): "Downloading speech model \(progress.formatted(.percent.precision(.fractionLength(0))))"
        case .preparing: "Getting ready…"
        case .listening: "Listening"
        case .paused: "Muted"
        case .transcribing: if case .mac = dictation.route { "Transcribing on \(host.name)…" } else { "Transcribing…" }
        case .review: "Review"
        case .sent: "Sent to \(host.name)"
        case .failed(let failure): failure.title
        }
    }

    // MARK: Words

    private var wordsFont: Font {
        #if os(iOS)
        horizontalSizeClass == .regular ? .title2 : .title3
        #else
        .title3
        #endif
    }

    private var reviewLines: Int {
        if compactEditor { return 1 }
        #if os(iOS)
        if verticalSizeClass == .compact, dynamicTypeSize.isAccessibilitySize { return 2 }
        #endif
        return dynamicTypeSize.isAccessibilitySize ? 3 : 7
    }

    @ViewBuilder private var words: some View {
        switch dictation.phase {
        case .review:
            if compactReview, dictation.interruption != nil || (isTypingBlocked && canSend) {
                HStack(spacing: 12) {
                    if let interruption = dictation.interruption {
                        Label("Dictation interrupted.", systemImage: "exclamationmark.triangle")
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(interruption)
                    }
                    if isTypingBlocked, canSend {
                        Label("Password field. Copy only.", systemImage: "key.fill")
                    }
                }
                .font(.footnote)
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                .fixedSize(horizontal: false, vertical: true)
            } else if let interruption = dictation.interruption {
                Label(interruption, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            TextField("Nothing was recognized. Try again, or type here.", text: $dictation.text, axis: .vertical)
                // Scroll the text inside the field so the buttons always stay within reach.
                .lineLimit(1...reviewLines)
                .focused($editorFocused)
                .font(wordsFont)
                .accessibilityLabel("Transcript")
                .accessibilityIdentifier("dictation.transcript")
        case .sent:
            scrolling(Text(dictation.sentText).foregroundStyle(.secondary))
        case .failed(let failure):
            VStack(alignment: .leading, spacing: 8) {
                Text(failure.message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !dictation.text.isEmpty {
                    scrolling(Text(dictation.text))
                }
            }
        case .preparing(let progress?):
            ProgressView(value: progress)
                .accessibilityLabel("Speech model download")
        case .preparing:
            prompt("Getting the microphone ready…")
        default:
            liveWords
        }
    }

    /// Final words in the primary colour; the volatile guess trails in secondary. On the Mac's
    /// engine this is a preview; its text replaces it. A tap stops listening and opens the words
    /// for editing.
    @ViewBuilder private var liveWords: some View {
        let transcript = dictation.transcript
        let committed = transcript.committed
        if committed.isEmpty && transcript.volatile.isEmpty {
            prompt(placeholder)
        } else {
            scrolling(Text("\(committed)\(committed.isEmpty ? "" : " ")\(Text(transcript.volatile).foregroundStyle(.secondary))"))
                .opacity(dictation.phase == .transcribing ? 0.55 : 1)
                .contentShape(.rect)
                .onTapGesture { if canEdit { edit() } }
                .accessibilityAction(named: "Edit") { if canEdit { edit() } }
        }
    }

    private var placeholder: String {
        switch dictation.phase {
        case .paused: return String(localized: "Muted. Tap the microphone to keep going.")
        case .transcribing: return ""
        default:
            if dictation.route != .iPad, !dictation.hasLivePreview {
                return String(localized: "Speak now. \(dictation.route.label) writes it out when you stop.")
            }
            return String(localized: "Speak now…")
        }
    }

    private func prompt(_ text: String) -> some View {
        Text(text)
            .font(wordsFont)
            .foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func scrolling(_ text: Text) -> some View {
        ScrollView {
            text
                .font(wordsFont)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.bottom)
        .frame(maxHeight: 180)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var canEdit: Bool { dictation.phase == .listening || dictation.phase == .paused }

    private func edit() {
        dictation.stop(then: .review)
        editorFocused = true
    }

    // MARK: Buttons

    private var canSend: Bool {
        switch dictation.phase {
        case .listening, .paused: true
        case .review: !dictation.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        default: false
        }
    }

    /// The row with labeled Send pills where they fit (iPad, Mac, Vision Pro, landscape phone),
    /// falling back to tighter spacing and compact round buttons on a narrow phone or large text.
    private var buttons: some View {
        ViewThatFits(in: .horizontal) {
            buttonRow(spacing: 10, labeledSend: true)
            buttonRow(spacing: 6, labeledSend: true)
            buttonRow(spacing: 10, labeledSend: false)
            buttonRow(spacing: 4, labeledSend: false)
            buttonRow(spacing: 4, labeledSend: false, onlyUsable: true)
        }
    }

    /// `onlyUsable` is for a card beside a vertical control strip on an iPhone: Undo works only
    /// once the text is sent and the Send buttons only before, so just the ones that work show.
    private func buttonRow(spacing: CGFloat, labeledSend: Bool, onlyUsable: Bool = false) -> some View {
        HStack(spacing: spacing) {
            RoundButton(title: dictation.isSent ? "Close" : "Cancel", symbol: "xmark") {
                guard dictation.isActive else { return }
                if dictation.isSent { dictation.closeSent() } else { dictation.cancel() }
            }
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("dictation.cancel")
            microphoneButton
            languageButton
            Spacer(minLength: 0)
            if case .failed(let failure) = dictation.phase, failure.opensSettings {
                Button("Open Settings") {
                    guard dictation.isActive else { return }
                    if let url = failure.settings?.url { openURL(url) }
                    dictation.cancel()
                }
                .buttonStyle(.onCardProminent)
                .controlSize(.large)
            } else {
                if !onlyUsable || dictation.isSent { undoButton }
                if onlyUsable && dictation.isSent {
                    EmptyView()
                } else if isTypingBlocked || isFailedWithText {
                    if labeledSend {
                        PillButton(title: "Copy", isProminent: true) {
                            Label("Copy", systemImage: "doc.on.doc")
                        } action: {
                            copyText()
                        }
                        .disabled(dictation.text.isEmpty)
                    } else {
                        RoundButton(title: "Copy", symbol: "doc.on.doc", isProminent: true) {
                            copyText()
                        }
                        .disabled(dictation.text.isEmpty)
                    }
                } else {
                    sendReturnButton(labeled: labeledSend)
                    sendButton(labeled: labeledSend)
                }
            }
        }
    }

    @ViewBuilder private func sendReturnButton(labeled: Bool) -> some View {
        let action = { dictation.stop(then: .send(pressReturn: true)) }
        Group {
            if labeled {
                PillButton(title: "Send + Return") {
                    HStack(spacing: 4) {
                        Text("Send")
                        Image(systemName: "return")
                            .font(.footnote.weight(.bold))
                            .accessibilityHidden(true)
                    }
                } action: {
                    action()
                }
            } else {
                RoundButton(title: "Send + Return", symbol: "return", action: action)
            }
        }
        .disabled(!canSend)
        .accessibilityHint("Types the text on \(host.the), then presses Return.")
        .accessibilityIdentifier("dictation.sendReturn")
    }

    @ViewBuilder private func sendButton(labeled: Bool) -> some View {
        let action = { dictation.stop(then: .send(pressReturn: false)) }
        Group {
            if labeled {
                PillButton(title: "Send", isProminent: true) {
                    Text("Send")
                } action: {
                    action()
                }
            } else {
                RoundButton(title: "Send", symbol: "arrow.up", isProminent: true, action: action)
            }
        }
        .keyboardShortcut(.defaultAction)
        .disabled(!canSend)
        .accessibilityHint("Types the text on \(host.the).")
        .accessibilityIdentifier("dictation.send")
    }

    private func copyText() {
        guard dictation.isActive, !dictation.text.isEmpty else { return }
        onCopy(dictation.text)
        dictation.cancel()
    }

    private var isFailedWithText: Bool {
        if case .failed = dictation.phase { !dictation.text.isEmpty } else { false }
    }

    /// One tap mutes (the words and the recording stay open) and unmutes; once listening has
    /// ended it starts again, adding to the words.
    private var microphoneButton: some View {
        let phase = dictation.phase
        let isPreparing = if case .preparing = phase { true } else { false }
        let title: String = switch phase {
        case .listening: String(localized: "Mute")
        case .paused: String(localized: "Unmute")
        default: String(localized: "Dictate")
        }
        let symbol = switch phase {
        case .listening: "mic.fill"
        case .paused: "mic.slash.fill"
        default: "mic"
        }
        return RoundButton(title: title, symbol: symbol, level: phase == .listening && !reduceMotion ? dictation.level : nil,
                           isActive: phase == .listening) {
            switch dictation.phase {
            case .listening: dictation.pause()
            case .paused: dictation.resume()
            case .review, .failed, .sent: onMicrophone()
            case .idle, .preparing, .transcribing: break
            }
        }
        .disabled(phase == .idle || phase == .transcribing || isPreparing)
        .accessibilityValue(phase == .listening ? "Listening" : phase == .paused ? "Muted" : "")
        .accessibilityIdentifier(phase == .listening ? "dictation.pause" : phase == .paused ? "dictation.resume" : "dictation.microphone")
    }

    private var languageButton: some View {
        Button {
            if dictation.isActive { isChoosingLanguage = true }
        } label: {
            Text(badge)
                .font(.subheadline.weight(.semibold))
                .monospaced()
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                // The badge sits in the round buttons' fixed circle, like their symbols.
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .frame(width: RoundButton.side, height: RoundButton.side)
        }
        .buttonStyle(.onCard)
        .buttonBorderShape(.circle)
        .accessibilityLabel("Language")
        .accessibilityValue(DictationLanguage.name(of: DictationLanguage.locale.identifier))
        .accessibilityIdentifier("dictation.language")
        .help("Language")
        .popover(isPresented: Binding(
            get: { dictation.isActive && isChoosingLanguage },
            set: { isChoosingLanguage = $0 }
        )) {
            DictationLanguagePicker(route: dictation.phase == .idle || dictation.isSent ? route : dictation.route,
                                    host: host, selection: languageIdentifier) { identifier in
                isChoosingLanguage = false
                guard dictation.isActive else { return }
                languageIdentifier = identifier
                onLanguageChanged()
            }
            #if os(iOS)
            .presentationCompactAdaptation(.popover)
            #endif
        }
    }

    private var badge: String {
        _ = languageIdentifier // redraws when the choice changes
        return DictationLanguage.badge
    }

    /// Takes the last sent text back. Dimmed where the session can't honestly do it: Return was
    /// pressed after it, something else has gone to the computer since, or nothing was sent.
    private var undoButton: some View {
        let possible = dictation.isSent && undo?.method != nil
        return RoundButton(title: "Undo", symbol: "arrow.uturn.backward") { if dictation.isSent { onUndo() } }
            .disabled(!possible)
            .accessibilityHint(undoHint)
            .accessibilityIdentifier("dictation.undo")
    }

    private var undoHint: String {
        guard dictation.isSent else { return String(localized: "Takes back the last text sent, right after sending.") }
        if case .sent(pressedReturn: true) = dictation.phase { return String(localized: "Return was pressed, so it can't be taken back.") }
        if undo == nil { return String(localized: "Something else reached \(host.the) since.") }
        return String(localized: "Removes the text from \(host.the) and brings it back here.")
    }
}

/// A compact round button on the dictation card, its name for VoiceOver and the pointer. The
/// microphone's shows the voice level as a ring.
private struct RoundButton: View {
    let title: String
    let symbol: String
    var level: Float?
    var isActive = false
    var isProminent = false
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    /// The glyph's square; the glass button style adds its own padding around it, which makes
    /// the circle about 46 points on iOS.
    #if os(iOS)
    static let side: CGFloat = 30
    #else
    static let side: CGFloat = 26
    #endif

    var body: some View {
        let button = Button(action: action) {
            Image(systemName: symbol)
                .font(.body.weight(.semibold))
                .contentTransition(.symbolEffect(.replace))
                .foregroundStyle(isProminent ? Color.white : isActive ? Color.red : Color.primary)
                .opacity(isEnabled ? 1 : 0.3)
                .frame(width: Self.side, height: Self.side)
                .overlay {
                    if let level {
                        Circle()
                            .stroke(Color.red.opacity(0.35 + Double(level) * 0.5), lineWidth: 2 + CGFloat(level) * 3)
                            .padding(-CGFloat(level) * 3)
                            .animation(.easeOut(duration: 0.1), value: level)
                    }
                }
        }
        .buttonBorderShape(.circle)
        .accessibilityLabel(title)
        .help(title)
        return Group {
            if isProminent {
                button.buttonStyle(.onCardProminent)
            } else {
                button.buttonStyle(.onCard)
            }
        }
    }
}

/// A labeled Liquid Glass capsule matching `RoundButton`'s height, used for Send and Send + Return
/// where horizontal space allows (`ViewThatFits` falls back to `RoundButton` on narrow screens).
private struct PillButton<LabelContent: View>: View {
    let title: String
    var isProminent = false
    @ViewBuilder let label: () -> LabelContent
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let button = Button(action: action) {
            label()
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .fixedSize()
                .foregroundStyle(isProminent ? Color.white : Color.primary)
                .opacity(isEnabled ? 1 : 0.3)
                .padding(.horizontal, 6)
                .frame(minHeight: RoundButton.side)
        }
        .buttonBorderShape(.capsule)
        .accessibilityLabel(title)
        .help(title)
        return Group {
            if isProminent {
                button.buttonStyle(.onCardProminent)
            } else {
                button.buttonStyle(.onCard)
            }
        }
    }
}

/// The dictation language: this device's own first, then the languages the engine in use takes,
/// remembered for this device. Apple's speech model lists its own; MacWhisper and Parakeet take a
/// language code, and an engine that picks the language itself says so instead.
private struct DictationLanguagePicker: View {
    let route: DictationRoute
    let host: HostNoun
    let selection: String
    let onChosen: (String) -> Void

    @State private var choices: [String]?
    @State private var showsAll = false

    var body: some View {
        NavigationStack {
            List {
                if let unsupported {
                    Text(unsupported)
                        .foregroundStyle(.secondary)
                } else {
                    Section {
                        row(nil)
                        ForEach(suggested, id: \.self) { row($0) }
                    } footer: {
                        Text(engineNote)
                    }
                    if let all = choices, !all.isEmpty {
                        Section {
                            DisclosureGroup("All Languages", isExpanded: $showsAll) {
                                ForEach(all, id: \.self) { row($0) }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Language")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
        // As tall as its rows, so it's never mostly empty glass with the dictated words showing
        // through; All Languages opened grows it to a scrolling list.
        .frame(minWidth: 300, idealWidth: 320, minHeight: fittedHeight, idealHeight: fittedHeight)
        .animation(.snappy(duration: 0.25), value: showsAll)
        .task { choices = await Self.choices(for: route) }
    }

    @ScaledMetric(relativeTo: .body) private var rowHeight: CGFloat = 52

    private var fittedHeight: CGFloat {
        if showsAll { return 440 }
        let rows = unsupported == nil ? CGFloat(1 + suggested.count) + 1 : 1
        return min(440, 56 + rows * rowHeight + 110)
    }

    private var engineNote: String {
        switch route {
        case .iPad: String(localized: "Apple's speech recognition on \(LocalDevice.this).")
        case .onDeviceParakeet: String(localized: "Parakeet on \(LocalDevice.this).")
        case .mac(let engine): String(localized: "\(DictationRoute.label(for: engine)) on \(host.the).")
        }
    }

    /// An engine Casement can't pass a language to.
    private var unsupported: String? {
        if case .mac(let engine) = route, engine != .macWhisper, engine != .parakeet, engine != .apple {
            return String(localized: "\(host.thePossessiveCapitalized) speech engine picks the language by itself.")
        }
        return nil
    }

    /// This device's other languages that the engine takes, and the current choice.
    private var suggested: [String] {
        guard let choices else { return [] }
        let preferred = Locale.preferredLanguages.dropFirst().compactMap { wanted in
            choices.first { Self.sameLanguage($0, wanted) }
        }
        var list = preferred
        if !selection.isEmpty, let current = choices.first(where: { Self.sameLanguage($0, selection) }), !list.contains(current) {
            list.insert(current, at: 0)
        }
        return list
    }

    private func row(_ identifier: String?) -> some View {
        let isChosen = identifier.map { !selection.isEmpty && Self.sameLanguage($0, selection) } ?? selection.isEmpty
        return Button {
            onChosen(identifier ?? "")
        } label: {
            HStack {
                if let identifier {
                    Text(DictationLanguage.name(of: identifier))
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(DictationLanguage.name(of: Locale.current.identifier))
                        Text("\(LocalDevice.thisCapitalized)'s Language")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if isChosen {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }

    /// The same language, ignoring region when either side has none ("fr" and "fr-CA").
    private static func sameLanguage(_ a: String, _ b: String) -> Bool {
        let left = Locale(identifier: a), right = Locale(identifier: b)
        guard left.language.languageCode == right.language.languageCode else { return false }
        guard let leftRegion = left.region, let rightRegion = right.region else { return true }
        return leftRegion == rightRegion
    }

    /// What the engine takes, sorted by name.
    private static func choices(for route: DictationRoute) async -> [String] {
        let identifiers: [String]
        if let codes = DictationLanguage.codes(for: route) {
            identifiers = codes
        } else {
            #if canImport(Speech)
            // The same fallback `LiveTranscriber` takes where SpeechTranscriber isn't offered.
            let locales = SpeechTranscriber.isAvailable ? await SpeechTranscriber.supportedLocales : await DictationTranscriber.supportedLocales
            identifiers = locales.map(\.identifier)
            #else
            identifiers = [Locale.current.identifier]
            #endif
        }
        return identifiers.sorted { DictationLanguage.name(of: $0).localizedStandardCompare(DictationLanguage.name(of: $1)) == .orderedAscending }
    }
}

extension DictationController.Phase {
    /// The dictation moments worth feeling: the microphone opening and closing (hold to talk is
    /// done looking at the computer, not the panel), muting and unmuting, and a failure. Review and
    /// sending stay quiet, and so does cancelling, which the panel closing already shows.
    static func haptic(from old: Self, to new: Self) -> Haptic? {
        switch (old, new) {
        case (.listening, .listening), (.failed, .failed): nil
        case (.paused, .listening): .unmuted
        case (.listening, .paused): .muted
        case (_, .listening): .start
        case (.listening, .transcribing), (.listening, .review): .stop
        case (_, .failed): .error
        default: nil
        }
    }
}
