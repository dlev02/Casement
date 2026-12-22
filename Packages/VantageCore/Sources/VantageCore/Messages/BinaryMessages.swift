import Foundation

/// One encoded access unit. NAL units use 4-byte big-endian length prefixes (AVCC/HVCC style).
public struct VideoFrame: Sendable, Equatable {
    public var sequence: UInt64
    /// Host capture time in nanoseconds on the host's monotonic clock.
    public var captureNanos: UInt64
    public var isKeyframe: Bool
    public var width: UInt32
    public var height: UInt32
    public var data: Data

    public init(sequence: UInt64, captureNanos: UInt64, isKeyframe: Bool, width: UInt32, height: UInt32, data: Data) {
        self.sequence = sequence
        self.captureNanos = captureNanos
        self.isKeyframe = isKeyframe
        self.width = width
        self.height = height
        self.data = data
    }

    var encodedLength: Int { 25 + data.count }

    func encode(into writer: inout BinaryWriter) {
        writer.write(sequence)
        writer.write(captureNanos)
        writer.write(isKeyframe)
        writer.write(width)
        writer.write(height)
        writer.writeRaw(data)
    }

    func encode() -> Data {
        var writer = BinaryWriter(capacity: encodedLength)
        encode(into: &writer)
        return writer.data
    }

    static func decode(_ payload: Data) throws -> VideoFrame {
        var reader = BinaryReader(payload)
        let sequence = try reader.readUInt64()
        let captureNanos = try reader.readUInt64()
        let isKeyframe = try reader.readBool()
        let width = try reader.readUInt32()
        let height = try reader.readUInt32()
        let data = reader.readRemaining()
        return VideoFrame(sequence: sequence, captureNanos: captureNanos, isKeyframe: isKeyframe, width: width, height: height, data: data)
    }
}

/// How a `StillFrame`'s image is compressed.
public enum StillFrameFormat: UInt8, Sendable {
    /// Lossless.
    case png = 0
    /// Full-resolution chroma (4:4:4), for a picture PNG can't keep small.
    case jpeg = 1
}

/// Host → client: the screen as it is, in full RGB, once it has been still for a moment. The
/// video's 4:2:0 chroma blurs small coloured detail (icons, badges, subpixel text); this picture
/// covers the video until the next video frame, which always replaces it. `sequence` is the
/// `VideoFrame.sequence` of the last frame sent before it was taken: a client that has had a
/// newer frame since throws it away.
public struct StillFrame: Sendable, Equatable {
    public var sequence: UInt64
    public var width: UInt32
    public var height: UInt32
    public var format: StillFrameFormat
    public var data: Data

    public init(sequence: UInt64, width: UInt32, height: UInt32, format: StillFrameFormat, data: Data) {
        self.sequence = sequence
        self.width = width
        self.height = height
        self.format = format
        self.data = data
    }

    var encodedLength: Int { 17 + data.count }

    func encode(into writer: inout BinaryWriter) {
        writer.write(sequence)
        writer.write(width)
        writer.write(height)
        writer.write(format.rawValue)
        writer.writeRaw(data)
    }

    func encode() -> Data {
        var writer = BinaryWriter(capacity: encodedLength)
        encode(into: &writer)
        return writer.data
    }

    static func decode(_ payload: Data) throws -> StillFrame {
        var reader = BinaryReader(payload)
        let sequence = try reader.readUInt64()
        let width = try reader.readUInt32()
        let height = try reader.readUInt32()
        let format = try reader.readEnum(StillFrameFormat.self)
        return StillFrame(sequence: sequence, width: width, height: height, format: format, data: reader.readRemaining())
    }
}

/// Host → client cursor location in display points (origin top-left of the streamed display).
public struct CursorPosition: Sendable, Equatable {
    public var x: Float
    public var y: Float
    public var isVisible: Bool

    public init(x: Float, y: Float, isVisible: Bool) {
        self.x = x
        self.y = y
        self.isVisible = isVisible
    }

    var encodedLength: Int { 9 }

    func encode(into writer: inout BinaryWriter) {
        writer.write(x)
        writer.write(y)
        writer.write(isVisible)
    }

    func encode() -> Data {
        var writer = BinaryWriter(capacity: encodedLength)
        encode(into: &writer)
        return writer.data
    }

    static func decode(_ payload: Data) throws -> CursorPosition {
        var reader = BinaryReader(payload)
        return CursorPosition(x: try reader.readFloat(), y: try reader.readFloat(), isVisible: try reader.readBool())
    }
}

public enum PointerButton: UInt8, Sendable, Codable {
    case left = 0
    case right = 1
    case middle = 2
    case back = 3
    case forward = 4
}

