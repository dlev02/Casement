import CoreGraphics
import Darwin
import Foundation
import ObjectiveC
import VantageCore
import os

// CoreGraphics' private virtual display classes (`docs/research/virtual-display.md` §2), reached
// through `@objc` protocols over classes found by name, so nothing links against them and a macOS
// that renames one leaves Casement Host without a virtual display rather than crashing it. Every
// selector is checked before it's sent (`NativeVirtualDisplay.isSupported`).

@objc private nonisolated protocol VirtualDisplayModeClass: NSObjectProtocol {
    init(width: UInt, height: UInt, refreshRate: Double)
}

@objc private nonisolated protocol VirtualDisplaySettingsObject: NSObjectProtocol {
    var modes: [AnyObject] { get set }
    var hiDPI: UInt32 { get set }
}

@objc private nonisolated protocol VirtualDisplayDescriptorObject: NSObjectProtocol {
    var name: String { get set }
    var maxPixelsWide: UInt32 { get set }
    var maxPixelsHigh: UInt32 { get set }
    var sizeInMillimeters: CGSize { get set }
    var serialNum: UInt32 { get set }
    var productID: UInt32 { get set }
    var vendorID: UInt32 { get set }
    func setDispatchQueue(_ queue: DispatchQueue)
    /// Sent only after checking the descriptor has it.
    var terminationHandler: (@convention(block) (AnyObject?, AnyObject?) -> Void)? { get set }
}

@objc private nonisolated protocol VirtualDisplayObject: NSObjectProtocol {
    init(descriptor: AnyObject)
    var displayID: UInt32 { get }
    func applySettings(_ settings: AnyObject) -> Bool
}

/// The private classes, if this macOS still has them with every selector Casement uses.
nonisolated enum NativeVirtualDisplay {
    static let displayName = "Casement Virtual"
    /// Not a registered vendor ("CS"); with the per-shape product number it gives macOS a
    /// display identity of Casement's own.
    static let vendorID: UInt32 = 0x4353
    static let serialNumber: UInt32 = 0x0001

    private static let classNames = (display: "CGVirtualDisplay", descriptor: "CGVirtualDisplayDescriptor",
                                     settings: "CGVirtualDisplaySettings", mode: "CGVirtualDisplayMode")

    /// The first thing missing, or nil when everything is there. Looks only at the Objective-C
    /// runtime, never at displays, so it's safe in any process.
    static let missing: String? = {
        let required: [(String, [String])] = [
            (classNames.display, ["initWithDescriptor:", "applySettings:", "displayID"]),
            (classNames.descriptor, ["init", "setName:", "setMaxPixelsWide:", "setMaxPixelsHigh:", "setSizeInMillimeters:",
                                     "setSerialNum:", "setProductID:", "setVendorID:", "setDispatchQueue:"]),
            (classNames.settings, ["init", "setModes:", "setHiDPI:"]),
            (classNames.mode, ["initWithWidth:height:refreshRate:"]),
        ]
        for (className, selectors) in required {
            guard let cls = NSClassFromString(className) else { return className }
            for selector in selectors where class_getInstanceMethod(cls, NSSelectorFromString(selector)) == nil {
                return "\(className) \(selector)"
            }
        }
        return nil
    }()

    static var isSupported: Bool { missing == nil }

    /// Creates the display and applies its modes. Returns the display object (it lives as long as
    /// that does) and its id, or the reason it failed. Only ever called in the helper process.
    fileprivate static func create(points: VirtualDisplayGeometry.Size, refreshHz: Int,
                                   onTerminated: @escaping @Sendable () -> Void) -> Result<(object: AnyObject, id: CGDirectDisplayID), CreationFailure> {
        guard isSupported,
              let descriptorClass = NSClassFromString(classNames.descriptor) as? NSObject.Type,
              let settingsClass = NSClassFromString(classNames.settings) as? NSObject.Type,
              let modeClass = NSClassFromString(classNames.mode),
              let displayClass = NSClassFromString(classNames.display) else { return .failure(.missingClasses) }
        let modes = VirtualDisplayGeometry.pixelModes(for: points)
        guard let top = modes.first else { return .failure(.noModes) }

        let descriptor = unsafeBitCast(descriptorClass.init(), to: VirtualDisplayDescriptorObject.self)
        descriptor.setDispatchQueue(DispatchQueue.main)
        descriptor.name = displayName
        descriptor.maxPixelsWide = UInt32(top.width)
        descriptor.maxPixelsHigh = UInt32(top.height)
        descriptor.sizeInMillimeters = VirtualDisplayGeometry.sizeInMillimeters(pixels: top)
        descriptor.serialNum = serialNumber
        descriptor.productID = VirtualDisplayGeometry.productID(pixels: top, refreshHz: refreshHz)
        descriptor.vendorID = vendorID
        if descriptor.responds(to: NSSelectorFromString("setTerminationHandler:")) {
            descriptor.terminationHandler = { _, _ in onTerminated() }
        }

        let modeFactory = unsafeBitCast(modeClass, to: VirtualDisplayModeClass.Type.self)
        let modeObjects: [AnyObject] = modes.map {
            modeFactory.init(width: UInt($0.width), height: UInt($0.height), refreshRate: Double(refreshHz))
        }
        let settings = unsafeBitCast(settingsClass.init(), to: VirtualDisplaySettingsObject.self)
        settings.modes = modeObjects
        settings.hiDPI = 1

        let displayFactory = unsafeBitCast(displayClass, to: VirtualDisplayObject.Type.self)
        let display = displayFactory.init(descriptor: descriptor)
        guard display.displayID != 0 else { return .failure(.zeroDisplayID(productID: descriptor.productID)) }
        guard display.applySettings(settings) else { return .failure(.applySettingsFailed(displayID: display.displayID)) }
        return .success((display, display.displayID))
    }

    fileprivate enum CreationFailure: Error, CustomStringConvertible {
        case missingClasses
        case noModes
        case zeroDisplayID(productID: UInt32)
        case applySettingsFailed(displayID: UInt32)

        var description: String {
            switch self {
            case .missingClasses: "virtual display classes unavailable"
            case .noModes: "no modes for requested size"
            case .zeroDisplayID(let productID): "CGVirtualDisplay returned displayID 0 (product \(productID))"
            case .applySettingsFailed(let displayID): "applySettings returned false for display \(displayID)"
            }
        }
    }
}

