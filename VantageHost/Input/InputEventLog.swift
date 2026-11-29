#if DEBUG
import ApplicationServices
import CoreGraphics
import Foundation
import os

/// `--log-input-events` (DEBUG): listen-only taps that log the key, modifier and click events
/// reaching the HID level ("hidtap", what the curtain sees) and the session ("tap", what apps
/// get) — the host's own events, its virtual devices' and the Mac's real keyboard and mouse
/// alike — with their flags, source state and origin, so they can be compared (category
/// `input`). Keys typed on the Mac's own keyboard that produce text are logged without their key
/// code, so this never records what someone types. Needs the Accessibility grant the host has
/// (without it nothing starts, rather than asking on the Mac's screen).
nonisolated enum InputEventLog {
    private static let log = Logger(subsystem: "com.benjaminlevinson.vantage.host", category: "input")
    nonisolated(unsafe) private static var started = false

    static func startIfRequested() {
        guard HostOptions.shared.logInputEvents, !started else { return }
        started = true
        // A tap without the Accessibility grant would ask for Input Monitoring on the Mac's screen.
        guard AXIsProcessTrusted() else {
            log.error("tap: not started, the host doesn't have Accessibility")
            return
        }
        for location in [CGEventTapLocation.cghidEventTap, .cgSessionEventTap] { listen(at: location) }
    }

    /// The HID tap sees what the curtain's blocker sees; the session tap what apps get.
    private static func listen(at location: CGEventTapLocation) {
        let name = location == .cghidEventTap ? "hidtap" : "tap"
        let thread = Thread {
            let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp, .rightMouseDown,
                                        .rightMouseUp, .otherMouseDown, .otherMouseUp]
            let mask = types.reduce(0) { $0 | (1 << $1.rawValue) }
            let callback: CGEventTapCallBack = { _, type, event, info in
                InputEventLog.describe(type, event, tap: info == nil ? "tap" : "hidtap")
                return Unmanaged.passUnretained(event)
            }
            guard let tap = CGEvent.tapCreate(tap: location, place: .headInsertEventTap, options: .listenOnly,
                                              eventsOfInterest: CGEventMask(mask), callback: callback,
                                              userInfo: location == .cghidEventTap ? UnsafeMutableRawPointer(bitPattern: 1) : nil) else {
                log.error("\(name, privacy: .public): could not create the event tap")
                return
            }
            let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            log.info("\(name, privacy: .public): logging key and click events")
            CFRunLoopRun()
        }
        thread.name = "vantage.input-log.\(name)"
        thread.start()
    }

    private static func describe(_ type: CGEventType, _ event: CGEvent, tap: String) {
        let name = switch type {
        case .keyDown: "keyDown"
        case .keyUp: "keyUp"
        case .flagsChanged: "flagsChanged"
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: "mouseDown"
        case .leftMouseUp, .rightMouseUp, .otherMouseUp: "mouseUp"
        default: "type \(type.rawValue)"
        }
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        let pid = event.getIntegerValueField(.eventSourceUnixProcessID)
        let state = event.getIntegerValueField(.eventSourceStateID)
        let repeatFlag = event.getIntegerValueField(.keyboardEventAutorepeat)
        let sender = UInt64(bitPattern: event.getIntegerValueField(VirtualHIDInput.senderField))
        let fromCasement = VirtualHIDInput.isCasementDevice(senderID: sender)
        let origin = fromCasement ? "casement-hid" : pid == 0 ? "hardware" : "pid \(pid)"
        let isKey = type == .keyDown || type == .keyUp || type == .flagsChanged
        // The Mac's own keyboard: text keys without their code, so this never records typing.
        let keyText = !isKey ? "-" : pid == 0 && !fromCasement && !nonTextKeys.contains(key) ? "(text)" : "0x" + String(key, radix: 16)
        let location = event.location
        log.info("\(tap, privacy: .public) \(name, privacy: .public) key \(keyText, privacy: .public) at \(Int(location.x)),\(Int(location.y)) clicks \(event.getIntegerValueField(.mouseEventClickState)) flags 0x\(String(event.flags.rawValue, radix: 16), privacy: .public) from \(origin, privacy: .public) state \(state, privacy: .public) repeat \(repeatFlag, privacy: .public)")
    }

    /// Modifiers, arrows, function and navigation keys, Space, Escape, Return, Tab, Delete:
    /// the keys shortcuts are made of, safe to log from the Mac's own keyboard.
    private static let nonTextKeys: Set<Int64> = Set(0x36...0x3F).union(0x7B...0x7E)
        .union([0x31, 0x35, 0x24, 0x30, 0x33, 0x75, 0x73, 0x77, 0x74, 0x79, 0x72, 0x4C])
        .union([0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D, 0x67, 0x6F, 0x69, 0x6B, 0x71, 0x6A, 0x40, 0x4F, 0x50, 0x5A])
}
#endif
