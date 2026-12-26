import Foundation

public enum VideoCodec: String, Codable, Sendable, CaseIterable {
    case h264
    case hevc
}

public enum QualityPreset: String, Codable, Sendable, CaseIterable {
    /// Balance sharpness and motion automatically from client feedback.
    case auto
    /// Favor crisp text; fewer frames per second under pressure.
    case text
    /// Favor frame delivery; accept softer detail.
    case motion
    /// Maximum bitrate the link will carry.
    case maximum
}

/// A viewport the client can show, in points plus backing scale.
public struct Viewport: Codable, Sendable, Equatable {
    public var widthPoints: Double
    public var heightPoints: Double
    public var scale: Double

    public init(widthPoints: Double, heightPoints: Double, scale: Double) {
        self.widthPoints = widthPoints
        self.heightPoints = heightPoints
        self.scale = scale
    }

    public var pixelWidth: Int { Int((widthPoints * scale).rounded()) }
    public var pixelHeight: Int { Int((heightPoints * scale).rounded()) }
}

public struct DisplayInfo: Codable, Sendable, Identifiable, Equatable, Hashable {
    /// CGDirectDisplayID on the host.
    public var id: UInt32
    public var name: String
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var pointWidth: Int
    public var pointHeight: Int
    public var scale: Double
    public var originX: Double
    public var originY: Double
    public var isMain: Bool
    public var isBuiltIn: Bool
    public var isVirtual: Bool
    public var refreshRate: Double

    public init(id: UInt32, name: String, pixelWidth: Int, pixelHeight: Int, pointWidth: Int, pointHeight: Int, scale: Double, originX: Double, originY: Double, isMain: Bool, isBuiltIn: Bool, isVirtual: Bool, refreshRate: Double) {
        self.id = id
        self.name = name
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.pointWidth = pointWidth
        self.pointHeight = pointHeight
        self.scale = scale
        self.originX = originX
        self.originY = originY
        self.isMain = isMain
        self.isBuiltIn = isBuiltIn
        self.isVirtual = isVirtual
        self.refreshRate = refreshRate
    }
}

// MARK: - Handshake

public struct Hello: Codable, Sendable {
    public var protocolVersion: UInt16
    public var clientName: String
    public var deviceModel: String
    public var appVersion: String
    /// Raw 32-byte Ed25519 public key identifying this client device.
    public var clientPublicKey: Data
    public var supportedCodecs: [VideoCodec]
    public var maxDecodeWidth: Int
    public var maxDecodeHeight: Int
    public var viewport: Viewport?
    /// Optional for compatibility with hosts/clients predating readiness checks.
    public var isReadinessProbe: Bool?
    /// Optional client abilities (dictation results, …). Absent from older clients.
    public var features: ClientFeatures?
    /// 32 random bytes the host signs back in `Challenge.hostSignature`, so the client knows the
    /// challenge was made for this connection by the holder of `hostPublicKey`. Also bound into
    /// the client's own signature (`AuthTranscript.clientBytes`). Absent from clients that predate
    /// host authentication, which sign the older transcript.
    public var clientNonce: Data?
    /// The device's X25519 share for this connection (`SessionCrypto`), sent when the connection
    /// isn't inside Tailscale. A host that answers it (`Challenge.hostKeyShare`) seals everything
    /// after its challenge; one that predates local connections ignores it.
    public var clientKeyShare: Data?
    /// The id of the pairing link this device scanned or pasted (`PairingLink.id`, 8 bytes), sent
    /// while it pairs that way, so a host can let an unpaired device off Tailscale get as far as a
    /// challenge. Off Tailscale it may instead name the Apple Account pairing secret the device
    /// holds for the key on record (`AccountPairingSecret.id`, same size). Absent from older
    /// clients; ignored by older hosts.
    public var pairingLink: Data?

