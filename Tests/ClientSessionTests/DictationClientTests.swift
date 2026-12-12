import Foundation
import Network
import Testing
import VantageCore
@testable import VantageClientLogic

private enum DictationTestFailure: Error { case unexpectedMessage, timedOut }

/// A one-connection loopback host that answers the handshake with the given capabilities.
private func dictationHost(capabilities: HostCapabilities?,
                           then body: @escaping @Sendable (MessageChannel, Hello) async throws -> Void) async throws -> (NWListener, Task<Void, any Error>) {
    let listener = try NWListener(using: VantageNetwork.tcpParameters(), on: .any)
    let channels = AsyncStream<MessageChannel> { continuation in
        listener.newConnectionHandler = { continuation.yield(MessageChannel(connection: $0)) }
    }
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        listener.stateUpdateHandler = { state in
            if case .ready = state { listener.stateUpdateHandler = nil; continuation.resume() }
            else if case .failed(let error) = state { listener.stateUpdateHandler = nil; continuation.resume(throwing: error) }
        }
        listener.start(queue: .global())
    }
    let server = Task {
        var iterator = channels.makeAsyncIterator()
        guard let channel = await iterator.next() else { throw DictationTestFailure.unexpectedMessage }
        try await channel.start()
        guard case .hello(let hello)? = try await channel.receive() else { throw DictationTestFailure.unexpectedMessage }
        try await channel.send(.challenge(MockHost.challenge(for: hello, identity: DeviceIdentity(), hostName: "Test Mac", isPaired: true).0))
        guard case .authenticate? = try await channel.receive() else { throw DictationTestFailure.unexpectedMessage }
        try await channel.send(.authResult(AuthResult(status: .ok, displays: [], capabilities: capabilities)))
        guard case .selectDisplay? = try await channel.receive() else { throw DictationTestFailure.unexpectedMessage }
        try await body(channel, hello)
        await channel.close()
    }
    return (listener, server)
}

@MainActor
private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !condition() {
        guard ContinuousClock.now < deadline else { throw DictationTestFailure.timedOut }
        try await Task.sleep(for: .milliseconds(20))
    }
}

/// Hears one word per second of audio it's given ("w0 w1 …"), each word filling the middle of
/// its second, the way Parakeet's preview pass answers with word timings.
private struct WordPerSecondEngine: OnDeviceSpeechEngine {
    func prepare() async {}
    func transcribe(samples: Data, language: String?) async throws -> String { "" }
    func preview(samples: Data, language: String?) async throws -> LiveClipPreview.Pass? {
        let seconds = samples.count / LiveClipPreview.bytesPerSecond
        let words = (0..<seconds).map { LiveClipPreview.Word(text: "w\($0)", start: Double($0) + 0.2, end: Double($0) + 0.8) }
        return LiveClipPreview.Pass(text: words.map(\.text).joined(separator: " "), words: words)
    }
}

private struct WholeClipEngine: OnDeviceSpeechEngine {
    func prepare() async {}
    func transcribe(samples: Data, language: String?) async throws -> String { "" }
}

@Suite(.timeLimit(.minutes(1)))
struct DictationClientTests {
    @Test func parakeetPreviewUpdatesAsTheClipGrowsOnePassAtATime() async throws {
        let engine = WordPerSecondEngine()
        var preview = LiveClipPreview()
        let start = ContinuousClock.now
        let second = LiveClipPreview.bytesPerSecond

        // Not enough audio yet, then a pass over all of it.
        #expect(preview.nextWindow(clipBytes: second / 2, now: start) == nil)
        let due = preview.nextWindow(clipBytes: 3 * second, now: start)
        let first = try #require(due)
        #expect(first == 0..<3 * second)
        // A pass in flight is skipped, never queued; so is one sooner than the interval.
        #expect(preview.nextWindow(clipBytes: 4 * second, now: start + .seconds(2)) == nil)
        preview.finish(try await engine.preview(samples: Data(count: first.count), language: nil), window: first)
        #expect(preview.text == "w0 w1 w2")
        #expect(preview.nextWindow(clipBytes: 4 * second, now: start + .milliseconds(500)) == nil)

        // A long clip settles its early words, so each pass re-reads only the recent audio.
        var clock = start
        var clip = 3 * second
        var longest = 0
        for _ in 0..<40 {
            clock += .seconds(1)
            clip += second
            guard let window = preview.nextWindow(clipBytes: clip, now: clock) else { continue }
            longest = max(longest, window.count)
            preview.finish(try await engine.preview(samples: Data(count: window.count), language: nil), window: window)
        }
        #expect(clip == 43 * second)
        #expect(Double(longest) / Double(second) <= LiveClipPreview.windowLimit + 1)
        #expect(preview.windowStart > 0)
        #expect(!preview.settled.isEmpty)
        // Every second of the clip heard exactly once across settled and latest text: nothing
        // dropped or repeated where a window was cut.
        #expect(preview.text.split(separator: " ").count == 43)

        // An engine that only transcribes whole clips gives no preview.
        #expect(try await WholeClipEngine().preview(samples: Data(count: second), language: nil) == nil)
    }