public enum PointerAction: UInt8, Sendable {
    /// Move (or drag, when a button is held) to the given location.
    case move = 0
    case down = 1
    case up = 2
    /// Move (or drag) by `x`, `y` points from wherever the pointer is now: an input-only session's
    /// trackpad, which can't see the screen to aim at. Only sent to hosts whose capabilities say
    /// `inputOnlySessions`; older hosts can't decode it.
    case moveBy = 3
}

/// Client → host pointer event in display points of the streamed display.
public struct PointerEvent: Sendable, Equatable {
    public var action: PointerAction
    public var button: PointerButton
    public var x: Float
    public var y: Float
    public var clickCount: UInt8
    public var modifiers: KeyModifiers

    public init(action: PointerAction, button: PointerButton = .left, x: Float, y: Float, clickCount: UInt8 = 1, modifiers: KeyModifiers = []) {
        self.action = action
        self.button = button
        self.x = x
        self.y = y
        self.clickCount = clickCount
        self.modifiers = modifiers
    }

    var encodedLength: Int { 15 }

    func encode(into writer: inout BinaryWriter) {
        writer.write(action.rawValue)
        writer.write(button.rawValue)
        writer.write(x)
        writer.write(y)
        writer.write(clickCount)
        writer.write(modifiers.rawValue)
    }

    func encode() -> Data {
        var writer = BinaryWriter(capacity: encodedLength)
        encode(into: &writer)
        return writer.data
    }

    static func decode(_ payload: Data) throws -> PointerEvent {
        var reader = BinaryReader(payload)
        let action = try reader.readEnum(PointerAction.self)
        let button = try reader.readEnum(PointerButton.self)
        let x = try reader.readFloat()
        let y = try reader.readFloat()
        let clickCount = try reader.readUInt8()
        let modifiers = KeyModifiers(rawValue: try reader.readUInt32())
        return PointerEvent(action: action, button: button, x: x, y: y, clickCount: clickCount, modifiers: modifiers)
    }
}

public enum ScrollPhase: UInt8, Sendable {
    case none = 0
    case began = 1
    case changed = 2
    case ended = 3
    case cancelled = 4
}

public enum MomentumPhase: UInt8, Sendable {
    case none = 0
    case began = 1
    case changed = 2
    case ended = 3
}

/// Client → host scroll event.
///
/// Continuous (trackpad / touch) scrolls carry pixel deltas and gesture phases; the host
/// synthesizes momentum from `velocity` when the gesture ends. Discrete (wheel) scrolls
/// carry line deltas with `isContinuous == false`.
public struct ScrollEvent: Sendable, Equatable {
    public var phase: ScrollPhase
    public var momentum: MomentumPhase
    public var isContinuous: Bool
    public var deltaX: Float
    public var deltaY: Float
    public var x: Float
    public var y: Float
    /// Points per second at gesture end; zero otherwise.
    public var velocityX: Float
    public var velocityY: Float
    public var modifiers: KeyModifiers

    public init(phase: ScrollPhase, momentum: MomentumPhase = .none, isContinuous: Bool, deltaX: Float, deltaY: Float, x: Float, y: Float, velocityX: Float = 0, velocityY: Float = 0, modifiers: KeyModifiers = []) {
        self.phase = phase
        self.momentum = momentum
        self.isContinuous = isContinuous
        self.deltaX = deltaX
        self.deltaY = deltaY
        self.x = x
        self.y = y
        self.velocityX = velocityX
        self.velocityY = velocityY
        self.modifiers = modifiers
    }

    var encodedLength: Int { 31 }

    func encode(into writer: inout BinaryWriter) {
        writer.write(phase.rawValue)
        writer.write(momentum.rawValue)
        writer.write(isContinuous)
        writer.write(deltaX)
        writer.write(deltaY)
        writer.write(x)
        writer.write(y)
        writer.write(velocityX)
        writer.write(velocityY)
        writer.write(modifiers.rawValue)
    }

    func encode() -> Data {
        var writer = BinaryWriter(capacity: encodedLength)
        encode(into: &writer)
        return writer.data
    }

    static func decode(_ payload: Data) throws -> ScrollEvent {
        var reader = BinaryReader(payload)
        let phase = try reader.readEnum(ScrollPhase.self)
        let momentum = try reader.readEnum(MomentumPhase.self)
        let isContinuous = try reader.readBool()
        let deltaX = try reader.readFloat()
        let deltaY = try reader.readFloat()
        let x = try reader.readFloat()
        let y = try reader.readFloat()
        let velocityX = try reader.readFloat()
        let velocityY = try reader.readFloat()
        let modifiers = KeyModifiers(rawValue: try reader.readUInt32())
        return ScrollEvent(phase: phase, momentum: momentum, isContinuous: isContinuous, deltaX: deltaX, deltaY: deltaY, x: x, y: y, velocityX: velocityX, velocityY: velocityY, modifiers: modifiers)
    }
}