    public init(protocolVersion: UInt16 = VantageProtocol.version, clientName: String, deviceModel: String, appVersion: String, clientPublicKey: Data, supportedCodecs: [VideoCodec], maxDecodeWidth: Int, maxDecodeHeight: Int, viewport: Viewport?, isReadinessProbe: Bool? = nil, features: ClientFeatures? = nil, clientNonce: Data? = nil, clientKeyShare: Data? = nil, pairingLink: Data? = nil) {
        self.protocolVersion = protocolVersion
        self.clientName = clientName
        self.deviceModel = deviceModel
        self.appVersion = appVersion
        self.clientPublicKey = clientPublicKey
        self.supportedCodecs = supportedCodecs
        self.maxDecodeWidth = maxDecodeWidth
        self.maxDecodeHeight = maxDecodeHeight
        self.viewport = viewport
        self.isReadinessProbe = isReadinessProbe
        self.features = features
        self.clientNonce = clientNonce
        self.clientKeyShare = clientKeyShare
        self.pairingLink = pairingLink
    }
}

/// The operating system a host runs. A string wrapper rather than an enum so a host on a platform
/// this build doesn't know still decodes. Hosts before this field send nothing, which means macOS:
/// read `hostPlatform ?? .macOS`.
public struct HostPlatform: RawRepresentable, Codable, Sendable, Hashable, CustomStringConvertible {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    /// Vantage Host on a Mac.
    public static let macOS = HostPlatform(rawValue: "macos")
    /// A Windows PC running a Vantage-compatible host.
    public static let windows = HostPlatform(rawValue: "windows")

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }
}

public struct Challenge: Codable, Sendable {
    public var hostName: String
    public var hostVersion: String
    public var hostPublicKey: Data
    /// 32 random bytes the client must sign.
    public var nonce: Data
    /// True when the host already trusts the client's public key.
    public var isPaired: Bool
    /// Tailnet identity of the connecting peer, if the host could resolve it.
    public var peerTailnetName: String?
    /// What the host runs, known before authenticating (so a probe or the pairing prompt can
    /// tell a Mac from a PC). Nil from older hosts, which are all Macs.
    public var hostPlatform: HostPlatform?
    /// Ed25519 signature by `hostPublicKey` over `AuthTranscript.hostBytes(...)`, which includes
    /// the client's `Hello.clientNonce`: the host's proof that it holds the key it names. Sent
    /// whenever the hello carried a nonce; the client refuses a host without it.
    public var hostSignature: Data?
    /// The host's X25519 share, answering `Hello.clientKeyShare` on a connection outside Tailscale.
    /// When present, `hostSignature` covers both shares (`AuthTranscript.encryptedHostDomain`) and
    /// every frame after this one is a sealed record.
    public var hostKeyShare: Data?
    /// Echoed for a window handshake so an older host gets no pairing proof or signature.
    public var windowSharing: Bool?

    public init(hostName: String, hostVersion: String, hostPublicKey: Data, nonce: Data, isPaired: Bool, peerTailnetName: String? = nil,
                hostPlatform: HostPlatform? = nil, hostSignature: Data? = nil, hostKeyShare: Data? = nil, windowSharing: Bool? = nil) {
        self.hostName = hostName
        self.hostVersion = hostVersion
        self.hostPublicKey = hostPublicKey
        self.nonce = nonce
        self.isPaired = isPaired
        self.peerTailnetName = peerTailnetName
        self.hostPlatform = hostPlatform
        self.hostSignature = hostSignature
        self.hostKeyShare = hostKeyShare
        self.windowSharing = windowSharing
    }
}

public struct Authenticate: Codable, Sendable {
    /// Ed25519 signature over `AuthTranscript.clientBytes(...)` (or, from a client whose hello had
    /// no `clientNonce`, the older `AuthTranscript.bytes(...)`).
    public var signature: Data
    /// One-time pairing code shown on the host, required when not yet paired (over Tailscale).
    public var pairingCode: String?
    /// Instead of a code: the device's proof that it saw the pairing link named in its hello
    /// (`PairingLink.proof` over the transcript it signs, 32 bytes), or that it holds the
    /// computer's Apple Account pairing secret (`AccountPairing.proof`: the secret's 8-byte id,
    /// then the 32-byte MAC; 40 bytes, so the length says which). Absent from older clients.
    public var pairingProof: Data?
    /// The stream a paired device wants for its screen session, so the host starts on it as soon as
    /// it has let the device in, a round trip sooner. The host says it did with
    /// `AuthResult.displaySelected`; from one that doesn't (an older one), the device asks again
    /// with `selectDisplay` as before. Absent from older clients and for anything but a screen session.
    public var selectDisplay: SelectDisplay?

