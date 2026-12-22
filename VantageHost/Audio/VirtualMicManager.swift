import CoreAudio
import Foundation
import os
import Security
import VantageCore

/// Inspects, locates, installs, updates, and uninstalls the embedded `CasementMic.driver`
/// CoreAudio HAL loopback plug-in. Nothing here changes the default input or output device; only
/// `VirtualMicMonitor` does, for the input, when the person asked for it.
nonisolated enum VirtualMicManager {
    static let driverBundleID = "me.drewlevinson.casement.mic.driver"
    static let pinnedTeamID = "7BVMD7TA97"
    static let inputDeviceUID = "me.drewlevinson.casement.mic.input"
    static let feedDeviceUID = "me.drewlevinson.casement.mic.feed"
    /// Switch Default Input While Connected (Settings → Dictation), off until turned on.
    static let autoSwitchDefaultInputKey = "liveMic.autoSwitchDefaultInput"
    static let installedDriverURL = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/HAL/CasementMic.driver", isDirectory: true)
    static let halDirectoryURL = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/HAL", isDirectory: true)

    private static let log = Log(.audio)

    enum DriverStatus: Sendable, Equatable {
        case ready(version: String?)
        case notInstalled
        case outdated(installedVersion: String?, bundledVersion: String?)
        case needsAudioRestart(version: String?)
        case invalidInstall(String)

        var label: String {
            switch self {
            case .ready: "Ready"
            case .notInstalled: "Not Installed"
            case .outdated: "Update Available"
            case .needsAudioRestart: "Restart Core Audio to Activate"
            case .invalidInstall: "Needs Reinstall"
            }
        }

        var isReady: Bool { if case .ready = self { true } else { false } }

        var liveMicState: LiveMicState {
            switch self {
            case .ready: .ready
            case .notInstalled: .driverMissing
            case .outdated: .driverOutdated
            case .needsAudioRestart: .driverMissing
            case .invalidInstall: .unavailable
            }
        }

        var clientMessage: String? {
            switch self {
            case .ready: nil
            case .notInstalled: "Install Casement Microphone in Casement Host Settings."
            case .outdated: "Update Casement Microphone in Casement Host Settings."
            case .needsAudioRestart: "Restart Core Audio in Casement Host Settings to activate Casement Microphone."
            case .invalidInstall(let reason): reason
            }
        }
    }

    enum ActionError: LocalizedError, Sendable {
        case cancelled
        case missingEmbeddedDriver
        case invalidBundle(String)
        case symlinkRefused(String)
        case scriptFailed(String)

        var errorDescription: String? {
            switch self {
            case .cancelled: nil
            case .missingEmbeddedDriver: "Casement Host doesn't contain the Casement Microphone driver."
            case .invalidBundle(let reason): reason
            case .symlinkRefused(let path): "Refusing to modify symbolic link at \(path)."
            case .scriptFailed(let message): message
            }
        }
    }

    static var embeddedDriverURL: URL? {
        Bundle.main.url(forResource: "CasementMic", withExtension: "driver")
    }

    /// Inspects the installed driver against the embedded bundle and checks whether `coreaudiod`
    /// currently exposes the hidden feed device UID (`me.drewlevinson.casement.mic.feed`).
    static func inspect() -> DriverStatus {
        let embeddedVersion = embeddedDriverURL.flatMap(bundleVersion(at:))
        let fm = FileManager.default
        let path = installedDriverURL.path

        var isDir: ObjCBool = false
        let exists = fm.fileExists(atPath: path, isDirectory: &isDir)
        if isSymbolicLink(at: installedDriverURL) {
            return .invalidInstall("The Casement Microphone driver path on this Mac is a symbolic link.")
        }
        guard exists else { return .notInstalled }
        guard isDir.boolValue else {
            return .invalidInstall("The Casement Microphone driver path on this Mac isn't a bundle.")
        }
        guard let installedID = bundleIdentifier(at: installedDriverURL), installedID == driverBundleID else {
            return .invalidInstall("Another bundle occupies Casement Microphone's location on this Mac.")
        }

        let installedVersion = bundleVersion(at: installedDriverURL)
        if let embeddedVersion, let installedVersion, installedVersion != embeddedVersion {
            return .outdated(installedVersion: installedVersion.display, bundledVersion: embeddedVersion.display)
        }
        if feedDeviceID() != kAudioObjectUnknown && inputDeviceID() != kAudioObjectUnknown {
            return .ready(version: installedVersion?.display)
        }
        return .needsAudioRestart(version: installedVersion?.display)
    }

    /// Resolves the hidden feed output device by UID without touching default audio devices.
    static func feedDeviceID() -> AudioObjectID {
        translateUIDToDevice(feedDeviceUID)
    }

    /// Resolves the public input device by UID without touching default audio devices.
    static func inputDeviceID() -> AudioObjectID {
        translateUIDToDevice(inputDeviceUID)
    }

    static func translateUIDToDevice(_ uid: String) -> AudioObjectID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = kAudioObjectUnknown
        var cfUID: CFString = uid as CFString
        var dataSize = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &cfUID) { uidPtr in
            withUnsafeMutablePointer(to: &deviceID) { idPtr in
                AudioObjectGetPropertyData(
                    AudioObjectID(kAudioObjectSystemObject),
                    &address,
                    UInt32(MemoryLayout<CFString>.size),
                    uidPtr,
                    &dataSize,
                    idPtr
                )
            }
        }
        guard status == noErr else { return kAudioObjectUnknown }
        return deviceID
    }

    /// Installs or updates `CasementMic.driver` into `/Library/Audio/Plug-Ins/HAL/` using a
    /// root-owned `mktemp -d` staging directory, rejecting any symlinks, verifying `codesign`
    /// with a pinned bundle ID + Team ID requirement before replacement, stripping group/world
    /// write bits (`u=rwX,go=rX`), verifying destination integrity, and atomically swapping.
    static func installOrUpdate(restartCoreAudio: Bool) async throws {
        guard let source = embeddedDriverURL else { throw ActionError.missingEmbeddedDriver }
        try validateBundle(at: source, label: "embedded CasementMic.driver")
        try validateExistingInstallOrAbsent()

        let dest = installedDriverURL.path
        let halDir = halDirectoryURL.path
        let teamID = expectedSigningTeamID()
        let requirement = "identifier \"\(driverBundleID)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(teamID)\""

        var commands = [
            "set -euo pipefail",
            "/bin/mkdir -p \(shellQuoted(halDir))",
            "if [ -L \(shellQuoted(dest)) ]; then echo 'Refusing symlink destination' >&2; exit 2; fi",
            "if [ -e \(shellQuoted(dest)) ]; then if [ ! -d \(shellQuoted(dest)) ] || [ -L \(shellQuoted(dest))/Contents/Info.plist ]; then echo 'Refusing invalid destination bundle' >&2; exit 2; fi; EXISTING_ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' \(shellQuoted(dest))/Contents/Info.plist 2>/dev/null || true); if [ \"$EXISTING_ID\" != \(shellQuoted(driverBundleID)) ]; then echo 'Refusing to replace foreign bundle' >&2; exit 2; fi; fi",
            "STAGE=$(/usr/bin/mktemp -d \(shellQuoted(halDir))/.CasementMic.stage.XXXXXX)",
            "BACKUP=''",
            "SWAPPED=0",
            "cleanup() { if [ \"$SWAPPED\" -eq 0 ] && [ -n \"$BACKUP\" ] && [ -e \"$BACKUP\" ] && [ ! -e \(shellQuoted(dest)) ]; then /bin/mv \"$BACKUP\" \(shellQuoted(dest)) || true; fi; if [ -n \"$BACKUP\" ]; then /bin/rm -rf \"$BACKUP\"; fi; if [ -n \"$STAGE\" ]; then /bin/rm -rf \"$STAGE\"; fi; }",
            "trap cleanup EXIT",
            "/usr/sbin/chown root:wheel \"$STAGE\"",
            "/bin/chmod 0700 \"$STAGE\"",
            "/bin/cp -R \(shellQuoted(source.path)) \"$STAGE/CasementMic.driver\"",
            "if /usr/bin/find \"$STAGE/CasementMic.driver\" -type l | /usr/bin/grep -q .; then echo 'Refusing bundle containing symbolic links' >&2; exit 3; fi",
            "STAGED_ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' \"$STAGE/CasementMic.driver/Contents/Info.plist\" 2>/dev/null || true)",
            "if [ \"$STAGED_ID\" != \(shellQuoted(driverBundleID)) ]; then echo 'Refusing staged bundle with unexpected identifier' >&2; exit 3; fi",
            "/usr/bin/codesign --verify --deep --strict --requirements \(shellQuoted("=" + requirement)) \"$STAGE/CasementMic.driver\"",
            "/usr/sbin/chown -R root:wheel \"$STAGE/CasementMic.driver\"",
            "/bin/chmod -R u=rwX,go=rX \"$STAGE/CasementMic.driver\"",
            "if [ -L \(shellQuoted(dest)) ]; then echo 'Refusing symlink destination' >&2; exit 2; fi",
            "if [ -e \(shellQuoted(dest)) ]; then BACKUP=\"$STAGE/CasementMic.previous\"; /bin/mv \(shellQuoted(dest)) \"$BACKUP\"; fi",
            "/bin/mv \"$STAGE/CasementMic.driver\" \(shellQuoted(dest))",
            "SWAPPED=1",
            "if [ -n \"$BACKUP\" ]; then /bin/rm -rf \"$BACKUP\"; BACKUP=''; fi",
        ]
        if restartCoreAudio {
            commands.append("/bin/launchctl kickstart -kp system/com.apple.audio.coreaudiod")
        }
        let shellScript = commands.joined(separator: "; ")
        log.info("installing CasementMic.driver (restartCoreAudio: \(restartCoreAudio, privacy: .public), team: \(teamID, privacy: .public))")
        try await runPrivileged(shellScript: shellScript)
        log.info("installed CasementMic.driver successfully")
    }

    /// Removes `/Library/Audio/Plug-Ins/HAL/CasementMic.driver` after verifying it is not a
    /// symlink and matches `me.drewlevinson.casement.mic.driver`.
    static func uninstall(restartCoreAudio: Bool) async throws {
        if isSymbolicLink(at: installedDriverURL) {
            throw ActionError.symlinkRefused(installedDriverURL.path)
        }
        if FileManager.default.fileExists(atPath: installedDriverURL.path) {
            try validateBundle(at: installedDriverURL, label: "installed CasementMic.driver")
        } else {
            if restartCoreAudio {
                try await runPrivileged(shellScript: "/bin/launchctl kickstart -kp system/com.apple.audio.coreaudiod")
            }
            return
        }

        let dest = installedDriverURL.path
        var commands = [
            "set -e",
            "if [ -L \(shellQuoted(dest)) ]; then echo 'Refusing symlink destination' >&2; exit 2; fi",
            "/bin/rm -rf \(shellQuoted(dest))",
        ]
        if restartCoreAudio {
            commands.append("/bin/launchctl kickstart -kp system/com.apple.audio.coreaudiod")
        }
        log.info("uninstalling CasementMic.driver (restartCoreAudio: \(restartCoreAudio, privacy: .public))")
        try await runPrivileged(shellScript: commands.joined(separator: "; "))
        log.info("uninstalled CasementMic.driver successfully")
    }

    // MARK: Validation & helpers

    private struct BundleVersion: Equatable {
        var short: String
        var build: String
        var display: String { short.isEmpty ? build : "\(short) (\(build))" }
    }

    private static func isSymbolicLink(at url: URL) -> Bool {
        var statBuf = stat()
        guard lstat(url.path, &statBuf) == 0 else { return false }
        return (statBuf.st_mode & S_IFMT) == S_IFLNK
    }

    private static func infoPlist(at bundleURL: URL) -> [String: Any]? {
        let plistURL = bundleURL.appendingPathComponent("Contents/Info.plist")
        guard !isSymbolicLink(at: plistURL),
              let data = try? Data(contentsOf: plistURL),
              let dict = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            return nil
        }
        return dict
    }

    private static func bundleIdentifier(at bundleURL: URL) -> String? {
        infoPlist(at: bundleURL)?["CFBundleIdentifier"] as? String
    }

    private static func bundleVersion(at bundleURL: URL) -> BundleVersion? {
        guard let dict = infoPlist(at: bundleURL) else { return nil }
        let short = (dict["CFBundleShortVersionString"] as? String) ?? ""
        let build = (dict["CFBundleVersion"] as? String) ?? ""
        guard !short.isEmpty || !build.isEmpty else { return nil }
        return BundleVersion(short: short, build: build)
    }

    private static func validateBundle(at url: URL, label: String) throws {
        if isSymbolicLink(at: url) { throw ActionError.symlinkRefused(url.path) }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            throw ActionError.invalidBundle("The \(label) isn't a valid bundle.")
        }
        guard bundleIdentifier(at: url) == driverBundleID else {
            throw ActionError.invalidBundle("The \(label) has an unexpected bundle identifier.")
        }
    }

    private static func validateExistingInstallOrAbsent() throws {
        if isSymbolicLink(at: installedDriverURL) {
            throw ActionError.symlinkRefused(installedDriverURL.path)
        }
        guard FileManager.default.fileExists(atPath: installedDriverURL.path) else { return }
        try validateBundle(at: installedDriverURL, label: "existing CasementMic.driver")
    }

    private static func expectedSigningTeamID() -> String {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode else {
            return pinnedTeamID
        }
        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any],
              let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String,
              teamID.count == 10,
              teamID.allSatisfy({ ($0 >= "A" && $0 <= "Z") || ($0 >= "0" && $0 <= "9") }) else {
            return pinnedTeamID
        }
        return teamID
    }

    private static func runPrivileged(shellScript: String) async throws {
        let appleScript = "do shell script \(appleScriptQuoted(shellScript)) with administrator privileges"
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                let inPipe = Pipe()
                let errPipe = Pipe()
                process.standardInput = inPipe
                process.standardOutput = Pipe()
                process.standardError = errPipe
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: ActionError.scriptFailed(error.localizedDescription))
                    return
                }
                if let data = appleScript.data(using: .utf8) {
                    inPipe.fileHandleForWriting.write(data)
                }
                try? inPipe.fileHandleForWriting.close()
                process.waitUntilExit()
                if process.terminationStatus == 0 {
                    continuation.resume()
                    return
                }
                let stderr = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if stderr.contains("-128") || stderr.localizedCaseInsensitiveContains("user canceled") {
                    continuation.resume(throwing: ActionError.cancelled)
                } else {
                    continuation.resume(throwing: ActionError.scriptFailed(stderr.isEmpty ? "Administrator command failed (exit \(process.terminationStatus))." : stderr))
                }
            }
        }
    }

    private static func appleScriptQuoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
