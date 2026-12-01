import CoreGraphics
import VantageCore
import CoreHID
import Foundation
import IOKit
import IOKit.hid
import os

/// One session's virtual mouse buttons and keyboard: CoreHID devices that macOS treats as
/// hardware. Their events reach apps as if from a USB mouse and keyboard (source state HID
/// system, no posting process), so the apps that ignore injected input answer them: Little
/// Snitch's alerts drop simulated clicks and keys, Raycast's ⌘Space only answers a physical
/// keyboard, and Secure Event Input stops CGEvent keystrokes but not a keyboard.
///
/// `HIDVirtualDevice(properties:)` is nil unless the app is signed with
/// `com.apple.developer.hid.virtual.device` and a provisioning profile that grants it, so a build
/// without it (Debug signed for development, an unsigned CI build, a release made without the
/// profile) gets nil from `make` and the injector stays on CGEvents. Created when a session's
/// injector is, released with it: the kernel removes a device the moment its owner lets go (or
/// dies), and everything it held comes up with it.
///
/// The pointer is relative and only ever reports zero movement: the injector puts the pointer
/// where the picture says with a CGEvent move (exact on every display, and macOS applies no
/// acceleration to a zero delta), then presses or releases the buttons here. Reports go out
/// synchronously through the device's `IOHIDUserDevice`, so they keep their order with the
/// injector's CGEvents.
nonisolated final class VirtualHIDInput: @unchecked Sendable {
    private static let log = Log(.input)

    /// Casement's own vendor ID (not a real vendor's, so nothing is impersonated).
    static let vendorID: UInt32 = 0xF0C5
    static let pointerProductID: UInt32 = 0x0003
    static let keyboardProductID: UInt32 = 0x0005

    private let pointer: HIDVirtualDevice
    private let keyboard: HIDVirtualDevice
    private let pointerDevice: IOHIDUserDevice
    private let keyboardDevice: IOHIDUserDevice
    /// Registry IDs of the event services macOS made for these devices (the "sender" of their
    /// events), so the curtain can tell them from the Mac's own mouse and keyboard.
    let senderIDs: Set<UInt64>

    /// Buttons down (bit 0 left, 1 right, 2 middle, 3 back, 4 forward).
    private(set) var buttons: UInt8 = 0
    /// Modifier bits (HID 0xE0…0xE7) and up to six other keys held.
    private(set) var modifiers: UInt8 = 0
    private(set) var keys: [UInt8] = []

    private init(pointer: HIDVirtualDevice, keyboard: HIDVirtualDevice, pointerDevice: IOHIDUserDevice,
                 keyboardDevice: IOHIDUserDevice, senderIDs: Set<UInt64>) {
        self.pointer = pointer
        self.keyboard = keyboard
        self.pointerDevice = pointerDevice
        self.keyboardDevice = keyboardDevice
        self.senderIDs = senderIDs
    }

    deinit {
        Self.liveSenders.withLock { $0.subtract(senderIDs) }
    }

    /// Both devices, or nil (and one log line saying why) when macOS won't make them.
    static func make() async -> VirtualHIDInput? {
        guard let pointer = HIDVirtualDevice(properties: pointerProperties),
              let keyboard = HIDVirtualDevice(properties: keyboardProperties) else {
            log.info("virtual HID unavailable (the build lacks com.apple.developer.hid.virtual.device): input stays on CGEvents")
            return nil
        }
        await pointer.activate(delegate: Delegate())
        await keyboard.activate(delegate: Delegate())
        guard let pointerDevice = pointer.hidDevice, let keyboardDevice = keyboard.hidDevice else {
            log.error("virtual HID devices have no IOHIDUserDevice: input stays on CGEvents")
            return nil
        }
        let started = ContinuousClock.now
        guard let senders = await eventServices(of: [pointer.deviceReference.deviceID, keyboard.deviceReference.deviceID]) else {
            log.error("virtual HID devices never got an event service: input stays on CGEvents")
            return nil
        }
        let input = VirtualHIDInput(pointer: pointer, keyboard: keyboard, pointerDevice: pointerDevice,
                                    keyboardDevice: keyboardDevice, senderIDs: senders)
        liveSenders.withLock { $0.formUnion(senders) }
        log.info("virtual HID pointer and keyboard ready after \(Self.milliseconds(since: started)) ms (senders \(senders.map { "0x" + String($0, radix: 16) }.sorted().joined(separator: ","), privacy: .public))")
        return input
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Int64 {
        let elapsed = (ContinuousClock.now - start).components
        return elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
    }

    // MARK: Reports

    /// Sets which buttons are down, without moving the pointer.
    @discardableResult
    func setButtons(_ mask: UInt8) -> Bool {
        buttons = mask & 0x1F
        return send([0x01, buttons, 0, 0, 0, 0], to: pointerDevice)
    }

    /// Sets the keyboard's modifier byte and held keys (at most six; more are dropped, as a
    /// six-key-rollover keyboard does).
    @discardableResult
    func setKeyboard(modifiers: UInt8, keys: [UInt8]) -> Bool {
        self.modifiers = modifiers
        self.keys = Array(keys.prefix(6))
        let padded = self.keys + [UInt8](repeating: 0, count: 6 - self.keys.count)
        return send([0x01, modifiers, 0] + padded, to: keyboardDevice)
    }

    /// Lets go of every button and key.
    func releaseAll() {
        if buttons != 0 { setButtons(0) }
        if modifiers != 0 || !keys.isEmpty { setKeyboard(modifiers: 0, keys: []) }
    }

    private func send(_ report: [UInt8], to device: IOHIDUserDevice) -> Bool {
        let result = report.withUnsafeBufferPointer {
            IOHIDUserDeviceHandleReportWithTimeStamp(device, mach_absolute_time(), $0.baseAddress!, $0.count)
        }
        if result != kIOReturnSuccess { Self.log.error("virtual HID report refused: 0x\(String(UInt32(bitPattern: result), radix: 16), privacy: .public)") }
        return result == kIOReturnSuccess
    }

    // MARK: The curtain

    /// Senders of every live session's devices (the curtain lets their events through).
    private static let liveSenders = OSAllocatedUnfairLock(initialState: Set<UInt64>())

    /// Another of Casement's devices (a session's touchscreen) joins or leaves the senders the
    /// curtain lets through.
    static func register(senders: Set<UInt64>) { liveSenders.withLock { $0.formUnion(senders) } }
    static func unregister(senders: Set<UInt64>) { liveSenders.withLock { $0.subtract(senders) } }

    /// The CGEvent field holding the registry ID of the service that produced a hardware event
    /// (undocumented; measured on macOS 27.2: the event service under each virtual device, the
    /// same ID `hidutil list` shows).
    static let senderField = CGEventField(rawValue: 87)!

    /// Whether `senderID` is one of Casement's virtual devices.
    static func isCasementDevice(senderID: UInt64) -> Bool {
        senderID != 0 && liveSenders.withLock { $0.contains(senderID) }
    }

    /// Waits (up to 5 s) until macOS has made an event service for each device and the event
    /// system has opened it: reports sent before then are dropped without an error (measured:
    /// clicks 0.6 s after creation never arrived). Returns the services' registry IDs, the
    /// "sender" of every event they produce, or nil if they never came.
    static func eventServices(of deviceIDs: [UInt64]) async -> Set<UInt64>? {
        for _ in 0 ..< 200 {
            let services = deviceIDs.map { openEventService(under: $0) }
            if services.allSatisfy({ $0 != nil }) { return Set(services.compactMap { $0 }) }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return nil
    }

    /// The registry ID of the event service under `id` once something has opened it.
    private static func openEventService(under id: UInt64) -> UInt64? {
        let device = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(id))
        guard device != 0 else { return nil }
        defer { IOObjectRelease(device) }
        var iterator: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(device, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var service: UInt64?
        var opened = false
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            if IOObjectConformsTo(entry, "IOHIDEventService") != 0 {
                var entryID: UInt64 = 0
                if IORegistryEntryGetRegistryEntryID(entry, &entryID) == KERN_SUCCESS { service = entryID }
            } else if service != nil, IOObjectConformsTo(entry, "IOHIDEventServiceUserClient") != 0 {
                opened = true
            }
        }
        return opened ? service : nil
    }

    // MARK: Devices

    /// Answers the system's report requests: the keyboard's LED (Caps Lock) output reports are
    /// taken and ignored, which a real keyboard without lights does too. Throwing here can stall
    /// the device.
    private struct Delegate: HIDVirtualDeviceDelegate {
        func hidVirtualDevice(_ device: HIDVirtualDevice, receivedSetReportRequestOfType type: HIDReportType, id: HIDReportID?,
                              data: Data) async throws {}
        func hidVirtualDevice(_ device: HIDVirtualDevice, receivedGetReportRequestOfType type: HIDReportType, id: HIDReportID?,
                              maxSize: Int) async throws -> Data { Data() }
    }

    private static let pointerProperties = HIDVirtualDevice.Properties(
        descriptor: Data(pointerDescriptor), vendorID: vendorID, productID: pointerProductID, transport: .virtual,
        product: "Casement Pointer", manufacturer: "Casement", uniqueID: "casement-virtual-pointer-\(UUID().uuidString)")

    /// A US (ANSI) keyboard, so macOS knows its layout and never opens Keyboard Setup Assistant.
    private static let keyboardProperties = HIDVirtualDevice.Properties(
        descriptor: Data(keyboardDescriptor), vendorID: vendorID, productID: keyboardProductID, transport: .virtual,
        product: "Casement Keyboard", manufacturer: "Casement", uniqueID: "casement-virtual-keyboard-\(UUID().uuidString)",
        localizationCode: .unitedStates, extraProperties: ["StandardType": NSNumber(value: 0)])

    /// Report 1: five buttons (left, right, middle, back, forward), then X and Y as 16-bit
    /// relative deltas. 6 bytes with the report ID.
    static let pointerDescriptor: [UInt8] = [
        0x05, 0x01,              // Usage Page (Generic Desktop)
        0x09, 0x02,              // Usage (Mouse)
        0xA1, 0x01,              // Collection (Application)
        0x85, 0x01,              //   Report ID 1
        0x09, 0x01,              //   Usage (Pointer)
        0xA1, 0x00,              //   Collection (Physical)
        0x05, 0x09,              //     Usage Page (Button)
        0x19, 0x01, 0x29, 0x05,  //     Buttons 1…5
        0x15, 0x00, 0x25, 0x01,  //     Logical 0…1
        0x95, 0x05, 0x75, 0x01,  //     5 × 1 bit
        0x81, 0x02,              //     Input (Data, Var, Abs)
        0x95, 0x01, 0x75, 0x03,  //     3 bits padding
        0x81, 0x03,              //     Input (Const)
        0x05, 0x01,              //     Usage Page (Generic Desktop)
        0x09, 0x30, 0x09, 0x31,  //     X, Y
        0x16, 0x01, 0x80,        //     Logical min −32767
        0x26, 0xFF, 0x7F,        //     Logical max 32767
        0x75, 0x10, 0x95, 0x02,  //     2 × 16 bits
        0x81, 0x06,              //     Input (Data, Var, Rel)
        0xC0,                    //   End Collection
        0xC0,                    // End Collection
    ]

    /// Report 1: the modifier byte (HID 0xE0…0xE7), a reserved byte and six keys; an LED output
    /// report so Caps Lock behaves. 9 bytes with the report ID.
    static let keyboardDescriptor: [UInt8] = [
        0x05, 0x01,              // Usage Page (Generic Desktop)
        0x09, 0x06,              // Usage (Keyboard)
        0xA1, 0x01,              // Collection (Application)
        0x85, 0x01,              //   Report ID 1
        0x05, 0x07,              //   Usage Page (Keyboard)
        0x19, 0xE0, 0x29, 0xE7,  //   Left Control … Right GUI
        0x15, 0x00, 0x25, 0x01,  //   Logical 0…1
        0x75, 0x01, 0x95, 0x08,  //   8 × 1 bit
        0x81, 0x02,              //   Input (Data, Var, Abs)
        0x95, 0x01, 0x75, 0x08,  //   reserved byte
        0x81, 0x03,              //   Input (Const)
        0x95, 0x05, 0x75, 0x01,  //   5 LEDs
        0x05, 0x08,              //   Usage Page (LEDs)
        0x19, 0x01, 0x29, 0x05,  //   Num Lock … Kana
        0x91, 0x02,              //   Output (Data, Var, Abs)
        0x95, 0x01, 0x75, 0x03,  //   3 bits padding
        0x91, 0x03,              //   Output (Const)
        0x95, 0x06, 0x75, 0x08,  //   6 × 8 bits
        0x15, 0x00, 0x26, 0xFF, 0x00, // Logical 0…255
        0x05, 0x07,              //   Usage Page (Keyboard)
        0x19, 0x00, 0x29, 0xFF,  //   Usages 0…255
        0x81, 0x00,              //   Input (Data, Array)
        0xC0,                    // End Collection
    ]
}

/// Which road input takes: the virtual devices when they can be made (the default), or
/// CGEvents only. DEBUG `--input-path hid|cgevent` picks one for a test.
nonisolated enum InputPathChoice: Equatable, Sendable {
    case automatic, hid, cgEvent

    static var current: InputPathChoice {
        #if DEBUG
        switch HostOptions.shared.inputPath {
        case "hid": .hid
        case "cgevent": .cgEvent
        default: .automatic
        }
        #else
        .automatic
        #endif
    }
}
