#if DEBUG
import AppKit
import CoreGraphics
import Foundation
import VantageCore
import os

/// DEBUG `--input-script <file>`: plays pointer and key steps through a real `InputInjector` (the
/// object a session drives) at launch, then releases everything and quits. A way to check either
/// input path (`--input-path`) against a test window with no device and no session. Point it
/// only at a window you opened for the test: the input is real.
///
/// One step per line, `#` starts a comment, coordinates are global points:
///
///     wait 500              # milliseconds (the virtual devices are ready ~10 ms after launch)
///     move 550 400
///     down left             # or right, middle, back, forward; `down left 2` sets the click count
///     up left
///     click left            # down and up
///     key 0x00 down         # a virtual key code (kVK_ANSI_A), down or up
///     press 0x08 command    # down and up with modifiers (command, shift, option, control)
///     type héllo            # Unicode text, as the software keyboard sends it
///     scroll -20            # a continuous scroll of that many points
nonisolated enum InputScript {
    private static let log = Logger(subsystem: "com.benjaminlevinson.vantage.host", category: "input")

    static func run(_ path: String) {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            log.error("input script: can't read \(path, privacy: .public)")
            exit(1)
        }
        let injector = InputInjector(displayFrame: CGDisplayBounds(CGMainDisplayID()))
        let origin = CGDisplayBounds(CGMainDisplayID()).origin
        Thread.detachNewThread {
            log.info("input script: starting, accessibility \(AXIsProcessTrusted() ? "granted" : "not granted", privacy: .public)")
            var point = CGPoint.zero
            for raw in text.split(whereSeparator: \.isNewline) {
                let line = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
                let words = line.split(separator: " ").map(String.init)
                guard let verb = words.first else { continue }
                let rest = Array(words.dropFirst())
                switch verb {
                case "wait":
                    usleep(UInt32((Double(rest.first ?? "0") ?? 0) * 1000))
                case "move":
                    point = CGPoint(x: Double(rest[0]) ?? 0, y: Double(rest[1]) ?? 0)
                    injector.handle(pointer(.move, .left, at: point, origin: origin))
                case "down", "up", "click":
                    let button = buttons[rest.first ?? "left"] ?? .left
                    let clicks = UInt8(rest.count > 1 ? rest[1] : "1") ?? 1
                    if verb != "up" { injector.handle(pointer(.down, button, at: point, origin: origin, clicks: clicks)) }
                    if verb != "down" { injector.handle(pointer(.up, button, at: point, origin: origin, clicks: clicks)) }
                case "key":
                    guard let code = UInt16(rest[0].replacingOccurrences(of: "0x", with: ""), radix: 16) else { continue }
                    injector.handle(KeyEvent(keyCode: code, isDown: rest.count < 2 || rest[1] == "down", modifiers: []))
                case "press":
                    guard let code = UInt16(rest[0].replacingOccurrences(of: "0x", with: ""), radix: 16) else { continue }
                    let modifiers = rest.dropFirst().reduce(into: KeyModifiers()) { $0.formUnion(modifierNames[$1] ?? []) }
                    injector.handle(KeyEvent(keyCode: code, isDown: true, modifiers: modifiers))
                    injector.handle(KeyEvent(keyCode: code, isDown: false, modifiers: modifiers))
                case "type":
                    injector.typeText(rest.joined(separator: " "))
                case "scroll":
                    let dy = Float(rest.first ?? "0") ?? 0
                    injector.handle(ScrollEvent(phase: .began, isContinuous: true, deltaX: 0, deltaY: dy, x: Float(point.x), y: Float(point.y)))
                    injector.handle(ScrollEvent(phase: .ended, isContinuous: true, deltaX: 0, deltaY: 0, x: Float(point.x), y: Float(point.y)))
                default:
                    log.error("input script: unknown step \(line, privacy: .public)")
                }
            }
            injector.releaseAll()
            usleep(300_000)
            log.info("input script: done")
            exit(0)
        }
    }

    private static func pointer(_ action: PointerAction, _ button: PointerButton, at point: CGPoint, origin: CGPoint, clicks: UInt8 = 1) -> PointerEvent {
        PointerEvent(action: action, button: button, x: Float(point.x - origin.x), y: Float(point.y - origin.y), clickCount: clicks, modifiers: [])
    }

    private static let buttons: [String: PointerButton] = ["left": .left, "right": .right, "middle": .middle, "back": .back, "forward": .forward]
    private static let modifierNames: [String: KeyModifiers] = ["command": .command, "shift": .shift, "option": .option, "control": .control]
}
#endif
