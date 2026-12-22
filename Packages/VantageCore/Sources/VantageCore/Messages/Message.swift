import Foundation

/// A fully decoded protocol message.
public enum Message: Sendable {
    case hello(Hello)
    case challenge(Challenge)
    case authenticate(Authenticate)
    case authResult(AuthResult)
    case displayList(DisplayList)
    case selectDisplay(SelectDisplay)
    case streamConfig(StreamConfig)
    case viewportChanged(ViewportChanged)
    case qualityFeedback(QualityFeedback)
    case requestKeyframe
    case streamStats(StreamStats)
    case clipboard(ClipboardPayload)
    case hostCommand(HostCommandMessage)
    case ping(Ping)
    case pong(Pong)
    case disconnect(DisconnectMessage)
    case protocolError(ProtocolErrorMessage)
    case attachMedia(AttachMedia)
    case textInput(TextInput)
    case modifierState(ModifierState)
    case cursorShape(CursorShape)
    case videoConfig(VideoConfig)
    case hostStatus(HostStatus)
    case videoFrame(VideoFrame)
    /// Only sent to clients that said `ClientFeatures.stillFrame`.
    case stillFrame(StillFrame)
    case cursorPosition(CursorPosition)
    case pointerEvent(PointerEvent)
    case scrollEvent(ScrollEvent)
    case keyEvent(KeyEvent)
    /// Capability-gated: only sent to hosts whose capabilities say `stylus`.
    case stylusEvent(StylusEvent)
    /// Capability-gated: only sent to hosts whose capabilities say `touch`.
    case touchEvent(TouchEvent)
    case dictationControl(DictationControl)
    case dictationResult(DictationResult)
    case micAudio(MicAudio)
    /// Capability-gated: only sent to desktop hosts whose capabilities say `liveMic`.
    case liveMicControl(LiveMicControl)
    /// Only sent to desktop clients whose `ClientFeatures.liveMic` is true.
    case liveMicStatus(LiveMicStatus)
    /// Capability-gated: only sent to desktop hosts whose capabilities say `liveMic`.
    case liveMicAudio(LiveMicAudio)
    case audioRequest(AudioRequest)
    case curtainRequest(CurtainRequest)
    case curtainStatus(CurtainStatus)
    /// Capability-gated: only sent to hosts whose capabilities say `streamPause`.
    case streamPause(StreamPause)
    case appCommand(AppCommand)
    case windowOptions(WindowOptions)
    case windowRequest(WindowRequest)
    case windowList(WindowList)
    case appList(AppList)
    case appIcon(AppIcon)
    case textFocus(TextFocus)
    /// Only sent to a client that asked for it in `windowOptions.reportWindowButtons`.
    case windowButtons(WindowButtonsSnapshot)
    case promptFocus(PromptFocusSnapshot)
    case appFocus(AppFocusSnapshot)
    /// Capability-gated: only sent to hosts whose capabilities say `windowButtons`.
    case windowButtonAction(WindowButtonAction)
    /// Capability-gated: only sent to hosts whose capabilities say `agents`.
    case agentControl(AgentControl)
    /// Only sent to clients that said `ClientFeatures.agents`.
    case agentState(AgentState)
    case audioConfig(AudioConfig)
    case audioPacket(AudioPacket)
    case fileOffer(FileOffer)
    case fileAccept(FileAccept)
    case fileComplete(FileComplete)
    case fileResult(FileResult)
    case fileCancel(FileCancel)
    case fileChunkToClient(FileChunk)
    case fileChunkToHost(FileChunk)

