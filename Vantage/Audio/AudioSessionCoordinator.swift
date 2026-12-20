#if !os(macOS)
import AVFAudio
import Foundation
import os
import VantageCore

/// Centralized, serialized owner of `AVAudioSession` across Mac audio playback, Picture in
/// Picture, and dictation (and ready for future duplex Live Mic capture).
///
/// Each subsystem holds an independent claim. Stopping Mac audio never deactivates the session
/// while PiP is eligible or active, and releasing the microphone restores `.playback` whenever
/// playback or PiP still holds a claim. Only when every claim is released does the coordinator
/// deactivate the session with `.notifyOthersOnDeactivation`.
nonisolated final class AudioSessionCoordinator: @unchecked Sendable {
    static let shared = AudioSessionCoordinator()

    enum Claim: Hashable, Sendable {
        case macAudioPlayback
        case pictureInPicture
        case microphone
        case liveMic
    }

    struct DesiredConfiguration: Equatable, Sendable {
        var isActive: Bool
        var category: AVAudioSession.Category
        var mode: AVAudioSession.Mode
        var options: AVAudioSession.CategoryOptions
        var preferredIOBufferDuration: TimeInterval?

        static func compute(macAudioPlayback: Bool, pictureInPicture: Bool, microphone: Bool, liveMic: Bool = false) -> DesiredConfiguration {
            if liveMic {
                return DesiredConfiguration(
                    isActive: true,
                    category: .playAndRecord,
                    mode: .voiceChat,
                    options: [.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP],
                    preferredIOBufferDuration: 0.01
                )
            }
            if microphone {
                return DesiredConfiguration(
                    isActive: true,
                    category: .playAndRecord,
                    mode: .default,
                    options: [.duckOthers, .defaultToSpeaker, .allowBluetoothHFP],
                    preferredIOBufferDuration: nil
                )
            }
            if macAudioPlayback || pictureInPicture {
                return DesiredConfiguration(
                    isActive: true,
                    category: .playback,
                    mode: .default,
                    options: [.mixWithOthers],
                    preferredIOBufferDuration: macAudioPlayback ? 0.005 : nil
                )
            }
            return DesiredConfiguration(
                isActive: false,
                category: .playback,
                mode: .default,
                options: [.mixWithOthers],
                preferredIOBufferDuration: nil
            )
        }
    }

    private let log = Log(.audio)
    private let queue = DispatchQueue(label: "vantage.audio.session", qos: .userInitiated)
    // Confined to `queue`.
    private var claims: Set<Claim> = []
    private var lastApplied: DesiredConfiguration?

    private init() {}

    /// Updates a claim asynchronously on the coordinator's serial queue.
    func setClaim(_ claim: Claim, active: Bool) {
        queue.async { [self] in
            do {
                try updateClaimOnQueue(claim, active: active, forceActivate: false)
            } catch {
                log.error("audio session update failed for \(String(describing: claim), privacy: .public)=\(active, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Updates a claim synchronously on the coordinator's serial queue, throwing if configuring
    /// or activating `AVAudioSession` fails (for example when starting playback or the mic).
    func setClaimSync(_ claim: Claim, active: Bool, forceActivate: Bool = false) throws {
        try queue.sync {
            try updateClaimOnQueue(claim, active: active, forceActivate: forceActivate)
        }
    }

    /// Waits for any queued claim updates to finish.
    func finishPending() {
        queue.sync {}
    }

    /// Resets any temporary preferred input override (used after Bluetooth HFP fallback).
    func clearPreferredInput() {
        queue.sync {
            try? AVAudioSession.sharedInstance().setPreferredInput(nil)
        }
    }

    private func updateClaimOnQueue(_ claim: Claim, active: Bool, forceActivate: Bool) throws {
        let previousClaims = claims
        if active {
            claims.insert(claim)
        } else {
            claims.remove(claim)
        }
        let desired = DesiredConfiguration.compute(
            macAudioPlayback: claims.contains(.macAudioPlayback),
            pictureInPicture: claims.contains(.pictureInPicture),
            microphone: claims.contains(.microphone),
            liveMic: claims.contains(.liveMic)
        )
        let session = AVAudioSession.sharedInstance()
        do {
            try apply(desired, to: session, forceActivate: forceActivate)
            lastApplied = desired
        } catch {
            // Roll back the failed claim when activating so a later retry isn't skipped.
            if active && !previousClaims.contains(claim) {
                claims.remove(claim)
            }
            throw error
        }
    }

    private func apply(_ desired: DesiredConfiguration, to session: AVAudioSession, forceActivate: Bool) throws {
        if !desired.isActive {
            guard lastApplied?.isActive == true else { return }
            try session.setActive(false, options: .notifyOthersOnDeactivation)
            log.info("audio session deactivated (all claims released)")
            return
        }

        let needsCategory = lastApplied?.isActive != true
            || lastApplied?.category != desired.category
            || lastApplied?.mode != desired.mode
            || lastApplied?.options != desired.options
        if needsCategory {
            try session.setCategory(desired.category, mode: desired.mode, options: desired.options)
        }
        if let duration = desired.preferredIOBufferDuration,
           lastApplied?.preferredIOBufferDuration != duration || needsCategory {
            try? session.setPreferredIOBufferDuration(duration)
        }
        if needsCategory || forceActivate || lastApplied?.isActive != true {
            try session.setActive(true)
            log.info("audio session active: \(desired.category.rawValue, privacy: .public), claims \(self.claimsDescription, privacy: .public)")
        }
    }

    private var claimsDescription: String {
        var parts: [String] = []
        if claims.contains(.macAudioPlayback) { parts.append("playback") }
        if claims.contains(.pictureInPicture) { parts.append("pip") }
        if claims.contains(.microphone) { parts.append("mic") }
        if claims.contains(.liveMic) { parts.append("liveMic") }
        return parts.joined(separator: ",")
    }
}
#endif