/// A second copy of Casement Host that owns one virtual display and nothing else, so the display
/// goes away whenever it does: on `SIGTERM` from the host, or when the host's end of its standard
/// input closes (the host quit or crashed). A display in its own process also dodges both macOS
/// 26/27 traps: a display whose mode was changed outlives its object until its process exits, and
/// a process that looked at displays before making one can't read that display's modes. This
/// process looks at no display before creating its own.
///
/// `--virtual-display-helper <points wide> <points high> <refresh Hz>`; prints the display id on
/// a line of its own once the display exists, or exits non-zero.
nonisolated enum VirtualDisplayHelper {
    static let flag = "--virtual-display-helper"

    /// Doesn't return when this process is the helper. Runs before anything else in the process.
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: flag) else { return }
        let log = Log(.virtualDisplay)
        guard index + 3 < args.count, let width = Int(args[index + 1]), let height = Int(args[index + 2]),
              let refresh = Int(args[index + 3]), width > 0, height > 0, refresh > 0 else {
            log.error("helper: bad arguments")
            exit(64)
        }
        if let missing = NativeVirtualDisplay.missing {
            log.error("helper: this macOS has no \(missing, privacy: .public)")
            exit(69)
        }
        let points = VirtualDisplayGeometry.Size(width: width, height: height)
        let started = ContinuousClock.now
        let created: (object: AnyObject, id: CGDirectDisplayID)
        switch NativeVirtualDisplay.create(points: points, refreshHz: refresh, onTerminated: {
            Log(.virtualDisplay).error("helper: macOS removed the virtual display")
            exit(3)
        }) {
        case .success(let value):
            created = value
        case .failure(let failure):
            log.error("helper: couldn't create a \(points.description, privacy: .public) virtual display: \(failure.description, privacy: .public)")
            FileHandle.standardError.write(Data("\(failure.description)\n".utf8))
            exit(70)
        }
        retained = created.object
        log.info("helper: display \(created.id) at \(points.description, privacy: .public) @\(refresh) Hz in \(ContinuousClock.now - started, privacy: .public)")
        FileHandle.standardOutput.write(Data("\(created.id)\n".utf8))

        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { exit(0) }
        term.resume()
        terminationSource = term
        // The host keeps the other end of standard input open for as long as it wants the display.
        Thread.detachNewThread {
            while let chunk = try? FileHandle.standardInput.read(upToCount: 64), !chunk.isEmpty {}
            exit(0)
        }
        dispatchMain()
    }

    nonisolated(unsafe) private static var retained: AnyObject?
    nonisolated(unsafe) private static var terminationSource: (any DispatchSourceSignal)?
}