    public init(signature: Data, pairingCode: String? = nil, pairingProof: Data? = nil, selectDisplay: SelectDisplay? = nil) {
        self.signature = signature
        self.pairingCode = pairingCode
        self.pairingProof = pairingProof
        self.selectDisplay = selectDisplay
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        signature = try container.decode(Data.self, forKey: .signature)
        pairingCode = try container.decodeIfPresent(String.self, forKey: .pairingCode)
        pairingProof = try container.decodeIfPresent(Data.self, forKey: .pairingProof)
        // One this host can't read (a newer client's) never costs the sign-in: it goes unanswered.
        selectDisplay = try? container.decodeIfPresent(SelectDisplay.self, forKey: .selectDisplay)
    }
}

public enum AuthStatus: String, Codable, Sendable {
    case ok
    case pairingRequired
    case badPairingCode
    case badSignature
    case denied
    case versionMismatch
}

public struct HostCapabilities: Codable, Sendable, Equatable {
    public var codecs: [VideoCodec]
    public var canManageVirtualDisplay: Bool
    public var clipboard: Bool
    public var maxFPS: Int
    /// Engines that accept `dictationControl`/`micAudio`, best first. Nil from older hosts, which
    /// would drop the session on those kinds, so the client must not send them then.
    public var dictationEngines: [DictationEngineID]?
    /// The host can stream the Mac's audio (`audioRequest` → `audioConfig`/`audioPacket`). Nil
    /// from older hosts, which would drop the session on `audioRequest`.
    public var audio: Bool?
    /// The host accepts a file channel (`attachMedia` with the session token) and the file
    /// transfer kinds on it. Nil from older hosts.
    public var fileTransfer: Bool?
    /// The host accepts files-only sessions (`ClientFeatures.filesOnly`) and keeps a file channel
    /// running after the session that opened it ends, until the client closes it. Nil from older
    /// hosts, which close the file channel with the session.
    public var filesOnlySessions: Bool?
    /// What the host runs (also in `Challenge.hostPlatform`). Nil from older hosts, which are all
    /// Macs.
    public var platform: HostPlatform?
    /// For a client that said `ClientFeatures.localCursor`: the video leaves the pointer out, and
    /// the host sends `cursorShape` (at stream start and whenever the pointer's look changes) and
    /// `cursorPosition` (when it's shown or hidden). Nil from hosts that always draw the pointer
    /// into the video (every Mac: macOS has no public API for the system cursor's image).
    public var cursorShapes: Bool?
    /// The host can black out its own screen (`curtainRequest`). Nil from older hosts, which would
    /// drop the session on that kind.
    public var curtain: Bool?
    /// The computer's own Natural Scrolling setting (a Mac's `com.apple.swipescrolldirection`), so
    /// a device can start that computer's Natural Scrolling toggle the same way. Nil from PCs and
    /// older hosts.
    public var naturalScroll: Bool?
    /// Whether input reaches apps that run as administrator (Task Manager, installers): false from a
    /// PC whose host isn't elevated, where Windows drops it. Nil from Macs and older hosts.
    public var canControlAdminApps: Bool?

