#if DEBUG
import AppKit
import CoreHID
import Foundation
import IOKit
import IOKit.hid
import ScreenCaptureKit
import VantageCore

/// DEBUG `--touch-experiment`: does a virtual touchscreen give real touches on this Mac?
/// (docs/research/virtual-hid.md, "Native touch".) Needs a build signed with the virtual HID
/// entitlement (`scripts/sign-host-with-profile.sh`).
///
/// Nothing touches the desktop in use: the experiment makes its own virtual display (through
/// the helper process), puts one titled test window on it, ties a touchscreen to that display
/// only, and touches the window: a tap, a hold, a title bar drag, an edge drag, a hold on the
/// close button (with a picture of the display mid-hold, lifted away from the button), and a
/// one-finger swipe in the content. Everything the window receives is written to standard error
/// with the window's frame after each step. Then the display and touchscreen go away and the
/// process quits.
enum TouchExperiment {
    static let flag = "--touch-experiment"

    static func runIfAsked() {
        guard CommandLine.arguments.contains(flag) else { return }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            await run()
            exit(0)
        }
        app.run()
    }

    // MARK: Output

    private static func say(_ line: String) {
        FileHandle.standardError.write(Data("touch-experiment: \(line)\n".utf8))
    }

    // MARK: Steps

    private static var window: NSWindow?
    private static var screen: NSScreen?
    private static var touch: HIDVirtualDevice?
    private static var touchDevice: IOHIDUserDevice?
    private static var helper: Process?

    private static func run() async {
        guard let displayID = startDisplay() else { return say("no virtual display; stopping") }
        defer { helper?.terminate() }
        guard let screen = await waitForScreen(displayID) else { return say("display \(displayID) never became a screen") }
        self.screen = screen
        say("display \(displayID) is screen \(screen.frame) scale \(screen.backingScaleFactor)")
        if #available(macOS 27, *) { say("screen touchCapabilities before: raw \(screen.touchCapabilities.rawValue)") }

        NSEvent.addLocalMonitorForEvents(matching: .any) { event in
            let typeName = "\(event.type)"
            if event.type != .mouseMoved && event.type != .cursorUpdate && event.type != .appKitDefined {
                say("  event \(typeName) subtype \(event.subtype.rawValue) at \(event.locationInWindow) window \(event.window?.title ?? "-") touches \(event.allTouches().count)")
            }
            return event
        }

        // Made before the touchscreen, as every window is when a session starts.
        let window = makeWindow(on: screen)
        self.window = window
        say("window frame \(window.frame)")
        try? await Task.sleep(for: .milliseconds(500))
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue(),
              let uuidString = CFUUIDCreateString(nil, uuid) as String? else { return say("no display UUID") }
        let properties = HIDVirtualDevice.Properties(
            descriptor: Data(VirtualTouchscreen.descriptor), vendorID: 0xF0C5, productID: 0x0001, transport: .virtual,
            product: "Casement Touch", manufacturer: "Casement", uniqueID: "casement-touch-experiment-\(UUID().uuidString)",
            extraProperties: ["displayUUID": uuidString as NSString])
        guard let device = HIDVirtualDevice(properties: properties) else { return say("touchscreen refused: the build lacks the virtual HID entitlement") }
        await device.activate(delegate: Delegate())
        touch = device
        touchDevice = device.hidDevice
        guard await waitForEventService(device.deviceReference.deviceID) else { return say("touchscreen never got an opened event service") }
        say("touchscreen ready for display \(uuidString)")
        try? await Task.sleep(for: .milliseconds(500))
        if #available(macOS 27, *) { say("screen touchCapabilities after: raw \(screen.touchCapabilities.rawValue)") }

        let pointerBefore = NSEvent.mouseLocation
        let content = window.contentView!.convert(window.contentView!.bounds, to: nil)
        let contentOnScreen = window.convertToScreen(content)
        let center = CGPoint(x: contentOnScreen.midX, y: contentOnScreen.midY)

        // Part 1, at the normal window level: does anything in front take the touches?
        await step("normal level: tap in the content") {
            await down(center); try? await Task.sleep(for: .milliseconds(80)); await up(center)
        }
        reportCovering(center, label: "content centre")
        let titleBar = CGPoint(x: window.frame.midX, y: window.frame.maxY - 14)
        await step("normal level: title bar drag 120 right") {
            await drag(from: titleBar, by: CGVector(dx: 120, dy: 0), steps: 15, holdFirst: 0)
        }
        reportCovering(titleBar, label: "title bar")

        // Part 2, above everything: two fingers.
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.maximumWindow)) - 1)
        window.orderFrontRegardless()
        try? await Task.sleep(for: .milliseconds(300))
        let mid = CGPoint(x: window.frame.midX, y: window.frame.midY - 20)
        await step("two fingers: pinch open") {
            await twoFingers(from: (CGPoint(x: mid.x - 40, y: mid.y), CGPoint(x: mid.x + 40, y: mid.y)),
                             to: (CGPoint(x: mid.x - 140, y: mid.y), CGPoint(x: mid.x + 140, y: mid.y)))
        }
        await step("two fingers: rotate a quarter turn") {
            await twoFingers(from: (CGPoint(x: mid.x - 80, y: mid.y), CGPoint(x: mid.x + 80, y: mid.y)),
                             to: (CGPoint(x: mid.x, y: mid.y - 80), CGPoint(x: mid.x, y: mid.y + 80)))
        }
        await step("two fingers: pan up together") {
            await twoFingers(from: (CGPoint(x: mid.x - 40, y: mid.y - 60), CGPoint(x: mid.x + 40, y: mid.y - 60)),
                             to: (CGPoint(x: mid.x - 40, y: mid.y + 60), CGPoint(x: mid.x + 40, y: mid.y + 60)))
        }
        await step("two fingers down, lift the second alone, move the first, lift") {
            let a = CGPoint(x: mid.x - 60, y: mid.y), b = CGPoint(x: mid.x + 60, y: mid.y)
            send(multiReport([(0, a, true), (1, b, true)]))
            try? await Task.sleep(for: .milliseconds(150))
            send(multiReport([(0, a, true), (1, b, false)]))
            try? await Task.sleep(for: .milliseconds(100))
            for index in 1 ... 10 {
                send(multiReport([(0, CGPoint(x: a.x, y: a.y + Double(index) * 8), true)]))
                try? await Task.sleep(for: .milliseconds(16))
            }
            send(multiReport([(0, CGPoint(x: a.x, y: a.y + 80), false)]))
        }
        // Part 3: what the shipping touchscreen adds or meets.
        await step("tap lifted as cancelled (confidence clear): no click wanted") {
            await down(mid); try? await Task.sleep(for: .milliseconds(80)); send(report(mid, tip: false, confident: false))
        }
        await step("tap as before, for comparison: a click wanted") {
            await down(mid); try? await Task.sleep(for: .milliseconds(80)); await up(mid)
        }
        await step("hold 1.2 s still: does anything treat it as a secondary click") {
            await down(mid); try? await Task.sleep(for: .milliseconds(1200)); await up(mid)
        }
        // The curtain's kind of window (shielding level, passing the mouse through) over the test window.
        let shield = NSWindow(contentRect: window.frame.insetBy(dx: 40, dy: 40), styleMask: .borderless, backing: .buffered, defer: false)
        shield.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        shield.ignoresMouseEvents = true
        shield.isOpaque = false
        shield.backgroundColor = NSColor.black.withAlphaComponent(0.4)
        shield.orderFrontRegardless()
        try? await Task.sleep(for: .milliseconds(300))
        reportCovering(mid, label: "content centre, under a shielding-level window")
        await step("tap under a shielding-level window that passes the mouse through") {
            await down(mid); try? await Task.sleep(for: .milliseconds(80)); await up(mid)
        }
        await step("one-finger swipe under it") {
            await drag(from: mid, by: CGVector(dx: 0, dy: 80), steps: 10, holdFirst: 0)
        }
        shield.orderOut(nil)
        say("view saw \(TouchView.seen) recognizer or responder calls in all")
        say("pointer before \(pointerBefore), after \(NSEvent.mouseLocation)")
        say("done; window still open: \(window.isVisible)")
        touch = nil
        try? await Task.sleep(for: .milliseconds(300))
    }

    private static func step(_ name: String, _ body: () async -> Void) async {
        let before = window?.frame ?? .zero
        say("— \(name)")
        await body()
        try? await Task.sleep(for: .milliseconds(700))
        let after = window?.frame ?? .zero
        say("  window frame \(before) → \(after)\(before == after ? " (unchanged)" : "")")
    }

    // MARK: Touch reports

    /// Report 1 (`VirtualTouchscreen.report`) with one contact; `confident` false lifts it as
    /// cancelled.
    private static func report(_ point: CGPoint, tip: Bool, confident: Bool = true) -> [UInt8] {
        multiReport([(0, point, tip)], confident: confident)
    }

    /// Several contacts in one report: each (id, point, tip), at AppKit screen points. A lifted
    /// contact is still listed, with its tip clear, in the report that lifts it.
    private static func multiReport(_ contacts: [(UInt8, CGPoint, Bool)], confident: Bool = true) -> [UInt8] {
        guard let screen else { return [] }
        return VirtualTouchscreen.report(contacts.map { id, point, tip in
            VirtualTouchscreen.ReportContact(id: id, x: (point.x - screen.frame.minX) / screen.frame.width,
                                             y: (screen.frame.maxY - point.y) / screen.frame.height, touching: tip, confident: confident)
        })
    }

    private static func twoFingers(from start: (CGPoint, CGPoint), to end: (CGPoint, CGPoint)) async {
        send(multiReport([(0, start.0, true), (1, start.1, true)]))
        try? await Task.sleep(for: .milliseconds(40))
        let steps = 20
        for index in 1 ... steps {
            let t = Double(index) / Double(steps)
            func lerp(_ a: CGPoint, _ b: CGPoint) -> CGPoint { CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t) }
            send(multiReport([(0, lerp(start.0, end.0), true), (1, lerp(start.1, end.1), true)]))
            try? await Task.sleep(for: .milliseconds(16))
        }
        send(multiReport([(0, end.0, false), (1, end.1, false)]))
    }

    /// Windows above the test window that contain `point` (AppKit screen coordinates): whatever
    /// could be taking the touches there.
    private static func reportCovering(_ point: CGPoint, label: String) {
        guard let window else { return }
        let mainHeight = NSScreen.screens.first?.frame.maxY ?? 0
        let cgPoint = CGPoint(x: point.x, y: mainHeight - point.y)
        let list = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow], CGWindowID(window.windowNumber)) as? [[String: Any]] ?? []
        let covering = list.filter { info in
            guard let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return false }
            return rect.contains(cgPoint)
        }
        say("  above the test window at the \(label): \(covering.isEmpty ? "nothing" : "")")
        for info in covering {
            let bounds = info[kCGWindowBounds as String] as? [String: Any] ?? [:]
            say("    \(info[kCGWindowOwnerName as String] ?? "?") pid \(info[kCGWindowOwnerPID as String] ?? "?") name \"\(info[kCGWindowName as String] ?? "")\" layer \(info[kCGWindowLayer as String] ?? "?") alpha \(info[kCGWindowAlpha as String] ?? "?") bounds \(bounds)")
        }
    }

    private static func send(_ bytes: [UInt8]) {
        guard let touchDevice else { return }
        let result = bytes.withUnsafeBufferPointer {
            IOHIDUserDeviceHandleReportWithTimeStamp(touchDevice, mach_absolute_time(), $0.baseAddress!, $0.count)
        }
        if result != kIOReturnSuccess { say("report refused 0x\(String(UInt32(bitPattern: result), radix: 16))") }
    }

    private static func down(_ point: CGPoint) async { send(report(point, tip: true)) }
    private static func up(_ point: CGPoint) async { send(report(point, tip: false)) }

    private static func move(from start: CGPoint, to end: CGPoint, steps: Int) async {
        for index in 1 ... steps {
            let t = Double(index) / Double(steps)
            send(report(CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t), tip: true))
            try? await Task.sleep(for: .milliseconds(16))
        }
    }

    private static func drag(from start: CGPoint, by delta: CGVector, steps: Int, holdFirst: Int) async {
        let end = CGPoint(x: start.x + delta.dx, y: start.y + delta.dy)
        await down(start)
        try? await Task.sleep(for: .milliseconds(max(30, holdFirst)))
        await move(from: start, to: end, steps: steps)
        try? await Task.sleep(for: .milliseconds(60))
        await up(end)
    }

    // MARK: Setup

    private static func startDisplay() -> CGDirectDisplayID? {
        guard let executable = Bundle.main.executableURL else { return nil }
        let process = Process()
        process.executableURL = executable
        process.arguments = [VirtualDisplayHelper.flag, "1280", "800", "60"]
        let output = Pipe()
        process.standardOutput = output
        process.standardInput = Pipe() // kept open: the helper keeps its display while it is
        do { try process.run() } catch { say("helper didn't start: \(error)"); return nil }
        helper = process
        let data = output.fileHandleForReading.availableData // blocks until the helper's first line
        guard let line = String(data: data, encoding: .utf8)?.split(separator: "\n").first,
              let id = UInt32(line) else { return nil }
        return id
    }

    private static func waitForScreen(_ id: CGDirectDisplayID) async -> NSScreen? {
        for _ in 0 ..< 100 {
            if let screen = NSScreen.screens.first(where: {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
            }) { return screen }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }

    private static func makeWindow(on screen: NSScreen) -> NSWindow {
        let size = CGSize(width: 600, height: 400)
        let frame = CGRect(x: screen.frame.minX + 200, y: screen.frame.minY + 200, width: size.width, height: size.height)
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Touch Test"
        window.isReleasedWhenClosed = false
        let view = TouchView(frame: CGRect(origin: .zero, size: size))
        window.contentView = view
        window.setFrame(frame, display: true)
        window.orderFrontRegardless()
        NSApp.activate()
        window.makeKey()
        return window
    }

    private static func waitForEventService(_ id: UInt64) async -> Bool {
        for _ in 0 ..< 200 {
            let device = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(id))
            if device != 0 {
                defer { IOObjectRelease(device) }
                var iterator: io_iterator_t = 0
                if IORegistryEntryCreateIterator(device, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &iterator) == KERN_SUCCESS {
                    defer { IOObjectRelease(iterator) }
                    var opened = false
                    while case let entry = IOIteratorNext(iterator), entry != 0 {
                        if IOObjectConformsTo(entry, "IOHIDEventServiceUserClient") != 0 { opened = true }
                        IOObjectRelease(entry)
                    }
                    if opened { return true }
                }
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return false
    }

    private static func picture(_ displayID: CGDirectDisplayID, name: String) async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else { return say("picture: display not shareable") }
            let configuration = SCStreamConfiguration()
            configuration.width = display.width * 2
            configuration.height = display.height * 2
            let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: display, excludingWindows: []),
                                                                   configuration: configuration)
            let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("touch-experiment-\(name).png")
            let rep = NSBitmapImageRep(cgImage: image)
            try rep.representation(using: .png, properties: [:])?.write(to: url)
            say("picture: \(url.path)")
        } catch {
            say("picture failed: \(error.localizedDescription)")
        }
    }

    private struct Delegate: HIDVirtualDeviceDelegate {
        func hidVirtualDevice(_ device: HIDVirtualDevice, receivedSetReportRequestOfType type: HIDReportType, id: HIDReportID?,
                              data: Data) async throws {}
        func hidVirtualDevice(_ device: HIDVirtualDevice, receivedGetReportRequestOfType type: HIDReportType, id: HIDReportID?,
                              maxSize: Int) async throws -> Data { Data() }
    }
}