    @Test func routeUsesTheMacOnlyWhenMacWhisperIsAdvertised() {
        #expect(DictationRoute.resolve(preference: .mac, hostEngines: [.macWhisper, .apple]) == .mac(.macWhisper))
        #expect(DictationRoute.resolve(preference: .mac, hostEngines: nil) == .iPad)      // older host
        #expect(DictationRoute.resolve(preference: .mac, hostEngines: []) == .iPad)
        #expect(DictationRoute.resolve(preference: .mac, hostEngines: [.apple]) == .iPad)
        #expect(DictationRoute.resolve(preference: .iPad, hostEngines: [.macWhisper]) == .iPad)
    }

    @Test func theMacsFirstEngineIsTheOneUsed() {
        // The host lists the engine chosen in its Settings first.
        #expect(DictationRoute.resolve(preference: .mac, hostEngines: [.parakeet, .macWhisper, .apple]) == .mac(.parakeet))
        #expect(DictationRoute.resolve(preference: .mac, hostEngines: [.apple, .macWhisper]) == .mac(.apple))
        #expect(DictationRoute.resolve(preference: .mac, hostEngines: [.parakeet, .apple]) == .mac(.parakeet))
        #expect(DictationRoute.resolve(preference: .iPad, hostEngines: [.parakeet]) == .iPad)
        // A saved choice from before the Mac picked the engine reads as "On the Mac".
        #expect(DictationEnginePreference(rawValue: "parakeet") == nil)

        #expect(DictationRoute.mac(.parakeet).label == "Parakeet")
        #expect(DictationRoute.label(for: .apple) == "Apple on Mac")
        #expect(DictationRoute.label(for: DictationEngineID(rawValue: "future")) == "On Mac")
    }

    @Test func transcriptKeepsFinalTextAndReplacesVolatileGuesses() {
        var transcript = DictationTranscript(prefix: "Hello there. ")
        transcript.apply("please move", isFinal: false)
        #expect(transcript.display == "Hello there. please move")
        transcript.apply("Please move the meeting", isFinal: false)
        transcript.apply("Please move the meeting to Thursday.", isFinal: true)
        transcript.apply(" And send", isFinal: false)
        #expect(transcript.committed == "Hello there. Please move the meeting to Thursday.")
        #expect(transcript.display == "Hello there. Please move the meeting to Thursday. And send")
        transcript.apply(" And send the update.", isFinal: true)
        #expect(transcript.volatile.isEmpty)
        #expect(transcript.committed.hasSuffix("Thursday. And send the update."))
        #expect(DictationTranscript().display.isEmpty)
    }

    @Test func packetizerEmits20msPacketsInSequence() {
        var packetizer = MicPacketizer(dictationID: UUID())
        #expect(packetizer.push(Data(count: 500)).isEmpty)
        let packets = packetizer.push(Data(count: 1_000)) // 1 500 bytes pending → 2 packets + 220
        #expect(packets.map(\.sequence) == [0, 1])
        #expect(packets.allSatisfy { $0.samples.count == 640 && $0.format == .pcm16LE16k })
        let tail = packetizer.flush()
        #expect(tail?.samples.count == 220)
        #expect(tail?.sequence == 2)
        #expect(packetizer.flush() == nil)
    }

    @Test func languageCodeIsTheBareISOCode() {
        #expect(DictationLanguage.code(for: Locale(identifier: "en_US")) == "en")
        #expect(DictationLanguage.code(for: Locale(identifier: "de-CH")) == "de")
    }