    /// The host runs input-only sessions (`ClientFeatures.inputOnly`): no capture or video, and
    /// `PointerAction.moveBy` moves the pointer from wherever it is. Nil from older hosts, which
    /// treat such a session as an ordinary screen session waiting for a display.
    public var inputOnlySessions: Bool?
    /// The host takes `stylusEvent` (Apple Pencil pressure and tilt as tablet events). Nil from
    /// older hosts, which would drop the session on that kind.
    public var stylus: Bool?
    /// The host takes `streamPause`: while the device is away it holds video and sound, and
    /// answers the resume with a keyframe. Nil from older hosts, which would drop the session on
    /// that kind.
    public var streamPause: Bool?
    /// The host lists its running apps and brings one forward, hides or quits it (`appCommand`,
    /// `appList`, `appIcon`). Nil from older hosts and the Windows host.
    public var apps: Bool?
    /// The host can make each window that comes forward fill the screen
    /// (`WindowOptions.fillWindows`). Nil from older hosts and the Windows host.
    public var windowFill: Bool?
    /// The host can say when the front app's focus enters or leaves a text field (`textFocus`).
    /// Nil from older hosts and the Windows host.
    public var textFocus: Bool?
    /// The host starts Siri on its computer (`HostCommand.openSiri`). Nil from older hosts and the
    /// Windows host, which would drop the session on that command.
    public var siri: Bool?
    /// The host opens its search launcher on its computer (`HostCommand.openSearch`: Spotlight at
    /// its configured shortcut, or Raycast when Spotlight is off and Raycast is running, even when
    /// another launcher owns ⌘Space). Nil from older hosts and the Windows host.
    public var search: Bool?
    /// Casement Host lets agents on the computer use it and reports them (`agentState`), and
    /// takes `agentControl`. Nil from older hosts, the Windows host, and a Mac with agents off.
    public var agents: Bool?
    /// The host leaves its pointer out of the picture when asked (`WindowOptions.showsCursor`),
    /// without restarting the stream. Nil from older hosts and the Windows host.
    public var cursorVisibility: Bool?
    /// The host sends a full-RGB `stillFrame` of a screen that has gone still, to a client that
    /// said `ClientFeatures.stillFrame`. Nil from older hosts and the Windows host.
    public var stillFrame: Bool?
    /// The host takes `touchEvent`: fingers arrive on the computer as real touches, through a
    /// touchscreen it makes for the streamed display (Casement Host for Mac on macOS 27, where it
    /// can make one). Nil from older hosts, which would drop the session on that kind, and from PCs.
    public var touch: Bool?
    /// The host accepts optional trailing sample timestamps (`sampleTimeMicros`, `sampleAgeMicros`)
    /// on `touchEvent` payloads so buffered touch replays preserve real spacing and velocity. Nil
    /// from older hosts, which expect the untimed payload.
    public var touchTimestamps: Bool?
    /// This session accepts only a window from its own picker as a picture source.
    public var windowSharing: Bool?
    /// The host reports visible window traffic-light button bounds (`windowButtons`) and accepts
    /// verified `AXPress` actions (`windowButtonAction`) in desktop sessions. Nil from older hosts,
    /// the Windows host, and non-desktop sessions.
    public var windowButtons: Bool?
    /// Mac desktop sessions may subscribe to opaque prompt geometry.
    public var promptFocus: Bool?
    /// Mac desktop sessions may open and track apps by bundle ID and request sized icons.
    public var appMode: Bool?
    /// The host accepts live microphone passthrough (`liveMicControl`, `liveMicAudio`) and sends
    /// `liveMicStatus` in desktop sessions. Nil from older hosts, the Windows host, and
    /// non-desktop sessions.
    public var liveMic: Bool?

