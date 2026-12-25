import CoreAudio
import Foundation
import os
import Synchronization
import VantageCore

/// Watches Casement Microphone while a device that can use Live Mic is connected: whether an app on
/// this Mac is recording from it (`LiveMicStatus.hostListening`), and, when the person turned on
/// Switch Default Input While Connected, makes it the Mac's default input for as long.
///
/// Everything runs on one serial queue, off the main actor and the sessions: CoreAudio calls can
/// block while `coreaudiod` restarts.
nonisolated final class VirtualMicMonitor: @unchecked Sendable {
    private static let log = Log(.audio)
    /// An app that reopens its input (a device change, joining a call) stops for a moment first.
    private static let stopGrace: DispatchTimeInterval = .milliseconds(500)

    private let queue = DispatchQueue(label: "vantage.livemic.monitor", qos: .userInitiated)
    private let listening = Mutex(false)

    /// Whether a device that can use Live Mic is connected. Read on the queue.
    private let hasSessions: @Sendable () -> Bool
    /// The status every connected device should hear changed. Called on the queue.
    private let onChange: @Sendable () -> Void

    // Confined to `queue`.
    private let defaultInput = DefaultInputSwitch(inputs: .system, defaults: .standard)
    private var watchesDevices = false
    private var watchedDevice: AudioObjectID = kAudioObjectUnknown
    private var wasReady: Bool?
    /// The driver is being removed, or the host is quitting.
    private var isHeld = false

    init(hasSessions: @escaping @Sendable () -> Bool, onChange: @escaping @Sendable () -> Void) {
        self.hasSessions = hasSessions
        self.onChange = onChange
    }

    /// An app on this Mac is recording from Casement Microphone. Casement Host's own writing to the
    /// hidden feed device doesn't count.
    var isListening: Bool { listening.withLock { $0 } }

    /// A session came. Returns once `isListening` is right, so the first status can carry it.
    func sessionJoined() {
        queue.sync {
            watchDevices()
            watchInput()
            if Self.isRunning(watchedDevice) { setListening(true) }
        }
        queue.async { [self] in refresh() }
    }

    func sessionLeft() { queue.async { [self] in refresh() } }

    /// Switch Default Input While Connected was turned on or off.
    func settingChanged() { queue.async { [self] in refresh() } }

    /// At launch: a host that crashed or was killed mid-session left Casement Microphone as the
    /// default input.
    func recoverAfterLaunch() {
        queue.async { [self] in
            if !hasSessions() { defaultInput.restore() }
        }
    }

    /// Before the driver goes: gives the input back and leaves it alone until `resume()`.
    func hold() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                isHeld = true
                defaultInput.restore()
                continuation.resume()
            }
        }
    }

    func resume() {
        queue.async { [self] in
            isHeld = false
            refresh()
        }
    }

    /// The host is quitting. Waits a moment at most, so a stuck `coreaudiod` can't hold up a restart.
    func hostWillQuit() {
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in
            isHeld = true
            defaultInput.restore()
            done.signal()
        }
        _ = done.wait(timeout: .now() + 2)
    }

    // MARK: On the queue

    private func refresh() {
        let connected = hasSessions()
        let ready = connected && VirtualMicManager.inspect().isReady
        if connected {
            watchInput()
            inputChanged()
            if let wasReady, wasReady != ready { onChange() } // installed, updated or removed meanwhile
        } else {
            listening.withLock { $0 = false } // read again for the next session
        }
        wasReady = connected ? ready : nil
        guard !isHeld else { return }
        defaultInput.refresh(connected: connected, ready: ready)
    }

    private func inputChanged() {
        if Self.isRunning(watchedDevice) {
            setListening(true)
        } else if isListening {
            queue.asyncAfter(deadline: .now() + Self.stopGrace) { [self] in
                if !Self.isRunning(watchedDevice) { setListening(false) }
            }
        }
    }

    private func setListening(_ value: Bool) {
        let changed = listening.withLock { old in
            defer { old = value }
            return old != value
        }
        guard changed else { return }
        Self.log.info("Casement Microphone \(value ? "in use by" : "no longer in use by", privacy: .public) an app on this Mac")
        onChange()
    }

    /// Listeners stay for the life of the app: taking a block listener away needs the very block
    /// that was added, which Swift doesn't keep. With no session they find nothing to do.
    private func watchDevices() {
        guard !watchesDevices else { return }
        watchesDevices = true
        let system = AudioObjectID(kAudioObjectSystemObject)
        Self.listen(to: kAudioHardwarePropertyDevices, on: system, queue: queue) { [weak self] in self?.refresh() }
        Self.listen(to: kAudioHardwarePropertyServiceRestarted, on: system, queue: queue) { [weak self] in
            self?.watchedDevice = kAudioObjectUnknown // its listener went with the old service
            self?.defaultInput.casementWentAway()
            self?.refresh()
        }
    }

    private func watchInput() {
        let device = VirtualMicManager.inputDeviceID()
        guard device != watchedDevice else { return }
        watchedDevice = device
        guard device != kAudioObjectUnknown else { return }
        Self.listen(to: kAudioDevicePropertyDeviceIsRunningSomewhere, on: device, queue: queue) { [weak self] in self?.inputChanged() }
    }

    private static func listen(to selector: AudioObjectPropertySelector, on object: AudioObjectID, queue: DispatchQueue,
                               _ changed: @escaping () -> Void) {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectAddPropertyListenerBlock(object, &address, queue) { _, _ in changed() }
        if status != noErr { log.error("couldn't watch audio property \(selector, privacy: .public): \(status, privacy: .public)") }
    }

    private static func isRunning(_ device: AudioObjectID) -> Bool {
        guard device != kAudioObjectUnknown else { return false }
        return AudioInputs.value(of: kAudioDevicePropertyDeviceIsRunningSomewhere, on: device, default: UInt32(0)) != 0
    }
}