    @Test @MainActor func longDictationKeepsEverySampleAndOrdersLateTranscripts() throws {
        var received = Data()
        var commits = [UUID]()
        var clipSizes = [Int]()
        var size = 0
        let recording = DictationRecording(.mac(.macWhisper)) { message in
            switch message {
            case .micAudio(let packet):
                received.append(packet.samples)
                size += packet.samples.count
            case .dictationControl(let control) where control.action == .commit:
                commits.append(control.id)
                clipSizes.append(size)
                size = 0
            default: break
            }
        }
        // Past both former cutoffs, in buffers that straddle clip and packet boundaries.
        var samples = Data()
        for second in 0..<(11 * 60) { samples.append(Data(repeating: UInt8(second % 200 + 3), count: 32_000)) }
        samples.append(Data(repeating: 251, count: 42))
        for offset in stride(from: 0, to: samples.count, by: 4094) {
            recording.append(samples[offset..<min(samples.count, offset + 4094)])
        }
        let first = try #require(commits.first)
        recording.receive(DictationResult(id: first, text: "First"))
        var answer: String?
        recording.finish { answer = $0.text }
        #expect(received == samples)
        #expect(clipSizes.allSatisfy { $0 > 0 && $0 < 5 * 60 * 32_000 })
        try #require(commits.count == 3)
        recording.receive(DictationResult(id: commits[2], text: "last."))
        recording.receive(DictationResult(id: first, text: "duplicate"))
        #expect(answer == nil)
        recording.receive(DictationResult(id: commits[1], text: "middle"))
        #expect(answer == "First middle last.")
    }

    @Test @MainActor func dictationRoundTripsThroughTheSession() async throws {
        let id = UUID()
        let capabilities = HostCapabilities(codecs: [.hevc], canManageVirtualDisplay: false, clipboard: true, maxFPS: 60,
                                            dictationEngines: [.macWhisper, .apple])
        let (listener, server) = try await dictationHost(capabilities: capabilities) { channel, hello in
            #expect(hello.features?.dictation == true)
            guard case .dictationControl(let begin)? = try await channel.receive() else { throw DictationTestFailure.unexpectedMessage }
            #expect(begin.action == .begin && begin.id == id && begin.engine == .macWhisper && begin.language == "en")
            var bytes = 0
            while case .micAudio(let audio)? = try await channel.receive() {
                #expect(audio.dictationID == id)
                bytes += audio.samples.count
                if bytes >= 1_300 { break }
            }
            guard case .dictationControl(let commit)? = try await channel.receive() else { throw DictationTestFailure.unexpectedMessage }
            #expect(commit.action == .commit && commit.id == id)
            try await channel.send(.dictationResult(DictationResult(id: id, text: "Open the pull request.", engine: .macWhisper)))
            let next = try await channel.receive()
            #expect(next == nil)
        }
        defer { listener.cancel() }

        let session = ClientSession(identity: DeviceIdentity())
        defer { session.disconnect() }
        var received: DictationResult?
        session.onDictationResult = { received = $0 }
        session.connect(to: SavedDevice(name: "Test Mac", host: "127.0.0.1", port: listener.port!.rawValue),
                        viewport: Viewport(widthPoints: 800, heightPoints: 600, scale: 2))
        try await waitUntil { session.state == .connected }
        #expect(DictationRoute.resolve(preference: .mac, hostEngines: session.dictationEngines) == .mac(.macWhisper))

        session.send(.dictationControl(DictationControl(action: .begin, id: id, engine: .macWhisper, language: "en", format: .pcm16LE16k)))
        var packetizer = MicPacketizer(dictationID: id)
        for packet in packetizer.push(Data(count: 1_000)) { session.send(.micAudio(packet)) }
        if let tail = packetizer.flush() { session.send(.micAudio(tail)) }
        session.send(.micAudio(MicAudio(dictationID: id, sequence: 99, samples: Data(count: 300))))
        session.send(.dictationControl(DictationControl(action: .commit, id: id)))
        try await waitUntil { received != nil }
        #expect(received == DictationResult(id: id, text: "Open the pull request.", engine: .macWhisper))
        session.disconnect()
        try await server.value
    }

    @Test @MainActor func olderHostWithoutEnginesKeepsDictationOnTheIPad() async throws {
        let old = HostCapabilities(codecs: [.hevc], canManageVirtualDisplay: false, clipboard: true, maxFPS: 60)
        let (listener, server) = try await dictationHost(capabilities: old) { channel, _ in
            // The client must not send anything the older host can't decode.
            let next = try await channel.receive()
            #expect(next == nil)
        }
        defer { listener.cancel() }
        let session = ClientSession(identity: DeviceIdentity())
        session.connect(to: SavedDevice(name: "Old Mac", host: "127.0.0.1", port: listener.port!.rawValue),
                        viewport: Viewport(widthPoints: 800, heightPoints: 600, scale: 2))
        try await waitUntil { session.state == .connected }
        #expect(session.dictationEngines == nil)
        #expect(DictationRoute.resolve(preference: .mac, hostEngines: session.dictationEngines) == .iPad)
        session.disconnect()
        try await server.value
    }
}