    public init(codecs: [VideoCodec], canManageVirtualDisplay: Bool, clipboard: Bool, maxFPS: Int, dictationEngines: [DictationEngineID]? = nil,
                audio: Bool? = nil, fileTransfer: Bool? = nil, filesOnlySessions: Bool? = nil, platform: HostPlatform? = nil, cursorShapes: Bool? = nil,
                curtain: Bool? = nil, naturalScroll: Bool? = nil, canControlAdminApps: Bool? = nil,
                inputOnlySessions: Bool? = nil, stylus: Bool? = nil, streamPause: Bool? = nil,
                apps: Bool? = nil, windowFill: Bool? = nil, textFocus: Bool? = nil, siri: Bool? = nil, search: Bool? = nil, agents: Bool? = nil,
                cursorVisibility: Bool? = nil, stillFrame: Bool? = nil, touch: Bool? = nil, touchTimestamps: Bool? = nil,
                windowSharing: Bool? = nil, windowButtons: Bool? = nil,
                promptFocus: Bool? = nil, appMode: Bool? = nil, liveMic: Bool? = nil) {
        self.codecs = codecs
        self.canManageVirtualDisplay = canManageVirtualDisplay
        self.clipboard = clipboard
        self.maxFPS = maxFPS
        self.dictationEngines = dictationEngines
        self.audio = audio
        self.fileTransfer = fileTransfer
        self.filesOnlySessions = filesOnlySessions
        self.curtain = curtain
        self.platform = platform
        self.cursorShapes = cursorShapes
        self.naturalScroll = naturalScroll
        self.canControlAdminApps = canControlAdminApps
        self.inputOnlySessions = inputOnlySessions
        self.stylus = stylus
        self.streamPause = streamPause
        self.apps = apps
        self.windowFill = windowFill
        self.textFocus = textFocus
        self.siri = siri
        self.search = search
        self.agents = agents
        self.cursorVisibility = cursorVisibility
        self.stillFrame = stillFrame
        self.touch = touch
        self.touchTimestamps = touchTimestamps
        self.windowSharing = windowSharing
        self.windowButtons = windowButtons
        self.promptFocus = promptFocus
        self.appMode = appMode
        self.liveMic = liveMic
    }
}

public struct AuthResult: Codable, Sendable {
    public var status: AuthStatus
    public var message: String?
    /// Opaque token the client's file channel presents in `attachMedia` to join this session.
    /// Single use, bound to this connection's peer address, and revoked when the session ends
    /// (a channel that already attached may outlive it, see `HostCapabilities.filesOnlySessions`).
    /// Only sent to a client whose `Hello.features.fileTransfer` is true.
    public var sessionToken: Data?
    public var displays: [DisplayInfo]?
    public var capabilities: HostCapabilities?
    public var readiness: HostReadiness?
    /// What the computer is, in the words its own system uses ("MacBook Pro (14-inch, Nov 2023)",
    /// as About This Mac says), so a device's list can say so. Sent only with `ok`, so only a
    /// paired device learns it; nil from older hosts and from the Windows host for now.
    public var hostModel: String?
    /// The host took `Authenticate.selectDisplay`, so the device doesn't send it again. Nil from
    /// older hosts, and when nothing was asked.
    public var displaySelected: Bool?

    public init(status: AuthStatus, message: String? = nil, sessionToken: Data? = nil, displays: [DisplayInfo]? = nil, capabilities: HostCapabilities? = nil,
                readiness: HostReadiness? = nil, hostModel: String? = nil, displaySelected: Bool? = nil) {
        self.status = status
        self.message = message
        self.sessionToken = sessionToken
        self.displays = displays
        self.capabilities = capabilities
        self.readiness = readiness
        self.hostModel = hostModel
        self.displaySelected = displaySelected
    }
}

public struct HostReadiness: Codable, Sendable {
    public var screenRecordingGranted: Bool
    public var accessibilityGranted: Bool
    public init(screenRecordingGranted: Bool, accessibilityGranted: Bool) {
        self.screenRecordingGranted = screenRecordingGranted
        self.accessibilityGranted = accessibilityGranted
    }
}

public struct AttachMedia: Codable, Sendable {
    public var sessionToken: Data
    public init(sessionToken: Data) { self.sessionToken = sessionToken }
}

// MARK: - Session control

public enum DisplaySelection: Codable, Sendable, Equatable {
    /// Stream a specific existing display.
    case display(UInt32)
    /// Ask the host to provide (or resize) a virtual display matching the viewport.
    case fitViewport(Viewport)
}

