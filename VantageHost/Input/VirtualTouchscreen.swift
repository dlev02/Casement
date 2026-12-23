import ColorSync
import CoreGraphics
import CoreHID
import Foundation
import IOKit
import IOKit.hid
import VantageCore

/// One session's touchscreen: a CoreHID digitizer tied to the streamed display (`displayUUID`), so
/// a device's fingers reach the Mac as real touches and macOS 27's own touch handling applies
/// (title bar drags, edge resizing, touch scrolling, pinch). The pointer never moves.
/// docs/research/virtual-hid.md ("Touches delivered") has what was measured.
///
/// The display it belongs to is fixed when it's made, so a session makes a new one when it
/// streams another display. Lives on `InputInjector`'s queue. Every finger it holds is let go
/// (as cancelled, so it never counts as a tap) by `liftAll`, and the kernel removes the device,
/// with anything still down, the moment this is released.
nonisolated final class VirtualTouchscreen: @unchecked Sendable {
    private static let log = Log(.input)

    static let productID: UInt32 = 0x0001
    /// Contacts in one report (the descriptor's); fingers beyond them are left out.
    static let maxContacts = 5

    let displayID: CGDirectDisplayID
    private let device: HIDVirtualDevice
    private let hidDevice: IOHIDUserDevice
    private let senderID: UInt64
    /// Fingers down, by the device's contact id, at their last point (display points).
    private var down: [UInt8: CGPoint] = [:]
    private var timestampMapper = TouchTimestampMapper()
    private let reportPlanner = TouchReportPlanner(maxContacts: VirtualTouchscreen.maxContacts)
    private var reportErrorSuppressor = LogRepeatSuppressor()

    var hasContacts: Bool { !down.isEmpty }

    private init(displayID: CGDirectDisplayID, device: HIDVirtualDevice, hidDevice: IOHIDUserDevice, senderID: UInt64) {
        self.displayID = displayID
        self.device = device
        self.hidDevice = hidDevice
        self.senderID = senderID
    }

    deinit {
        if !down.isEmpty {
            Self.log.warning("touchscreen torn down with \(down.count, privacy: .public) active contact(s)")
        }
        VirtualHIDInput.unregister(senders: [senderID])
    }

    // MARK: Making one

    /// Whether this Mac can have one: macOS 27 (the first to treat a digitizer as a touchscreen)
    /// and a build signed with the virtual HID entitlement. Asked once; the probe is never
    /// activated, so no touchscreen shows up on the Mac.
    static let isAvailable: Bool = {
        guard #available(macOS 27, *) else { return false }
        let probe = HIDVirtualDevice(properties: properties(displayUUID: nil))
        log.info("touchscreen: \(probe == nil ? "unavailable (the build lacks com.apple.developer.hid.virtual.device)" : "available", privacy: .public)")
        return probe != nil
    }()

    /// A touchscreen on `displayID`, once macOS has opened its event service (reports sent
    /// before then are dropped); nil when it can't be made.
    static func make(displayID: CGDirectDisplayID) async -> VirtualTouchscreen? {
        guard isAvailable else { return nil }
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue(),
              let uuidString = CFUUIDCreateString(nil, uuid) as String? else {
            log.error("touchscreen: display \(displayID) has no UUID")
            return nil
        }
        guard let device = HIDVirtualDevice(properties: properties(displayUUID: uuidString)) else {
            log.error("touchscreen: macOS refused it")
            return nil
        }
        await device.activate(delegate: Delegate())
        guard let hidDevice = device.hidDevice,
              let senders = await VirtualHIDInput.eventServices(of: [device.deviceReference.deviceID]), let sender = senders.first else {
            log.error("touchscreen for display \(displayID) never got an event service")
            return nil
        }
        VirtualHIDInput.register(senders: senders)
        log.info("touchscreen ready for display \(displayID) (sender 0x\(String(sender, radix: 16), privacy: .public))")
        return VirtualTouchscreen(displayID: displayID, device: device, hidDevice: hidDevice, senderID: sender)
    }

    /// The string form of the display's UUID is what WindowServer reads (a CFUUID works but
    /// BackBoard can't log it); without one macOS treats the device as no digitizer at all.
    private static func properties(displayUUID: String?) -> HIDVirtualDevice.Properties {
        HIDVirtualDevice.Properties(
            descriptor: Data(descriptor), vendorID: VirtualHIDInput.vendorID, productID: productID, transport: .virtual,
            product: "Casement Touch", manufacturer: "Casement", uniqueID: "casement-virtual-touch-\(UUID().uuidString)",
            extraProperties: displayUUID.map { ["displayUUID": $0 as NSString] })
    }

    // MARK: Reports

    /// Applies a device's touch event: fingers down or moving are listed touching, a lifted one
    /// is listed once with its tip clear (never just left out, or macOS keeps it down), and a
    /// cancelled one also with its confidence clear. A finger the event no longer mentions is
    /// lifted the same way. Duplicate IDs are ignored, `.move` on unknown IDs is ignored, terminal
    /// lifts are emitted first when splitting past `maxContacts`, and contact state is only
    /// committed after the HID report succeeds. Points are in display points of a display `size` big.
    func apply(_ event: TouchEvent, size: CGSize) {
        let reports = reportPlanner.plan(event: event, down: down)
        guard !reports.isEmpty else { return }
        let now = mach_absolute_time()
        var timestamp = timestampMapper.map(timing: event.timing, now: now)
        for (index, planned) in reports.enumerated() {
            if index > 0 {
                timestamp = timestampMapper.nextFollowUpTimestamp(fallbackNow: now)
            }
            let normalized = planned.contacts.map { contact in
                ReportContact(id: contact.id,
                              x: contact.point.x / max(size.width, 1),
                              y: contact.point.y / max(size.height, 1),
                              touching: contact.touching,
                              confident: contact.confident)
            }
            guard send(Self.report(normalized), timestamp: timestamp) else {
                // Do not commit state transitions for a refused report; abort follow-ups so
                // host contact tracking stays aligned with what macOS accepted.
                return
            }
            for id in planned.removedIDs { down.removeValue(forKey: id) }
            for (id, point) in planned.upserted { down[id] = point }
        }
    }

    /// Lets go of every finger, as cancelled.
    func liftAll(size: CGSize) {
        guard !down.isEmpty else { return }
        let activeCount = down.count
        let listed = down.map { Contact(id: $0.key, point: $0.value, touching: false, confident: false) }
        let timestamp = timestampMapper.map(timing: nil, now: mach_absolute_time())
        let sent = send(Self.report(listed.prefix(Self.maxContacts).map { $0.normalized(in: size) }), timestamp: timestamp)
        if sent {
            down.removeAll()
        } else {
            Self.log.warning("touchscreen cancel failed with \(activeCount, privacy: .public) active contact(s)")
        }
    }

    @discardableResult
    private func send(_ report: [UInt8], timestamp: UInt64) -> Bool {
        let result = report.withUnsafeBufferPointer {
            IOHIDUserDeviceHandleReportWithTimeStamp(hidDevice, timestamp, $0.baseAddress!, $0.count)
        }
        if result != kIOReturnSuccess {
            let code = "0x\(String(UInt32(bitPattern: result), radix: 16))"
            let decision = reportErrorSuppressor.recordFailure(reason: code)
            if decision.shouldLog {
                if decision.suppressedCount > 0 {
                    Self.log.error("touch report refused: \(code, privacy: .public) (suppressed \(decision.suppressedCount, privacy: .public))")
                } else {
                    Self.log.error("touch report refused: \(code, privacy: .public)")
                }
            }
            return false
        }
        if let recovery = reportErrorSuppressor.recordRecovery() {
            Self.log.info("touch reports accepted again (was \(recovery.reason, privacy: .public), suppressed \(recovery.suppressedCount, privacy: .public))")
        }
        return true
    }

    private struct Contact {
        let id: UInt8
        let point: CGPoint
        let touching: Bool
        let confident: Bool

        func normalized(in size: CGSize) -> ReportContact {
            ReportContact(id: id, x: point.x / max(size.width, 1), y: point.y / max(size.height, 1), touching: touching, confident: confident)
        }
    }

    /// A contact as the report carries it: x and y from 0 (left, top) to 1 (right, bottom).
    struct ReportContact {
        var id: UInt8
        var x: Double
        var y: Double
        var touching: Bool
        var confident: Bool
    }

    /// Report 1: five contacts (tip and confidence bits, contact id, X, Y in 0…32767), then how
    /// many are listed.
    static func report(_ contacts: [ReportContact]) -> [UInt8] {
        var bytes: [UInt8] = [0x01]
        for contact in contacts.prefix(maxContacts) {
            let x = UInt16((min(max(contact.x, 0), 1) * 32767).rounded())
            let y = UInt16((min(max(contact.y, 0), 1) * 32767).rounded())
            bytes += [(contact.touching ? 1 : 0) | (contact.confident ? 2 : 0), contact.id,
                      UInt8(x & 0xFF), UInt8(x >> 8), UInt8(y & 0xFF), UInt8(y >> 8)]
        }
        let count = min(contacts.count, maxContacts)
        bytes += [UInt8](repeating: 0, count: 6 * (maxContacts - count))
        bytes.append(UInt8(count))
        return bytes
    }

    /// Answers the system's report requests with nothing; a touchscreen has no output.
    private struct Delegate: HIDVirtualDeviceDelegate {
        func hidVirtualDevice(_ device: HIDVirtualDevice, receivedSetReportRequestOfType type: HIDReportType, id: HIDReportID?,
                              data: Data) async throws {}
        func hidVirtualDevice(_ device: HIDVirtualDevice, receivedGetReportRequestOfType type: HIDReportType, id: HIDReportID?,
                              maxSize: Int) async throws -> Data { Data() }
    }

    /// A touchscreen digitizer with five contacts (tip switch, confidence, contact ID 0…15, X and
    /// Y in 0…32767) and a contact count: report 1, 1 + 5 × 6 + 1 bytes. A contact lifted with
    /// its confidence clear was cancelled (a palm, in HID's terms), not lifted.
    static let descriptor: [UInt8] = {
        let finger: [UInt8] = [
            0x09, 0x22,                   //   Usage (Finger)
            0xA1, 0x02,                   //   Collection (Logical)
            0x09, 0x42,                   //     Usage (Tip Switch)
            0x15, 0x00, 0x25, 0x01,       //     Logical 0…1
            0x75, 0x01, 0x95, 0x01,       //     1 bit × 1
            0x81, 0x02,                   //     Input (Data, Var, Abs)
            0x09, 0x47,                   //     Usage (Confidence)
            0x81, 0x02,                   //     Input (Data, Var, Abs)
            0x75, 0x06, 0x95, 0x01,       //     6 bits padding
            0x81, 0x03,                   //     Input (Const)
            0x09, 0x51,                   //     Usage (Contact Identifier)
            0x25, 0x0F, 0x75, 0x08,       //     Logical 0…15, 8 bits
            0x81, 0x02,                   //     Input (Data, Var, Abs)
            0x05, 0x01,                   //     Usage Page (Generic Desktop)
            0x26, 0xFF, 0x7F,             //     Logical max 32767
            0x75, 0x10, 0x95, 0x01,       //     16 bits × 1
            0x09, 0x30, 0x81, 0x02,       //     Usage (X), Input
            0x09, 0x31, 0x81, 0x02,       //     Usage (Y), Input
            0x05, 0x0D,                   //     Usage Page (Digitizers)
            0xC0,                         //   End Collection
        ]
        var descriptor: [UInt8] = [
            0x05, 0x0D,                   // Usage Page (Digitizers)
            0x09, 0x04,                   // Usage (Touch Screen)
            0xA1, 0x01,                   // Collection (Application)
            0x85, 0x01,                   //   Report ID 1
        ]
        for _ in 0 ..< maxContacts { descriptor += finger }
        descriptor += [
            0x09, 0x54,                   //   Usage (Contact Count)
            0x25, 0x05, 0x75, 0x08, 0x95, 0x01,
            0x81, 0x02,                   //   Input (Data, Var, Abs)
            0xC0,                         // End Collection
        ]
        return descriptor
    }()
}