/// Makes Casement Microphone the default input and gives the previous one back. The previous
/// input's UID is saved, so a host that crashes puts it right when it next opens.
///
/// It switches once per connection: an input the person picks meanwhile stays, and is then left
/// alone at the end too.
nonisolated final class DefaultInputSwitch {
    static let previousInputKey = "liveMic.previousDefaultInputUID"

    private static let log = Log(.audio)
    private let inputs: AudioInputs
    private let defaults: UserDefaults
    private var hasSwitched = false

    init(inputs: AudioInputs, defaults: UserDefaults) {
        self.inputs = inputs
        self.defaults = defaults
    }

    func refresh(connected: Bool, ready: Bool) {
        let wanted = connected && defaults.bool(forKey: VirtualMicManager.autoSwitchDefaultInputKey)
        if !wanted {
            restore()
        } else if ready {
            switchToCasement()
        } else {
            casementWentAway()
        }
    }

    private func switchToCasement() {
        guard !hasSwitched else { return }
        let casement = VirtualMicManager.inputDeviceUID
        let current = inputs.defaultInput()
        if current == casement { // the person's own choice, or ours from before
            hasSwitched = true
            return
        }
        // One saved already: the driver went away and came back, and macOS chose in between.
        if defaults.string(forKey: Self.previousInputKey) == nil {
            guard let current else { return }
            defaults.set(current, forKey: Self.previousInputKey)
        }
        if inputs.setDefaultInput(casement) {
            hasSwitched = true
            Self.log.info("default input switched to Casement Microphone")
        } else {
            defaults.removeObject(forKey: Self.previousInputKey)
            Self.log.error("couldn't make Casement Microphone the default input")
        }
    }

    /// The device is gone for now (Core Audio restarting, an update): switch again once it's back.
    func casementWentAway() { hasSwitched = false }

    func restore() {
        hasSwitched = false
        guard let previous = defaults.string(forKey: Self.previousInputKey) else { return }
        guard inputs.defaultInput() == VirtualMicManager.inputDeviceUID else {
            defaults.removeObject(forKey: Self.previousInputKey) // the person, or macOS, picked another
            return
        }
        // The previous one may have been unplugged; a silent Casement Microphone is worse than
        // the Mac's own. With neither, it stays saved for the next try.
        if inputs.setDefaultInput(previous) {
            Self.log.info("default input restored")
        } else if let builtIn = inputs.builtInInput(), inputs.setDefaultInput(builtIn) {
            Self.log.info("default input's previous device is gone; using the built-in microphone")
        } else {
            Self.log.error("couldn't restore the default input")
            return
        }
        defaults.removeObject(forKey: Self.previousInputKey)
    }
}

/// The Mac's input devices by UID, as `DefaultInputSwitch` needs them.
nonisolated struct AudioInputs: Sendable {
    var defaultInput: @Sendable () -> String?
    /// False when there's no such device or CoreAudio refused.
    var setDefaultInput: @Sendable (String) -> Bool
    var builtInInput: @Sendable () -> String?

    static let system = AudioInputs(
        defaultInput: {
            uid(of: value(of: kAudioHardwarePropertyDefaultInputDevice, on: AudioObjectID(kAudioObjectSystemObject),
                          default: kAudioObjectUnknown))
        },
        setDefaultInput: { uid in
            var device = VirtualMicManager.translateUIDToDevice(uid)
            guard device != kAudioObjectUnknown else { return false }
            var address = address(kAudioHardwarePropertyDefaultInputDevice)
            return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                              UInt32(MemoryLayout<AudioObjectID>.size), &device) == noErr
        },
        builtInInput: {
            devices().first {
                value(of: kAudioDevicePropertyTransportType, on: $0, default: UInt32(0)) == kAudioDeviceTransportTypeBuiltIn && hasInput($0)
            }.flatMap(uid(of:))
        })

    static func value<Value: BitwiseCopyable>(of selector: AudioObjectPropertySelector, on object: AudioObjectID, default fallback: Value) -> Value {
        var address = address(selector)
        var value = fallback
        var size = UInt32(MemoryLayout<Value>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : fallback
    }

    private static func address(_ selector: AudioObjectPropertySelector,
                                scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func uid(of device: AudioObjectID) -> String? {
        guard device != kAudioObjectUnknown else { return nil }
        var address = address(kAudioDevicePropertyDeviceUID)
        var uid: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid) == noErr else { return nil }
        return uid?.takeRetainedValue() as String?
    }

    private static func devices() -> [AudioObjectID] {
        var address = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
        var devices = [AudioObjectID](repeating: kAudioObjectUnknown, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &devices) == noErr else { return [] }
        return Array(devices.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    private static func hasInput(_ device: AudioObjectID) -> Bool {
        var address = address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr && size > 0
    }
}
