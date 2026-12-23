import CoreGraphics
import Foundation
import Observation
import VantageCore

/// Manages Prompt Loupe auto-zoom, grace period, dismissal, and one-tap manual area zoom.
@MainActor
@Observable
final class PromptLoupe {
    static let autoZoomKey = "vantage.autoZoomPrompts"
    static let defaultSettleDelay: Duration = .milliseconds(300)
    static let defaultGraceDelay: Duration = .milliseconds(800)

    private(set) var snapshot: PromptFocusSnapshot?
    private(set) var isZoomed = false
    private(set) var isSelectingManualArea = false
    private(set) var manualFocusRect: CGRect?
    private(set) var dismissedPromptIDs: Set<String> = []
    private(set) var isBusy = false

    /// Whether newly detected prompts zoom in automatically after settling.
    var autoZoomPrompts: Bool {
        didSet {
            defaults.set(autoZoomPrompts, forKey: Self.autoZoomKey)
            if !autoZoomPrompts {
                cancelSettle()
            } else {
                scheduleSettleIfNeeded()
            }
        }
    }

    var activePrompt: PromptTarget? { snapshot?.prompts.first }
    var totalCount: Int { snapshot?.prompts.count ?? 0 }
    var hasActivePrompt: Bool { activePrompt != nil }
    var isActive: Bool { isZoomed || manualFocusRect != nil }
    var isManualZoom: Bool { manualFocusRect != nil && !isZoomed }

    @ObservationIgnored private var heldGraceTarget: PromptTarget?
    @ObservationIgnored private var settleTask: Task<Void, Never>?
    @ObservationIgnored private var graceTask: Task<Void, Never>?
    @ObservationIgnored private let settleDelay: Duration
    @ObservationIgnored private let graceDelay: Duration
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard,
         settleDelay: Duration = PromptLoupe.defaultSettleDelay,
         graceDelay: Duration = PromptLoupe.defaultGraceDelay) {
        self.defaults = defaults
        self.settleDelay = settleDelay
        self.graceDelay = graceDelay
        self.autoZoomPrompts = defaults.object(forKey: Self.autoZoomKey) as? Bool ?? true
    }

    func focusRect(displaySize: CGSize, viewportSize: CGSize) -> CGRect? {
        if let manualFocusRect {
            return manualFocusRect
        }
        guard isZoomed, let target = activePrompt ?? heldGraceTarget else { return nil }
        let norm = CGRect(x: target.x, y: target.y, width: target.width, height: target.height)
        return PointerMapping.normalizedFocusRect(around: norm, displaySize: displaySize, viewportSize: viewportSize)
    }

    func setSnapshot(_ newSnapshot: PromptFocusSnapshot?) {
        snapshot = newSnapshot
        guard let target = newSnapshot?.prompts.first else {
            cancelSettle()
            if isZoomed {
                scheduleGraceIfNeeded()
            } else {
                heldGraceTarget = nil
            }
            return
        }

        // A prompt is present: cancel any pending grace zoom-out immediately.
        cancelGrace()
        heldGraceTarget = target

        if isZoomed {
            // Stay zoomed and smoothly reframe to the new frontmost prompt unless dismissed.
            if dismissedPromptIDs.contains(target.id) {
                isZoomed = false
                heldGraceTarget = nil
            }
            return
        }

        scheduleSettleIfNeeded()
    }

    func setBusy(_ busy: Bool) {
        guard busy != isBusy else { return }
        isBusy = busy
        if busy {
            cancelSettle()
        } else {
            scheduleSettleIfNeeded()
        }
    }

    func refreshPreferenceFromDefaults() {
        let value = defaults.object(forKey: Self.autoZoomKey) as? Bool ?? true
        if value != autoZoomPrompts {
            autoZoomPrompts = value
        }
    }

    func focusNow() {
        guard let target = activePrompt else { return }
        dismissedPromptIDs.remove(target.id)
        cancelSettle()
        cancelGrace()
        isSelectingManualArea = false
        manualFocusRect = nil
        heldGraceTarget = target
        isZoomed = true
    }

    func dismiss() {
        cancelSettle()
        cancelGrace()
        if let id = activePrompt?.id {
            dismissedPromptIDs.insert(id)
        }
        isZoomed = false
        manualFocusRect = nil
        isSelectingManualArea = false
        heldGraceTarget = nil
    }

    func beginManualFocus() {
        cancelSettle()
        cancelGrace()
        isZoomed = false
        manualFocusRect = nil
        isSelectingManualArea = true
    }

    func cancelManualFocus() {
        isSelectingManualArea = false
    }

    func applyManualFocus(at displayPoint: CGPoint, displaySize: CGSize, viewportSize: CGSize) {
        guard displaySize.width > 0, displaySize.height > 0 else {
            isSelectingManualArea = false
            return
        }
        let normX = (displayPoint.x / displaySize.width).clamped(0, 1)
        let normY = (displayPoint.y / displaySize.height).clamped(0, 1)
        // Small target box around the tapped point so `normalizedFocusRect` produces a clean ~2x zoom.
        let boxW: CGFloat = 0.16
        let boxH: CGFloat = 0.16
        let target = CGRect(x: max(0, min(1 - boxW, normX - boxW / 2)),
                            y: max(0, min(1 - boxH, normY - boxH / 2)),
                            width: boxW, height: boxH)
        isSelectingManualArea = false
        isZoomed = false
        manualFocusRect = PointerMapping.normalizedFocusRect(
            around: target,
            displaySize: displaySize,
            viewportSize: viewportSize,
            marginRatio: 0.22,
            minScale: 1.9,
            maxScale: 2.2
        )
    }

    func reset() {
        cancelSettle()
        cancelGrace()
        snapshot = nil
        isZoomed = false
        isSelectingManualArea = false
        manualFocusRect = nil
        dismissedPromptIDs.removeAll()
        heldGraceTarget = nil
        isBusy = false
    }

    private func scheduleSettleIfNeeded() {
        cancelSettle()
        guard autoZoomPrompts, !isBusy, !isZoomed, manualFocusRect == nil, !isSelectingManualArea,
              let target = activePrompt, !dismissedPromptIDs.contains(target.id) else {
            return
        }
        let expectedID = target.id
        let delay = settleDelay
        settleTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.settleTask = nil
            guard self.autoZoomPrompts, !self.isBusy, !self.isZoomed,
                  self.manualFocusRect == nil, !self.isSelectingManualArea,
                  self.activePrompt?.id == expectedID,
                  !self.dismissedPromptIDs.contains(expectedID) else {
                return
            }
            self.heldGraceTarget = self.activePrompt
            self.isZoomed = true
        }
    }

    private func scheduleGraceIfNeeded() {
        guard graceTask == nil else { return }
        let delay = graceDelay
        graceTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.graceTask = nil
            guard self.activePrompt == nil else { return }
            self.isZoomed = false
            self.heldGraceTarget = nil
        }
    }

    private func cancelSettle() {
        settleTask?.cancel()
        settleTask = nil
    }

    private func cancelGrace() {
        graceTask?.cancel()
        graceTask = nil
    }
}