public enum StylusPhase: UInt8, Sendable {
    /// The tip is over the screen without touching it (Apple Pencil Pro and M2 iPads hover).
    case hover = 0
    case down = 1
    case move = 2
    case up = 3
    /// The Pencil left hover range, or the stroke was taken by the system.
    case leave = 4
}

/// Client → host Apple Pencil sample, in display points of the streamed display, posted on a Mac
/// as tablet events so drawing apps get pressure and tilt. One per coalesced touch, so a stroke
/// keeps the Pencil's own sample rate. 26 bytes.
public struct StylusEvent: Sendable, Equatable {
    public var phase: StylusPhase
    public var x: Float
    public var y: Float
    /// 0 (hovering, or barely touching) to 1 (the Pencil's hardest press): `force / maximumPossibleForce`.
    public var pressure: Float
    /// Radians between the Pencil and the screen: π/2 straight up, toward 0 as it lies flat.
    public var altitude: Float
    /// Radians the Pencil points toward, in display space: 0 along +x, increasing toward +y
    /// (clockwise on screen).
    public var azimuth: Float
    /// For `down` and `up`: 2 for the second tap of a double-tap, as a mouse's click count.
    public var clickCount: UInt8
    public var modifiers: KeyModifiers

    public init(phase: StylusPhase, x: Float, y: Float, pressure: Float, altitude: Float, azimuth: Float, clickCount: UInt8 = 1,
                modifiers: KeyModifiers = []) {
        self.phase = phase
        self.clickCount = clickCount
        self.x = x
        self.y = y
        self.pressure = pressure
        self.altitude = altitude
        self.azimuth = azimuth
        self.modifiers = modifiers
    }

    /// Tablet tilt in -1…1 on each axis (CGEvent's `tabletEventTiltX`/`Y`): how far the Pencil
    /// leans from upright, toward where it points.
    public var tilt: (x: Double, y: Double) {
        let lean = max(0, min(1, (Double.pi / 2 - Double(altitude)) / (Double.pi / 2)))
        return (lean * cos(Double(azimuth)), lean * sin(Double(azimuth)))
    }

    var encodedLength: Int { 26 }

    func encode(into writer: inout BinaryWriter) {
        writer.write(phase.rawValue)
        writer.write(x)
        writer.write(y)
        writer.write(pressure)
        writer.write(altitude)
        writer.write(azimuth)
        writer.write(clickCount)
        writer.write(modifiers.rawValue)
    }

    func encode() -> Data {
        var writer = BinaryWriter(capacity: encodedLength)
        encode(into: &writer)
        return writer.data
    }

    static func decode(_ payload: Data) throws -> StylusEvent {
        var reader = BinaryReader(payload)
        let phase = try reader.readEnum(StylusPhase.self)
        return StylusEvent(phase: phase, x: try reader.readFloat(), y: try reader.readFloat(), pressure: try reader.readFloat(),
                           altitude: try reader.readFloat(), azimuth: try reader.readFloat(), clickCount: try reader.readUInt8(),
                           modifiers: KeyModifiers(rawValue: try reader.readUInt32()))
    }
}

public enum TouchPhase: UInt8, Sendable {
    /// The finger landed in this event.
    case down = 0
    /// Still down (moved or not).
    case move = 1
    /// Lifted in this event: listed once more, then gone.
    case up = 2
    /// Taken by the system (a Home swipe, an alert) rather than lifted: the host lets go without
    /// letting it count as a tap.
    case cancel = 3
}

/// One finger in a `TouchEvent`, in display points of the streamed display (top-left origin, as
/// `PointerEvent`).
public struct TouchContact: Sendable, Equatable {
    /// Stable while the finger is down (0…15; the device reuses the lowest free one).
    public var id: UInt8
    public var phase: TouchPhase
    public var x: Float
    public var y: Float

    public init(id: UInt8, phase: TouchPhase, x: Float, y: Float) {
        self.id = id
        self.phase = phase
        self.x = x
        self.y = y
    }
}

/// Optional trailing sample timing on a `TouchEvent` (12 bytes: `sampleTimeMicros u64 | sampleAgeMicros u32`),
/// sent only when the host advertises `HostCapabilities.touchTimestamps`.
public struct TouchTiming: Sendable, Equatable {
    /// Client monotonic sample timestamp in microseconds (derived from `UITouch.timestamp`).
    public var sampleTimeMicros: UInt64
    /// Microseconds elapsed between the sample and when the packet was sent.
    public var sampleAgeMicros: UInt32

    public init(sampleTimeMicros: UInt64, sampleAgeMicros: UInt32) {
        self.sampleTimeMicros = sampleTimeMicros
        self.sampleAgeMicros = sampleAgeMicros
    }
}

