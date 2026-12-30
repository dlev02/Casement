import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import Synchronization
import VantageCore
import os

/// Captures a single display or independent window with ScreenCaptureKit and delivers `.complete` frames with a
/// dirty-area ratio so the pipeline can gate encoding and choose text/motion mode.
nonisolated final class ScreenCapture: NSObject, FrameSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    typealias Frame = CapturedFrame

    /// One-shot shareable content snapshot reused from `MacScreen.resolve` for the same connect
    /// attempt. Cleared as soon as `start` runs so restarts always enumerate freshly.
    struct InitialContent: @unchecked Sendable {
        let content: SCShareableContent
        let curtainWindowIDs: [CGWindowID]
    }

    private let log = Log(.capture)
    private let sampleQueue = DispatchQueue(label: "vantage.capture", qos: .userInteractive)
    private var stream: SCStream?
    /// Currently authorized `SCStream` instance for delegate/sample callbacks so a delayed error
    /// or frame from a discarded cached-snapshot attempt can never affect the retry stream.
    private var activeStreamToken: SCStream?
    private let displayID: CGDirectDisplayID
    private let displayRefresh: Double?
    /// Fixed at construction. A window stream never constructs a display filter, including
    /// during Curtain changes or when taking a still.
    private let window: SCWindow?
    private var initialContent: InitialContent?
    let pixelWidth: Int
    let pixelHeight: Int
    /// What a stream configuration carries that can change while it runs.
    private struct Settings: Equatable {
        var fps: Int
        var showsCursor: Bool
    }
    /// `updateFPS` and `updateShowsCursor` coalesce: what the stream has, what's wanted, and
    /// whether an update is applying it, all under `configLock`.
    private let configLock = NSLock()
    private var applied: Settings
    private var wanted: Settings
    private var updateRunning = false
    /// What the running stream captures (the display, less the curtain or the client), under
    /// `configLock`, so a still shows exactly what the video does.
    private var filter: SCContentFilter?
    private var onFrame: (@Sendable (Frame) -> Void)?
    private var onStop: (@Sendable ((any Error)?) -> Void)?
    /// Apps left out of the picture (the Vantage client when it runs on this Mac).
    private let excludedBundleIDs: [String]
    /// Strictly non-decreasing capture timestamp on `sampleQueue` (nanoseconds, same basis as `MonotonicClock.nanos()`).
    private var lastDisplayNanos: UInt64 = 0

    init(displayID: CGDirectDisplayID, pixelWidth: Int, pixelHeight: Int, fps: Int, displayRefresh: Double? = nil, showsCursor: Bool = true,
         excludingBundleIDs: [String] = [], window: SCWindow? = nil, initialContent: InitialContent? = nil) {
        self.displayID = displayID
        self.displayRefresh = displayRefresh
        self.window = window
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.initialContent = initialContent
        applied = Settings(fps: fps, showsCursor: showsCursor)
        wanted = applied
        self.excludedBundleIDs = excludingBundleIDs
    }

    static func preflightPermission() -> Bool { CGPreflightScreenCaptureAccess() }
    @discardableResult static func requestPermission() -> Bool { CGRequestScreenCaptureAccess() }

    func start(onFrame: @escaping @Sendable (Frame) -> Void, onStop: @escaping @Sendable ((any Error)?) -> Void) async throws {
        let passedSnapshot = configLock.withLock { () -> InitialContent? in
            self.onFrame = onFrame
            self.onStop = onStop
            let snap = self.initialContent
            self.initialContent = nil
            return snap
        }
        let curtainAtStart = CurtainWindows.current
        var activeCurtain = curtainAtStart
        // Whatever was asked before the start (the pointer's visibility) is in the first frame.
        let settings = configLock.withLock {
            applied = wanted
            return wanted
        }
        let filter: SCContentFilter
        let usedSnapshot: Bool
        if let window {
            filter = SCContentFilter(desktopIndependentWindow: window)
            usedSnapshot = false
        } else if let reusable = usableInitialContent(passedSnapshot, curtain: curtainAtStart),
                  let display = reusable.displays.first(where: { $0.displayID == displayID }) {
            filter = makeFilter(display: display, content: reusable, curtain: curtainAtStart)
            usedSnapshot = true
        } else {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                log.error("display \(self.displayID) isn't shareable (listed: \(content.displays.map(\.displayID), privacy: .public))")
                throw CaptureError.displayNotFound
            }
            filter = makeFilter(display: display, content: content, curtain: curtainAtStart)
            usedSnapshot = false
        }
        lastDisplayNanos = 0
        var activeFilter = filter
        var stream = SCStream(filter: activeFilter, configuration: makeConfiguration(settings), delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        configLock.withLock { self.activeStreamToken = stream }
        do {
            try await stream.startCapture()
        } catch {
            configLock.withLock {
                if self.activeStreamToken === stream { self.activeStreamToken = nil }
            }
            guard usedSnapshot else { throw error }
            log.info("capture start with reused snapshot failed for display \(self.displayID): \(error.localizedDescription, privacy: .public); retrying with fresh enumeration")
            try? stream.removeStreamOutput(self, type: .screen)
            let freshCurtain = CurtainWindows.current
            activeCurtain = freshCurtain
            let freshContent = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let display = freshContent.displays.first(where: { $0.displayID == displayID }) else {
                log.error("display \(self.displayID) isn't shareable (listed: \(freshContent.displays.map(\.displayID), privacy: .public))")
                throw CaptureError.displayNotFound
            }
            activeFilter = makeFilter(display: display, content: freshContent, curtain: freshCurtain)
            stream = SCStream(filter: activeFilter, configuration: makeConfiguration(settings), delegate: self)
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
            configLock.withLock { self.activeStreamToken = stream }
            do {
                try await stream.startCapture()
            } catch {
                configLock.withLock {
                    if self.activeStreamToken === stream { self.activeStreamToken = nil }
                }
                throw error
            }
        }
        configLock.withLock {
            self.stream = stream
            self.activeStreamToken = stream
            self.filter = activeFilter
        }
        log.info("capture started for display \(self.displayID) at \(self.pixelWidth)x\(self.pixelHeight)@\(settings.fps)\(settings.showsCursor ? "" : ", no pointer", privacy: .public)\(usedSnapshot ? " (reused snapshot)" : "", privacy: .public)")
        // If curtain windows changed while the stream was starting, apply the new exclusion now.
        if CurtainWindows.current != activeCurtain { await refreshFilter() }
        // A change asked while the stream was starting.
        applyWantedSoon()
    }

    private func usableInitialContent(_ snapshot: InitialContent?, curtain: [CGWindowID]) -> SCShareableContent? {
        guard let snapshot, snapshot.curtainWindowIDs == curtain else { return nil }
        let content = snapshot.content
        guard content.displays.contains(where: { $0.displayID == displayID }) else { return nil }
        if !curtain.isEmpty {
            if excludedBundleIDs.isEmpty {
                let listedWindows = Set(content.windows.map(\.windowID))
                guard curtain.allSatisfy({ listedWindows.contains($0) }) else { return nil }
            } else {
                let hostPID = getpid()
                guard content.applications.contains(where: { $0.processID == hostPID }) else { return nil }
            }
        }
        return content
    }

    private func makeFilter(display: SCDisplay, content: SCShareableContent, curtain: [CGWindowID]) -> SCContentFilter {
        // The curtain is on this Mac's panels, never in the picture.
        let excluded = content.applications.filter { excludedBundleIDs.contains($0.bundleIdentifier) }
        guard !excluded.isEmpty else {
            return SCContentFilter(display: display, excludingWindows: content.windows.filter { curtain.contains($0.windowID) })
        }
        // A client on this Mac (DEBUG): this form can't name windows, so the curtain goes with the host's app.
        let host = content.applications.filter { !curtain.isEmpty && $0.processID == getpid() }
        return SCContentFilter(display: display, excludingApplications: excluded + host, exceptingWindows: [])
    }

    /// The curtain's windows came or went: the running stream follows without restarting.
    /// Waits briefly if a newly ordered curtain window hasn't appeared in `SCShareableContent` yet,
    /// so the filter already excludes it before `ScreenCurtain` turns its alpha to 1.
    func refreshFilter() async {
        guard window == nil, let stream = configLock.withLock({ self.stream }) else { return }
        let started = ContinuousClock.now
        let wantedCurtain = CurtainWindows.current
        do {
            var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            if !wantedCurtain.isEmpty, excludedBundleIDs.isEmpty {
                for _ in 0 ..< 5 {
                    let listed = Set(content.windows.map(\.windowID))
                    if wantedCurtain.allSatisfy({ listed.contains($0) }) { break }
                    try? await Task.sleep(for: .milliseconds(15))
                    content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                }
            }
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else { return }
            let filter = makeFilter(display: display, content: content, curtain: wantedCurtain)
            try await stream.updateContentFilter(filter)
            configLock.withLock { self.filter = filter }
            let elapsed = ContinuousClock.now - started
            let millis = elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000
            let matched = content.windows.filter { wantedCurtain.contains($0.windowID) }.count
            log.info("capture filter updated in \(millis) ms (excluding \(matched)/\(wantedCurtain.count) curtain window(s))")
        } catch {
            log.error("couldn't update the capture filter: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Changes the stream's frame rate. Called for every change the adaptive controller makes,
    /// so at most one `updateConfiguration` runs at a time and it always ends at the latest rate.
    func updateFPS(_ fps: Int) {
        configLock.withLock { wanted.fps = fps }
        applyWantedSoon()
    }

    /// Draws the pointer into the frames or leaves it out, on the running stream (no restart).
    /// Before `start`, the stream starts that way.
    func updateShowsCursor(_ showsCursor: Bool) {
        configLock.withLock { wanted.showsCursor = showsCursor }
        applyWantedSoon()
    }

    /// Starts applying `wanted` to the running stream unless it's there already or an update is
    /// on its way (which picks up the latest when it finishes).
    private func applyWantedSoon() {
        let stream: SCStream? = configLock.withLock {
            guard let stream = self.stream, wanted != applied, !updateRunning else { return nil }
            updateRunning = true
            return stream
        }
        guard let stream else { return }
        Task { await applyWantedConfiguration(to: stream) }
    }

    /// How long `stop()` waits for ScreenCaptureKit's `stopCapture()` before abandoning it.
    /// On macOS, `SCStream.stopCapture()` can occasionally never invoke its completion handler;
    /// bounding it ensures session teardown always finishes and releases the virtual display.
    static let stopTimeout: Duration = .seconds(2)

    private func applyWantedConfiguration(to stream: SCStream) async {
        while true {
            let target: Settings? = configLock.withLock {
                guard self.stream === stream, wanted != applied else {
                    updateRunning = false
                    return nil
                }
                return wanted
            }
            guard let target else { return }
            do {
                try await stream.updateConfiguration(makeConfiguration(target))
            } catch {
                log.error("couldn't change the capture to \(target.fps) fps, pointer \(target.showsCursor ? "shown" : "hidden", privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
            configLock.withLock { applied = target } // a failed update isn't retried until something changes again
        }
    }

    /// One full-RGB (4:4:4 BGRA) picture of what the stream captures, with the pointer as the
    /// stream last asked for, from `SCScreenshotManager`: the running stream isn't touched.
    func captureStillImage() async -> CGImage? {
        let current: (filter: SCContentFilter, showsCursor: Bool)? = configLock.withLock {
            guard stream != nil, let filter else { return nil }
            return (filter, wanted.showsCursor)
        }
        guard let current else { return nil }
        guard canTakeStill else { return nil }
        let config = SCStreamConfiguration()
        config.width = pixelWidth
        config.height = pixelHeight
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        config.showsCursor = current.showsCursor
        config.preservesAspectRatio = true
        config.scalesToFit = false
        config.captureResolution = .best
        configureWindow(config)
        do {
            let image = try await SCScreenshotManager.captureImage(contentFilter: current.filter, configuration: config)
            return canTakeStill ? image : nil
        } catch {
            log.error("couldn't take a still of display \(self.displayID): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    func stop() async {
        let stream: SCStream? = configLock.withLock {
            defer {
                self.stream = nil
                self.activeStreamToken = nil
                filter = nil
                onFrame = nil
                onStop = nil
            }
            return self.stream
        }
        guard let stream else { return }
        try? stream.removeStreamOutput(self, type: .screen)
        let started = ContinuousClock.now
        let finished = await Self.stopWithin(Self.stopTimeout, stream: stream)
        let elapsed = ContinuousClock.now - started
        let millis = elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000
        if !finished {
            log.error("capture stop for display \(self.displayID) timed out after \(millis) ms; continuing teardown")
        } else if millis >= 500 {
            log.info("capture stop for display \(self.displayID) took \(millis) ms")
        }
    }

    /// Waits for `stream.stopCapture()` up to `limit`, returning false if ScreenCaptureKit didn't answer in time.
    static func stopWithin(_ limit: Duration, stream: SCStream) async -> Bool {
        let settled = Mutex(false)
        let timeout = Mutex<Task<Void, Never>?>(nil)
        return await withCheckedContinuation { continuation in
            let resume: @Sendable (Bool) -> Void = { completed in
                let first = settled.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                guard first else { return }
                timeout.withLock { $0?.cancel() }
                continuation.resume(returning: completed)
            }
            let timer = Task.detached {
                try? await Task.sleep(for: limit)
                resume(false)
            }
            timeout.withLock { $0 = timer }
            stream.stopCapture { _ in
                resume(true)
            }
        }
    }

    private func makeConfiguration(_ settings: Settings) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = pixelWidth
        config.height = pixelHeight
        config.minimumFrameInterval = CaptureRate.minimumInterval(fps: settings.fps, displayRefresh: displayRefresh)
        // A surface must come back within interval × (depth − 1): 52 ms at 120 fps with 8, while
        // the pacer holds the latest frame and the encoder one more.
        config.queueDepth = 8
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange // '420v'
        config.colorSpaceName = CGColorSpace.sRGB
        // BT.709, the matrix the encoder tags the stream with; left unset, the conversion to
        // '420v' picks its own and colours shift slightly on the device.
        config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        config.captureResolution = .best
        config.showsCursor = settings.showsCursor
        config.preservesAspectRatio = true
        config.capturesAudio = false
        config.scalesToFit = false
        configureWindow(config)
        if #available(macOS 14.0, *) {
            config.capturesShadowsOnly = false
        }
        return config
    }

    // A suspended stream waits for the window to return. SCScreenshotManager instead
    // returns the angled Stage Manager tile. Never paint it over the last live frame.
    private var canTakeStill: Bool {
        guard let window else { return true }
        guard let owner = window.owningApplication,
              let frame = WindowInputTarget.liveFrame(id: window.windowID, pid: owner.processID) else { return false }
        return !WindowInputTarget.mayBeTile(frame) && frame.size == window.frame.size
    }

    private func configureWindow(_ config: SCStreamConfiguration) {
        guard window != nil else { return }
        // Large windows can exceed the encoder budget. Keep all four edges in the picture.
        config.ignoreGlobalClipSingleWindow = true
        config.ignoreShadowsSingleWindow = true
        config.includeChildWindows = false
        config.shouldBeOpaque = true
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        guard let callback = configLock.withLock({ self.activeStreamToken === stream ? onFrame : nil }) else { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let attachment = attachments.first,
              let rawStatus = attachment[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus) else { return }
        guard status == .complete else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let displayNanos = nextDisplayNanos(attachment: attachment, sampleBuffer: sampleBuffer)
        let dirtyRatio = Self.dirtyRatio(attachment, pixelWidth: pixelWidth, pixelHeight: pixelHeight)
        callback(Frame(pixelBuffer: pixelBuffer, displayNanos: displayNanos, dirtyRatio: dirtyRatio))
    }

    /// Converts ScreenCaptureKit's frame timestamp into monotonic nanoseconds on the exact same
    /// clock basis as `MonotonicClock.nanos()`. `SCStreamFrameInfo.displayTime` is raw
    /// `mach_absolute_time()` ticks (24 MHz on Apple Silicon), not nanoseconds.
    private func nextDisplayNanos(attachment: [SCStreamFrameInfo: Any], sampleBuffer: CMSampleBuffer) -> UInt64 {
        let rawNanos: UInt64
        if let displayTicks = attachment[.displayTime] as? UInt64, displayTicks > 0 {
            rawNanos = MonotonicClock.nanos(fromMachTicks: displayTicks)
        } else {
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            if pts.isValid, pts.isNumeric, pts.value > 0 {
                let scaled = pts.timescale == 1_000_000_000
                    ? pts.value
                    : CMTimeConvertScale(pts, timescale: 1_000_000_000, method: .default).value
                rawNanos = scaled > 0 ? UInt64(scaled) : MonotonicClock.nanos()
            } else {
                rawNanos = MonotonicClock.nanos()
            }
        }
        let clamped = max(lastDisplayNanos, rawNanos)
        lastDisplayNanos = clamped
        return clamped
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let callback = configLock.withLock { () -> (@Sendable ((any Error)?) -> Void)? in
            guard self.activeStreamToken === stream else { return nil }
            return onStop
        }
        guard let callback else {
            log.debug("ignoring delayed stop from superseded capture stream")
            return
        }
        log.error("stream stopped: \(error.localizedDescription)")
        callback(error)
    }

    private static func dirtyRatio(_ attachment: [SCStreamFrameInfo: Any], pixelWidth: Int, pixelHeight: Int) -> Double {
        let total = Double(pixelWidth * pixelHeight)
        guard total > 0 else { return 1 }
        let rects = rects(attachment[.dirtyRects])
        guard !rects.isEmpty else { return 0 }
        let area = rects.reduce(0.0) { $0 + Double($1.width * $1.height) }
        return min(1, area / total)
    }

    private static func rects(_ any: Any?) -> [CGRect] {
        guard let array = any as? [Any] else { return [] }
        return array.compactMap { element in
            if let value = element as? NSValue { return value.rectValue }
            if let dict = element as? NSDictionary { return CGRect(dictionaryRepresentation: dict) }
            return nil
        }
    }
}