/// The test window's content: reports what its gesture recognizers and responder methods see.
private final class TouchView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.systemPurple.withAlphaComponent(0.3).cgColor
        let click = NSClickGestureRecognizer(target: self, action: #selector(clicked(_:)))
        let press = NSPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
        press.minimumPressDuration = 0.5
        let pan = NSPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        let magnify = NSMagnificationGestureRecognizer(target: self, action: #selector(magnified(_:)))
        let rotate = NSRotationGestureRecognizer(target: self, action: #selector(rotated(_:)))
        for recognizer in [click, press, pan, magnify, rotate] as [NSGestureRecognizer] {
            if #available(macOS 27, *) { recognizer.allowedTouchTypes = [.direct] }
            addGestureRecognizer(recognizer)
        }
    }

    required init?(coder: NSCoder) { nil }

    nonisolated(unsafe) static var seen = 0
    private func say(_ line: String) {
        Self.seen += 1
        FileHandle.standardError.write(Data("touch-experiment:   view \(line)\n".utf8))
    }
    @objc private func magnified(_ recognizer: NSMagnificationGestureRecognizer) {
        if recognizer.state == .began || recognizer.state == .ended { say("magnify recognizer \(recognizer.state.rawValue) magnification \(recognizer.magnification)") }
    }
    @objc private func rotated(_ recognizer: NSRotationGestureRecognizer) {
        if recognizer.state == .began || recognizer.state == .ended { say("rotate recognizer \(recognizer.state.rawValue) degrees \(recognizer.rotationInDegrees)") }
    }

    @objc private func clicked(_ recognizer: NSClickGestureRecognizer) { say("click recognizer \(recognizer.state.rawValue)") }
    @objc private func pressed(_ recognizer: NSPressGestureRecognizer) { say("press recognizer \(recognizer.state.rawValue)") }
    @objc private func panned(_ recognizer: NSPanGestureRecognizer) {
        if recognizer.state == .began || recognizer.state == .ended { say("pan recognizer \(recognizer.state.rawValue) translation \(recognizer.translation(in: self))") }
    }

    override func mouseDown(with event: NSEvent) { say("mouseDown") }
    override func mouseUp(with event: NSEvent) { say("mouseUp") }
    override func rightMouseDown(with event: NSEvent) { say("rightMouseDown") }
    override func scrollWheel(with event: NSEvent) { if event.phase == .began || event.phase == .ended { say("scrollWheel phase \(event.phase.rawValue)") } }
    override func touchesBegan(with event: NSEvent) { say("touchesBegan \(event.allTouches().count)") }
}
#endif
