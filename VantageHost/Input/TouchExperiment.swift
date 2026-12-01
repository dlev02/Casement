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
            descriptor: Data(VirtualHIDProbe.touchscreenDescriptor), vendorID: 0xF0C5, productID: 0x0001, transport: .virtual,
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

        await step("tap in the content") {
            await down(center); try? await Task.sleep(for: .milliseconds(80)); await up(center)
        }
        await step("hold 1.2 s in the content") {
            await down(center); try? await Task.sleep(for: .milliseconds(1200)); await up(center)
        }
        await step("one-finger swipe up in the content") {
            await drag(from: center, by: CGVector(dx: 0, dy: 150), steps: 15, holdFirst: 0)
        }
        let titleBar = CGPoint(x: window.frame.midX, y: window.frame.maxY - 14)
        await step("title bar drag 200 right, 100 down") {
            await drag(from: titleBar, by: CGVector(dx: 200, dy: -100), steps: 20, holdFirst: 0)
        }
        let edge = CGPoint(x: window.frame.maxX - 1, y: window.frame.midY)
        await step("right edge drag 150 right") {
            await drag(from: edge, by: CGVector(dx: 150, dy: 0), steps: 15, holdFirst: 0)
        }
        if let close = window.standardWindowButton(.closeButton) {
            let rect = window.convertToScreen(close.convert(close.bounds, to: nil))
            let point = CGPoint(x: rect.midX, y: rect.midY)
            await step("hold on the close button, picture, slide into the content, lift") {
                await down(point)
                try? await Task.sleep(for: .milliseconds(700))
                await picture(displayID, name: "close-button-held")
                let away = CGPoint(x: window.frame.midX, y: window.frame.midY)
                await move(from: point, to: away, steps: 12)
                await up(away)
            }
        }
        let middle = CGPoint(x: window.frame.midX, y: window.frame.midY)
        await step("tap in the content again") {
            await down(middle); try? await Task.sleep(for: .milliseconds(80)); await up(middle)
        }
        await step("hold 1.2 s in the content again") {
            await down(middle); try? await Task.sleep(for: .milliseconds(1200)); await up(middle)
        }
        if let zoom = window.standardWindowButton(.zoomButton) {
            let rect = window.convertToScreen(zoom.convert(zoom.bounds, to: nil))
            let point = CGPoint(x: rect.midX, y: rect.midY)
            await step("tap the green window button once, then a picture") {
                await down(point); try? await Task.sleep(for: .milliseconds(80)); await up(point)
                try? await Task.sleep(for: .milliseconds(400))
                await picture(displayID, name: "after-control-tap")
            }
        }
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

    /// Report 1: five contacts (tip, id, X, Y), then the contact count; one contact used.
    private static func report(_ point: CGPoint, tip: Bool) -> [UInt8] {
        guard let screen else { return [] }
        let x = (point.x - screen.frame.minX) / screen.frame.width
        let y = (screen.frame.maxY - point.y) / screen.frame.height
        let hx = UInt16(max(0, min(32767, (x * 32767).rounded())))
        let hy = UInt16(max(0, min(32767, (y * 32767).rounded())))
        var bytes: [UInt8] = [0x01, tip ? 1 : 0, 0, UInt8(hx & 0xFF), UInt8(hx >> 8), UInt8(hy & 0xFF), UInt8(hy >> 8)]
        bytes += [UInt8](repeating: 0, count: 6 * 4)
        bytes.append(1)
        return bytes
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
        // Above everything (Little Snitch's alerts included), so every touch lands on this window.
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.maximumWindow)) - 1)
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
        for recognizer in [click, press, pan] as [NSGestureRecognizer] {
            if #available(macOS 27, *) { recognizer.allowedTouchTypes = [.direct] }
            addGestureRecognizer(recognizer)
        }
    }

    required init?(coder: NSCoder) { nil }

    private func say(_ line: String) { FileHandle.standardError.write(Data("touch-experiment:   view \(line)\n".utf8)) }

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