    public var kind: MessageKind {
        switch self {
        case .hello: .hello
        case .challenge: .challenge
        case .authenticate: .authenticate
        case .authResult: .authResult
        case .displayList: .displayList
        case .selectDisplay: .selectDisplay
        case .streamConfig: .streamConfig
        case .viewportChanged: .viewportChanged
        case .qualityFeedback: .qualityFeedback
        case .requestKeyframe: .requestKeyframe
        case .streamStats: .streamStats
        case .clipboard: .clipboard
        case .hostCommand: .hostCommand
        case .ping: .ping
        case .pong: .pong
        case .disconnect: .disconnect
        case .protocolError: .protocolError
        case .attachMedia: .attachMedia
        case .textInput: .textInput
        case .modifierState: .modifierState
        case .cursorShape: .cursorShape
        case .videoConfig: .videoConfig
        case .hostStatus: .hostStatus
        case .videoFrame: .videoFrame
        case .stillFrame: .stillFrame
        case .cursorPosition: .cursorPosition
        case .pointerEvent: .pointerEvent
        case .scrollEvent: .scrollEvent
        case .keyEvent: .keyEvent
        case .stylusEvent: .stylusEvent
        case .touchEvent: .touchEvent
        case .dictationControl: .dictationControl
        case .dictationResult: .dictationResult
        case .micAudio: .micAudio
        case .liveMicControl: .liveMicControl
        case .liveMicStatus: .liveMicStatus
        case .liveMicAudio: .liveMicAudio
        case .audioRequest: .audioRequest
        case .curtainRequest: .curtainRequest
        case .curtainStatus: .curtainStatus
        case .streamPause: .streamPause
        case .appCommand: .appCommand
        case .windowOptions: .windowOptions
        case .windowRequest: .windowRequest
        case .windowList: .windowList
        case .appList: .appList
        case .appIcon: .appIcon
        case .textFocus: .textFocus
        case .windowButtons: .windowButtons
        case .promptFocus: .promptFocus
        case .appFocus: .appFocus
        case .windowButtonAction: .windowButtonAction
        case .agentControl: .agentControl
        case .agentState: .agentState
        case .audioConfig: .audioConfig
        case .audioPacket: .audioPacket
        case .fileOffer: .fileOffer
        case .fileAccept: .fileAccept
        case .fileComplete: .fileComplete
        case .fileResult: .fileResult
        case .fileCancel: .fileCancel
        case .fileChunkToClient: .fileChunkToClient
        case .fileChunkToHost: .fileChunkToHost
        }
    }
}

public enum MessageCodingError: Error, Sendable {
    case emptyPayloadExpected(MessageKind)
}