public struct SelectDisplay: Codable, Sendable, Equatable {
    public var selection: DisplaySelection
    public var targetFPS: Int
    public var quality: QualityPreset
    public var preferredCodec: VideoCodec?
    /// When true, `.fitViewport` asks the host to provision a virtual display sized to the
    /// viewport. When false or absent the host streams its main display at once.
    public var useVirtualDisplay: Bool?

    public init(selection: DisplaySelection, targetFPS: Int, quality: QualityPreset, preferredCodec: VideoCodec? = nil, useVirtualDisplay: Bool? = nil) {
        self.selection = selection
        self.targetFPS = targetFPS
        self.quality = quality
        self.preferredCodec = preferredCodec
        self.useVirtualDisplay = useVirtualDisplay
    }
}

public struct DisplayList: Codable, Sendable {
    public var displays: [DisplayInfo]
    public init(displays: [DisplayInfo]) { self.displays = displays }
}

/// Host acknowledgement of the geometry actually being streamed.
public struct StreamConfig: Codable, Sendable, Equatable {
    public var display: DisplayInfo
    public var codec: VideoCodec
    public var fps: Int
    public var bitrateKbps: Int
    /// Only for the selected window. Some apps expose no unambiguous Accessibility window or
    /// have a fixed size. Absence never grants either ability on a window connection.
    public var windowControl: Bool?
    public var windowResize: Bool?

    public init(display: DisplayInfo, codec: VideoCodec, fps: Int, bitrateKbps: Int, windowControl: Bool? = nil, windowResize: Bool? = nil) {
        self.display = display
        self.codec = codec
        self.fps = fps
        self.bitrateKbps = bitrateKbps
        self.windowControl = windowControl
        self.windowResize = windowResize
    }
}

public struct ViewportChanged: Codable, Sendable {
    public var viewport: Viewport
    public init(viewport: Viewport) { self.viewport = viewport }
}

public struct QualityFeedback: Codable, Sendable {
    public var rttMillis: Double
    public var decodeMillis: Double
    public var framesReceived: UInt64
    public var framesDropped: UInt64
    public var queueDepth: Int
    public var bytesReceived: UInt64
    public var windowSeconds: Double

    public init(rttMillis: Double, decodeMillis: Double, framesReceived: UInt64, framesDropped: UInt64, queueDepth: Int, bytesReceived: UInt64, windowSeconds: Double) {
        self.rttMillis = rttMillis
        self.decodeMillis = decodeMillis
        self.framesReceived = framesReceived
        self.framesDropped = framesDropped
        self.queueDepth = queueDepth
        self.bytesReceived = bytesReceived
        self.windowSeconds = windowSeconds
    }
}

public struct StreamStats: Codable, Sendable, Equatable {
    public var captureFPS: Double
    public var encodeMillis: Double
    public var bitrateKbps: Int
    public var targetBitrateKbps: Int
    public var framesSent: UInt64
    public var framesSkipped: UInt64

    public init(captureFPS: Double, encodeMillis: Double, bitrateKbps: Int, targetBitrateKbps: Int, framesSent: UInt64, framesSkipped: UInt64) {
        self.captureFPS = captureFPS
        self.encodeMillis = encodeMillis
        self.bitrateKbps = bitrateKbps
        self.targetBitrateKbps = targetBitrateKbps
        self.framesSent = framesSent
        self.framesSkipped = framesSkipped
    }
}

public struct ClipboardPayload: Codable, Sendable, Equatable {
    public var text: String?
    /// PNG-encoded image, if the clipboard held an image.
    public var imagePNG: Data?
    /// Rich text (RTF) alongside `text`, when available.
    public var rtf: Data?

    public init(text: String? = nil, imagePNG: Data? = nil, rtf: Data? = nil) {
        self.text = text
        self.imagePNG = imagePNG
        self.rtf = rtf
    }

    public var isEmpty: Bool { text == nil && imagePNG == nil && rtf == nil }
}