/// Client → host fingers as real touches (`HostCapabilities.touch`): every finger down on the
/// picture, each with its phase, sent whenever any of them changes. A lifted or cancelled finger
/// appears once with that phase and not again. The modifiers are held on the computer while
/// any finger is down (a sticky ⌘ from the control strip). `count u8`, then per contact
/// `id u8 | phase u8 | x f32 | y f32`, then `modifiers u32`, optionally followed by
/// `sampleTimeMicros u64 | sampleAgeMicros u32` (12 bytes) when `timing` is present:
/// 5 + 10 × count (+ 12 if timed) bytes.
public struct TouchEvent: Sendable, Equatable {
    /// More fingers than this in one event is refused as malformed.
    public static let maxContacts = 10
    public static let timingByteLength = 12

    public var contacts: [TouchContact]
    public var modifiers: KeyModifiers
    public var timing: TouchTiming?

    public init(contacts: [TouchContact], modifiers: KeyModifiers = [], timing: TouchTiming? = nil) {
        self.contacts = contacts
        self.modifiers = modifiers
        self.timing = timing
    }

    var encodedLength: Int { 5 + 10 * min(contacts.count, Self.maxContacts) + (timing == nil ? 0 : Self.timingByteLength) }

    func encode(into writer: inout BinaryWriter) {
        let listed = contacts.prefix(Self.maxContacts)
        writer.write(UInt8(listed.count))
        for contact in listed {
            writer.write(contact.id)
            writer.write(contact.phase.rawValue)
            writer.write(contact.x)
            writer.write(contact.y)
        }
        writer.write(modifiers.rawValue)
        if let timing {
            writer.write(timing.sampleTimeMicros)
            writer.write(timing.sampleAgeMicros)
        }
    }

    func encode() -> Data {
        var writer = BinaryWriter(capacity: encodedLength)
        encode(into: &writer)
        return writer.data
    }

    static func decode(_ payload: Data) throws -> TouchEvent {
        var reader = BinaryReader(payload)
        let count = try reader.readUInt8()
        guard count <= maxContacts else { throw BinaryDecodingError.invalidEnum("TouchEvent.count", UInt64(count)) }
        var contacts: [TouchContact] = []
        contacts.reserveCapacity(Int(count))
        for _ in 0 ..< count {
            let id = try reader.readUInt8()
            let phase = try reader.readEnum(TouchPhase.self)
            contacts.append(TouchContact(id: id, phase: phase, x: try reader.readFloat(), y: try reader.readFloat()))
        }
        let modifiers = KeyModifiers(rawValue: try reader.readUInt32())
        let timing: TouchTiming?
        switch reader.remaining {
        case 0:
            timing = nil
        case timingByteLength:
            timing = TouchTiming(sampleTimeMicros: try reader.readUInt64(), sampleAgeMicros: try reader.readUInt32())
        default:
            throw BinaryDecodingError.invalidLength("TouchEvent.timing", reader.remaining)
        }
        return TouchEvent(contacts: contacts, modifiers: modifiers, timing: timing)
    }
}

/// Client → host key event using macOS virtual key codes.
public struct KeyEvent: Sendable, Equatable {
    public var keyCode: UInt16
    public var isDown: Bool
    public var modifiers: KeyModifiers
    public var isRepeat: Bool

    public init(keyCode: UInt16, isDown: Bool, modifiers: KeyModifiers, isRepeat: Bool = false) {
        self.keyCode = keyCode
        self.isDown = isDown
        self.modifiers = modifiers
        self.isRepeat = isRepeat
    }

    /// A key-down that may move focus in or out of a text field (a modified chord with ⌘/⌃/⌥,
    /// Escape, or Return), shared by the client's text-focus keyboard rule and the host's
    /// WindowAssist. Plain letters and Shift-only typing return false.
    public var mayMoveFocus: Bool {
        isDown && (!modifiers.intersection([.command, .control, .option]).isEmpty
            || keyCode == 0x35 || keyCode == 0x24)
    }

    var encodedLength: Int { 8 }

    func encode(into writer: inout BinaryWriter) {
        writer.write(keyCode)
        writer.write(isDown)
        writer.write(modifiers.rawValue)
        writer.write(isRepeat)
    }

    func encode() -> Data {
        var writer = BinaryWriter(capacity: encodedLength)
        encode(into: &writer)
        return writer.data
    }

    static func decode(_ payload: Data) throws -> KeyEvent {
        var reader = BinaryReader(payload)
        let keyCode = try reader.readUInt16()
        let isDown = try reader.readBool()
        let modifiers = KeyModifiers(rawValue: try reader.readUInt32())
        let isRepeat = try reader.readBool()
        return KeyEvent(keyCode: keyCode, isDown: isDown, modifiers: modifiers, isRepeat: isRepeat)
    }
}