extension Message {
    private static let jsonEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dataEncodingStrategy = .base64
        // The same message always encodes to the same bytes (the golden vectors stay put).
        encoder.outputFormatting = .sortedKeys
        return encoder
    }()

    private static let jsonDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dataDecodingStrategy = .base64
        return decoder
    }()

    private static func json<T: Encodable>(_ value: T) throws -> Data {
        try jsonEncoder.encode(value)
    }

    private static func decodeJSON<T: Decodable>(_ type: T.Type, _ payload: Data) throws -> T {
        try jsonDecoder.decode(type, from: payload)
    }

    /// Encodes the payload only (no frame header).
    public func encodedPayload() throws -> Data {
        switch self {
        case .hello(let value): try Self.json(value)
        case .challenge(let value): try Self.json(value)
        case .authenticate(let value): try Self.json(value)
        case .authResult(let value): try Self.json(value)
        case .displayList(let value): try Self.json(value)
        case .selectDisplay(let value): try Self.json(value)
        case .streamConfig(let value): try Self.json(value)
        case .viewportChanged(let value): try Self.json(value)
        case .qualityFeedback(let value): try Self.json(value)
        case .requestKeyframe: Data()
        case .streamStats(let value): try Self.json(value)
        case .clipboard(let value): try Self.json(value)
        case .hostCommand(let value): try Self.json(value)
        case .ping(let value): try Self.json(value)
        case .pong(let value): try Self.json(value)
        case .disconnect(let value): try Self.json(value)
        case .protocolError(let value): try Self.json(value)
        case .attachMedia(let value): try Self.json(value)
        case .textInput(let value): try Self.json(value)
        case .modifierState(let value): try Self.json(value)
        case .cursorShape(let value): try Self.json(value)
        case .videoConfig(let value): try Self.json(value)
        case .hostStatus(let value): try Self.json(value)
        case .videoFrame(let value): value.encode()
        case .stillFrame(let value): value.encode()
        case .cursorPosition(let value): value.encode()
        case .pointerEvent(let value): value.encode()
        case .scrollEvent(let value): value.encode()
        case .keyEvent(let value): value.encode()
        case .stylusEvent(let value): value.encode()
        case .touchEvent(let value): value.encode()
        case .dictationControl(let value): try Self.json(value)
        case .dictationResult(let value): try Self.json(value)
        case .micAudio(let value): value.encode()
        case .liveMicControl(let value): try Self.json(value)
        case .liveMicStatus(let value): try Self.json(value)
        case .liveMicAudio(let value): value.encode()
        case .audioRequest(let value): try Self.json(value)
        case .curtainRequest(let value): try Self.json(value)
        case .curtainStatus(let value): try Self.json(value)
        case .streamPause(let value): try Self.json(value)
        case .appCommand(let value): try Self.json(value)
        case .windowOptions(let value): try Self.json(value)
        case .windowRequest(let value): try Self.json(value)
        case .windowList(let value): try Self.json(value)
        case .appList(let value): try Self.json(value)
        case .appIcon(let value): try Self.json(value)
        case .textFocus(let value): try Self.json(value)
        case .windowButtons(let value): try Self.json(value)
        case .promptFocus(let value): try Self.json(value)
        case .appFocus(let value): try Self.json(value)
        case .windowButtonAction(let value): try Self.json(value)
        case .agentControl(let value): try Self.json(value)
        case .agentState(let value): try Self.json(value)
        case .audioConfig(let value): try Self.json(value)
        case .audioPacket(let value): value.encode()
        case .fileOffer(let value): try Self.json(value)
        case .fileAccept(let value): try Self.json(value)
        case .fileComplete(let value): try Self.json(value)
        case .fileResult(let value): try Self.json(value)
        case .fileCancel(let value): try Self.json(value)
        case .fileChunkToClient(let value), .fileChunkToHost(let value): value.encode()
        }
    }

    private static func encodeBinaryFrame(kind: MessageKind, payloadLength: Int, _ body: (inout BinaryWriter) -> Void) -> Data {
        var writer = BinaryWriter(capacity: Frame.headerLength + payloadLength)
        Frame.writeHeader(kind: kind, length: UInt32(payloadLength), into: &writer)
        body(&writer)
        assert(writer.data.count == Frame.headerLength + payloadLength)
        return writer.data
    }

    /// Encodes a complete frame (header + payload). Binary messages write directly into a single
    /// pre-sized buffer so large payloads (video frames, stills, audio, file chunks) are copied once.
    public func encodedFrame() throws -> Data {
        switch self {
        case .requestKeyframe:
            Self.encodeBinaryFrame(kind: .requestKeyframe, payloadLength: 0) { _ in }
        case .videoFrame(let value):
            Self.encodeBinaryFrame(kind: .videoFrame, payloadLength: value.encodedLength) { value.encode(into: &$0) }
        case .stillFrame(let value):
            Self.encodeBinaryFrame(kind: .stillFrame, payloadLength: value.encodedLength) { value.encode(into: &$0) }
        case .cursorPosition(let value):
            Self.encodeBinaryFrame(kind: .cursorPosition, payloadLength: value.encodedLength) { value.encode(into: &$0) }
        case .pointerEvent(let value):
            Self.encodeBinaryFrame(kind: .pointerEvent, payloadLength: value.encodedLength) { value.encode(into: &$0) }
        case .scrollEvent(let value):
            Self.encodeBinaryFrame(kind: .scrollEvent, payloadLength: value.encodedLength) { value.encode(into: &$0) }
        case .keyEvent(let value):
            Self.encodeBinaryFrame(kind: .keyEvent, payloadLength: value.encodedLength) { value.encode(into: &$0) }
        case .stylusEvent(let value):
            Self.encodeBinaryFrame(kind: .stylusEvent, payloadLength: value.encodedLength) { value.encode(into: &$0) }
        case .touchEvent(let value):
            Self.encodeBinaryFrame(kind: .touchEvent, payloadLength: value.encodedLength) { value.encode(into: &$0) }
        case .micAudio(let value):
            Self.encodeBinaryFrame(kind: .micAudio, payloadLength: value.encodedLength) { value.encode(into: &$0) }
        case .liveMicAudio(let value):
            Self.encodeBinaryFrame(kind: .liveMicAudio, payloadLength: value.encodedLength) { value.encode(into: &$0) }
        case .audioPacket(let value):
            Self.encodeBinaryFrame(kind: .audioPacket, payloadLength: value.encodedLength) { value.encode(into: &$0) }
        case .fileChunkToClient(let value):
            Self.encodeBinaryFrame(kind: .fileChunkToClient, payloadLength: value.encodedLength) { value.encode(into: &$0) }
        case .fileChunkToHost(let value):
            Self.encodeBinaryFrame(kind: .fileChunkToHost, payloadLength: value.encodedLength) { value.encode(into: &$0) }
        default:
            Frame.encode(kind: kind, payload: try encodedPayload())
        }
    }

    public static func decode(kind: MessageKind, payload: Data) throws -> Message {
        switch kind {
        case .hello: .hello(try decodeJSON(Hello.self, payload))
        case .challenge: .challenge(try decodeJSON(Challenge.self, payload))
        case .authenticate: .authenticate(try decodeJSON(Authenticate.self, payload))
        case .authResult: .authResult(try decodeJSON(AuthResult.self, payload))
        case .displayList: .displayList(try decodeJSON(DisplayList.self, payload))
        case .selectDisplay: .selectDisplay(try decodeJSON(SelectDisplay.self, payload))
        case .streamConfig: .streamConfig(try decodeJSON(StreamConfig.self, payload))
        case .viewportChanged: .viewportChanged(try decodeJSON(ViewportChanged.self, payload))
        case .qualityFeedback: .qualityFeedback(try decodeJSON(QualityFeedback.self, payload))
        case .requestKeyframe: .requestKeyframe
        case .streamStats: .streamStats(try decodeJSON(StreamStats.self, payload))
        case .clipboard: .clipboard(try decodeJSON(ClipboardPayload.self, payload))
        case .hostCommand: .hostCommand(try decodeJSON(HostCommandMessage.self, payload))
        case .ping: .ping(try decodeJSON(Ping.self, payload))
        case .pong: .pong(try decodeJSON(Pong.self, payload))
        case .disconnect: .disconnect(try decodeJSON(DisconnectMessage.self, payload))
        case .protocolError: .protocolError(try decodeJSON(ProtocolErrorMessage.self, payload))
        case .attachMedia: .attachMedia(try decodeJSON(AttachMedia.self, payload))
        case .textInput: .textInput(try decodeJSON(TextInput.self, payload))
        case .modifierState: .modifierState(try decodeJSON(ModifierState.self, payload))
        case .cursorShape: .cursorShape(try decodeJSON(CursorShape.self, payload))
        case .videoConfig: .videoConfig(try decodeJSON(VideoConfig.self, payload))
        case .hostStatus: .hostStatus(try decodeJSON(HostStatus.self, payload))
        case .videoFrame: .videoFrame(try VideoFrame.decode(payload))
        case .stillFrame: .stillFrame(try StillFrame.decode(payload))
        case .cursorPosition: .cursorPosition(try CursorPosition.decode(payload))
        case .pointerEvent: .pointerEvent(try PointerEvent.decode(payload))
        case .scrollEvent: .scrollEvent(try ScrollEvent.decode(payload))
        case .keyEvent: .keyEvent(try KeyEvent.decode(payload))
        case .stylusEvent: .stylusEvent(try StylusEvent.decode(payload))
        case .touchEvent: .touchEvent(try TouchEvent.decode(payload))
        case .dictationControl: .dictationControl(try decodeJSON(DictationControl.self, payload))
        case .dictationResult: .dictationResult(try decodeJSON(DictationResult.self, payload))
        case .micAudio: .micAudio(try MicAudio.decode(payload))
        case .liveMicControl: .liveMicControl(try decodeJSON(LiveMicControl.self, payload))
        case .liveMicStatus: .liveMicStatus(try decodeJSON(LiveMicStatus.self, payload))
        case .liveMicAudio: .liveMicAudio(try LiveMicAudio.decode(payload))
        case .audioRequest: .audioRequest(try decodeJSON(AudioRequest.self, payload))
        case .curtainRequest: .curtainRequest(try decodeJSON(CurtainRequest.self, payload))
        case .curtainStatus: .curtainStatus(try decodeJSON(CurtainStatus.self, payload))
        case .streamPause: .streamPause(try decodeJSON(StreamPause.self, payload))
        case .appCommand: .appCommand(try decodeJSON(AppCommand.self, payload))
        case .windowOptions: .windowOptions(try decodeJSON(WindowOptions.self, payload))
        case .windowRequest: .windowRequest(try decodeJSON(WindowRequest.self, payload))
        case .windowList: .windowList(try decodeJSON(WindowList.self, payload))
        case .appList: .appList(try decodeJSON(AppList.self, payload))
        case .appIcon: .appIcon(try decodeJSON(AppIcon.self, payload))
        case .textFocus: .textFocus(try decodeJSON(TextFocus.self, payload))
        case .windowButtons: .windowButtons(try decodeJSON(WindowButtonsSnapshot.self, payload))
        case .promptFocus: .promptFocus(try decodeJSON(PromptFocusSnapshot.self, payload))
        case .appFocus: .appFocus(try decodeJSON(AppFocusSnapshot.self, payload))
        case .windowButtonAction: .windowButtonAction(try decodeJSON(WindowButtonAction.self, payload))
        case .agentControl: .agentControl(try decodeJSON(AgentControl.self, payload))
        case .agentState: .agentState(try decodeJSON(AgentState.self, payload))
        case .audioConfig: .audioConfig(try decodeJSON(AudioConfig.self, payload))
        case .audioPacket: .audioPacket(try AudioPacket.decode(payload))
        case .fileOffer: .fileOffer(try decodeJSON(FileOffer.self, payload))
        case .fileAccept: .fileAccept(try decodeJSON(FileAccept.self, payload))
        case .fileComplete: .fileComplete(try decodeJSON(FileComplete.self, payload))
        case .fileResult: .fileResult(try decodeJSON(FileResult.self, payload))
        case .fileCancel: .fileCancel(try decodeJSON(FileCancel.self, payload))
        case .fileChunkToClient: .fileChunkToClient(try FileChunk.decode(payload))
        case .fileChunkToHost: .fileChunkToHost(try FileChunk.decode(payload))
        }
    }
}