/// Which engine is producing frames and accepting input on the host.
public enum HostInputPath: String, Codable, Sendable {
    /// ScreenCaptureKit + CGEvent (normal, unlocked session).
    case native
    /// Apple Screen Sharing bridge (lock screen / login window; passes Secure Input).
    case screenSharingBridge
}

/// Host-side conditions the client should surface (locked screen, secure input, active path).
public struct HostStatus: Codable, Sendable, Equatable {
    public var isScreenLocked: Bool
    public var isSecureInputActive: Bool
    public var inputPath: HostInputPath
    public var message: String?
    /// The Mac's display is asleep, so there's no picture until it wakes. Nil from hosts that
    /// predate it (optional, so both sides decode the other's JSON either way).
    public var isDisplayAsleep: Bool?
    /// The display is awake but the host has had no picture of it for a few seconds (capture
    /// won't start); it keeps trying. Nil from hosts that predate it.
    public var isScreenUnavailable: Bool?
    /// The selected window is on the Stage Manager strip. Capture resumes when it returns.
    public var isWindowPaused: Bool?
    /// A PC's host isn't elevated and the device's latest click or key press went to an app that
    /// runs as administrator, so Windows dropped it: that app's window title ("Task Manager").
    /// Nil once a press reaches an ordinary window, and from Macs and older hosts.
    public var blockedAdminApp: String?
    /// The PC's Casement Host Service shows and controls Windows' secure desktop (the lock screen,
    /// administrator prompts, Ctrl+Alt+Del), so a locked PC can be unlocked from here and
    /// `isSecureInputActive` stays false. Nil from Macs, older hosts and PCs without it.
    public var controlsSecureDesktop: Bool?
    /// Windows hides the foreground window but permits an ordinary Escape on this desktop.
    /// Nil for inaccessible desktops, older hosts and Macs.
    public var canSendEscape: Bool?
    /// Sent once, just before the host closes every connection on its way out: Casement Host is
    /// quitting (the Mac stays logged in, so the device doesn't offer Log In for this outage), or
    /// the Mac is restarting, logging out or shutting down. Nil in every other status, from older
    /// hosts and from PCs; older devices ignore it.
    public var goingAway: HostGoingAway?

    public init(isScreenLocked: Bool, isSecureInputActive: Bool, inputPath: HostInputPath, message: String? = nil,
                isDisplayAsleep: Bool? = nil, isScreenUnavailable: Bool? = nil, blockedAdminApp: String? = nil,
                controlsSecureDesktop: Bool? = nil, goingAway: HostGoingAway? = nil, canSendEscape: Bool? = nil,
                isWindowPaused: Bool? = nil) {
        self.isScreenLocked = isScreenLocked
        self.isSecureInputActive = isSecureInputActive
        self.inputPath = inputPath
        self.message = message
        self.isDisplayAsleep = isDisplayAsleep
        self.isScreenUnavailable = isScreenUnavailable
        self.isWindowPaused = isWindowPaused
        self.blockedAdminApp = blockedAdminApp
        self.controlsSecureDesktop = controlsSecureDesktop
        self.canSendEscape = canSendEscape
        self.goingAway = goingAway
    }
}

