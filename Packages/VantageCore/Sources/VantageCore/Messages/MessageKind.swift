/// Identifies the payload type of a frame. Values below 100 are JSON-encoded control
/// messages; values from 100 up are hand-packed binary hot-path messages.
public enum MessageKind: UInt8, Sendable, CaseIterable {
    // MARK: Handshake & authentication (JSON)
    case hello = 1
    case challenge = 2
    case authenticate = 3
    case authResult = 4

    // MARK: Session control (JSON)
    case displayList = 10
    case selectDisplay = 11
    case streamConfig = 12
    case viewportChanged = 13
    case qualityFeedback = 20
    case requestKeyframe = 21
    case streamStats = 22
    case clipboard = 30
    case hostCommand = 40
    case ping = 50
    case pong = 51
    case disconnect = 52
    case protocolError = 53
    case attachMedia = 60
    case textInput = 61
    case modifierState = 62
    /// Capability-gated: only sent to hosts whose capabilities say `audio`.
    case audioRequest = 63
    /// Capability-gated: only sent to hosts that list dictation engines.
    case dictationControl = 64
    /// Capability-gated: only sent to hosts whose capabilities say `curtain`.
    case curtainRequest = 65
    /// Capability-gated: only sent to hosts whose capabilities say `streamPause`.
    case streamPause = 66
    /// Capability-gated: only sent to hosts whose capabilities say `apps`.
    case appCommand = 67
    /// Capability-gated: only sent to hosts whose capabilities say `windowFill` or `textFocus`.
    case windowOptions = 68
    /// Capability-gated: only sent to hosts whose capabilities say `agents`.
    case agentControl = 69
    case cursorShape = 70
    case videoConfig = 71
    case hostStatus = 72
    /// Capability-gated: only sent to clients that asked for audio (`Hello.features.macAudio`).
    case audioConfig = 73
    /// Capability-gated: only sent to clients whose `Hello.features` includes dictation.
    case dictationResult = 74
    /// Only sent to clients that sent `curtainRequest`.
    case curtainStatus = 75
    /// Only sent to a client that subscribed with `appCommand`.
    case appList = 76
    /// Only sent for icons a client asked for with `appCommand`.
    case appIcon = 77
    /// Only sent to a client that asked for it in `windowOptions`.
    case textFocus = 78
    /// Only sent to a client whose `Hello.features` says `agents`.
    case agentState = 79
    /// File transfer (§C.3). Only on the file channel, which only a client that said
    /// `Hello.features.fileTransfer` opens to a host that advertised `HostCapabilities.fileTransfer`.
    case fileOffer = 80
    case fileAccept = 81
    case fileComplete = 82
    case fileResult = 83
    case fileCancel = 84
    /// Only in an authenticated window session, after the host advertised window sharing.
    case windowRequest = 85
    case windowList = 86
    /// Only sent to a client that asked for it in `windowOptions.reportWindowButtons`.
    case windowButtons = 87
    /// Capability-gated: only sent to hosts whose capabilities say `windowButtons`.
    case windowButtonAction = 88
    /// Capability-gated: only sent to desktop hosts whose capabilities say `liveMic`.
    case liveMicControl = 89
    /// Only sent to desktop clients whose `ClientFeatures.liveMic` is true.
    case liveMicStatus = 90
    case promptFocus = 91
    case appFocus = 92

    // MARK: Hot path (binary)
    case videoFrame = 100
    case cursorPosition = 101
    /// Capability-gated like `audioConfig`.
    case audioPacket = 102
    /// A file chunk from the host (file channel only).
    case fileChunkToClient = 103
    /// Only sent to a client whose `Hello.features` says `stillFrame`.
    case stillFrame = 104
    case pointerEvent = 120
    case scrollEvent = 121
    case keyEvent = 122
    /// Capability-gated like `dictationControl`.
    case micAudio = 123
    /// A file chunk from the client (file channel only).
    case fileChunkToHost = 124
    /// Capability-gated: only sent to hosts whose capabilities say `stylus`.
    case stylusEvent = 125
    /// Capability-gated: only sent to hosts whose capabilities say `touch`.
    case touchEvent = 126
    /// Capability-gated: only sent to desktop hosts whose capabilities say `liveMic`.
    case liveMicAudio = 127

    public var isBinary: Bool { rawValue >= 100 }
}