/// Why the host is closing every connection (`HostStatus.goingAway`). A string on the wire, so a
/// reason a later host adds still decodes.
public struct HostGoingAway: RawRepresentable, Codable, Hashable, Sendable {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(from decoder: any Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    /// Casement Host quit (by hand, or to install an update) and the Mac stays logged in.
    public static let quitting = HostGoingAway(rawValue: "quitting")
    public static let restarting = HostGoingAway(rawValue: "restarting")
    public static let loggingOut = HostGoingAway(rawValue: "loggingOut")
    public static let shuttingDown = HostGoingAway(rawValue: "shuttingDown")
}

public enum HostCommand: String, Codable, Sendable {
    case lockScreen
    case sleepDisplay
    case wakeDisplay
    case releaseAllInput
    case refreshDisplays
    case restoreDisplays
    /// Starts Siri on the Mac, as if its own Siri key were pressed. Only sent to a host whose
    /// capabilities say `siri`: an older host, or a PC, would fail to decode it and drop the session.
    case openSiri
    /// Opens Spotlight or the Mac's search launcher (such as Raycast when Spotlight is disabled),
    /// distinct from a literal ⌘Space key press. Only sent to a host whose capabilities say `search`.
    case openSearch
}

public struct HostCommandMessage: Codable, Sendable {
    public var command: HostCommand
    public init(command: HostCommand) { self.command = command }
}

public struct Ping: Codable, Sendable {
    public var sentAtNanos: UInt64
    public init(sentAtNanos: UInt64) { self.sentAtNanos = sentAtNanos }
}

public struct Pong: Codable, Sendable {
    public var echoNanos: UInt64
    public init(echoNanos: UInt64) { self.echoNanos = echoNanos }
}

/// The host or the device ends the session on purpose. A host that hands its screen to another
/// device names that device (`movedToName`, `movedToModel`: its `Hello.clientName` and
/// `Hello.deviceModel`), so the device that was showing it can say where the screen went and not
/// reconnect by itself. Both are omitted otherwise; an older device ignores them and shows the
/// session as ended.
public struct DisconnectMessage: Codable, Sendable, Equatable {
    public var reason: String
    /// The device now showing the screen, when another device took it over.
    public var movedToName: String?
    /// That device's hardware model ("iPad16,6", "Mac16,1", "RealityDevice14,1").
    public var movedToModel: String?
    public init(reason: String, movedToName: String? = nil, movedToModel: String? = nil) {
        self.reason = reason
        self.movedToName = movedToName
        self.movedToModel = movedToModel
    }

    /// Another device took the screen over.
    public var isHandoff: Bool { movedToName != nil }
}

public struct ProtocolErrorMessage: Codable, Sendable, Error {
    public var code: String
    public var message: String
    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }
}

public struct TextInput: Codable, Sendable {
    public var text: String
    public init(text: String) { self.text = text }
}

/// Key modifier flags shared by both platforms (mirrors the meaningful CGEventFlags bits).
public struct KeyModifiers: OptionSet, Codable, Sendable, Hashable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let capsLock = KeyModifiers(rawValue: 1 << 0)
    public static let shift = KeyModifiers(rawValue: 1 << 1)
    public static let control = KeyModifiers(rawValue: 1 << 2)
    public static let option = KeyModifiers(rawValue: 1 << 3)
    public static let command = KeyModifiers(rawValue: 1 << 4)
    public static let function = KeyModifiers(rawValue: 1 << 5)
}

public struct ModifierState: Codable, Sendable, Equatable {
    public var modifiers: KeyModifiers
    public init(modifiers: KeyModifiers) { self.modifiers = modifiers }
}

// MARK: - Video configuration & cursor shape (JSON, infrequent)

public struct VideoConfig: Codable, Sendable, Equatable {
    public var codec: VideoCodec
    public var width: Int
    public var height: Int
    /// Raw parameter set NAL units (VPS/SPS/PPS) without start codes or length prefixes.
    public var parameterSets: [Data]
    public var nalLengthSize: Int
    public var fps: Int

    public init(codec: VideoCodec, width: Int, height: Int, parameterSets: [Data], nalLengthSize: Int = 4, fps: Int) {
        self.codec = codec
        self.width = width
        self.height = height
        self.parameterSets = parameterSets
        self.nalLengthSize = nalLengthSize
        self.fps = fps
    }
}

public struct CursorShape: Codable, Sendable, Equatable {
    public var pngData: Data
    public var widthPoints: Double
    public var heightPoints: Double
    public var hotspotX: Double
    public var hotspotY: Double
    public var scale: Double

    public init(pngData: Data, widthPoints: Double, heightPoints: Double, hotspotX: Double, hotspotY: Double, scale: Double) {
        self.pngData = pngData
        self.widthPoints = widthPoints
        self.heightPoints = heightPoints
        self.hotspotX = hotspotX
        self.hotspotY = hotspotY
        self.scale = scale
    }
}
