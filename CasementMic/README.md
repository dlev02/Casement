# CasementMic (`CasementMic.driver`)

Standalone CoreAudio `AudioServerPlugIn` implementing a two-device HAL loopback virtual microphone for Casement.

## Architecture

1. **Public Input Device** (`Casement Microphone`, UID `me.drewlevinson.casement.mic.input`)
   - 1 input stream (48 kHz, mono, 32-bit Float), 0 output streams
   - `IsHidden = 0`, `DeviceCanBeDefaultDevice(input) = 1`, `DeviceCanBeDefaultSystemDevice = 0`
   - Visible in macOS Sound Settings and recording apps (Zoom, Discord, Skydive, T3 Code, Codex)
   - Lock-free input Volume and Mute controls
2. **Hidden Feed Output Device** (`Casement Microphone Feed`, UID `me.drewlevinson.casement.mic.feed`)
   - 0 input streams, 1 output stream (48 kHz, mono, 32-bit Float)
   - `IsHidden = 1`, `DeviceCanBeDefaultDevice = 0`, `DeviceCanBeDefaultSystemDevice = 0`
   - Excluded from `kAudioHardwarePropertyDevices` so macOS never routes speakers to it; resolved directly by `Casement Host` via `kAudioHardwarePropertyTranslateUIDToDevice`
3. **Timestamp-Indexed Lock-Free Ring Buffer** (`CasementRingBuffer.h/.c`)
   - 32,768 frames (~682.7 ms at 48 kHz), single-writer / multi-reader, non-destructive
   - Per-slot `_Atomic uint_least64_t` packing `(tag, float32Bits)` to eliminate torn reads and C11 data races
   - Separated ownership: `lifecycleEpoch` is written only by `StartIO`/`StopIO`, while `writeMetaSeq` and writer timeline fields are written only by `WriteMix` (readers require `lifecycleEpoch != 0` and `writeEpoch == lifecycleEpoch`)
   - Overlapping backward rewrites use odd/even `rewriteVersion` bracketing so readers never emit half-old/half-new blocks
   - ARM64-safe seqlock fences (`str` odd → `dmb ish` → payload stores → `stlr` even; reader `ldar` → payload loads → `dmb ishld` → re-check)
   - Immediate silence on `StopIO`, staleness (> 250 ms), or out-of-window reads
   - Input device reports `1024`-frame read latency once on `kAudioDevicePropertyLatency` (stream latency stays `0` to avoid double-counting; verified at exact `1024`-frame loopback delay on live `coreaudiod`)

## Identifiers

- Bundle ID: `me.drewlevinson.casement.mic.driver`
- Factory UUID: `C923A24D-AFC2-46BE-8C8A-25788E679E1B` (`CasementMicCreate`)
- Plug-in Type UUID: `443ABAB8-E7B3-491A-B985-BEB9187030DB` (`kAudioServerPlugInTypeUUID`)
- Model UID: `me.drewlevinson.casement.mic.model`
- Clock Domain: `0x4341534D` (`'CASM'`)
- ZeroTimeStampPeriod: `16384` frames (~341.3 ms at 48 kHz)

## SDK Header Verification (`MacOSX27.3.sdk`)

- `AudioHardwareBase.h:716-720`: `kAudioDevicePropertyIsHidden` (`'hidn'`) excludes a device from `kAudioHardwarePropertyDevices` and default-device selection. The doc comment cites the legacy selector `kAudioHardwarePropertyDeviceForUID` (`'duid'`, `AudioHardwareDeprecated.h:203-219`).
- `AudioHardware.h:481-487` & `612`: `kAudioHardwarePropertyTranslateUIDToDevice` (`'uidd'`) is the modern CFString-qualifier lookup API returning `AudioObjectID` (or `kAudioObjectUnknown`).
- `AudioHardwareBase.h:372-381` & `406-407`: `kAudioPlugInPropertyDeviceList` exposes both devices to `coreaudiod`, and `kAudioPlugInPropertyTranslateUIDToDevice` resolves both UIDs including the hidden feed device.
- Verified live on macOS `coreaudiod` (enumeration, hidden feed lookup, exact `1024`-frame loopback delay with correlation `1.0`, dual concurrent readers, silence on stop, Mute/Volume controls, `ProcessOutput` concurrent-writer isolation, out-of-order stop recovery, and `kAudioDevicePropertyHogMode`).

## Trust Boundary

The HAL loopback driver runs inside `coreaudiod` and exposes the hidden feed device (`me.drewlevinson.casement.mic.feed`) only by UID lookup (`kAudioHardwarePropertyTranslateUIDToDevice`). Because CoreAudio does not enforce per-bundle-ID ACLs on `AudioServerPlugIn` clients, any local process running as the logged-in user that knows the feed UID could attempt to open it when idle. Concurrent injection while a writer is active is prevented at two layers: `Casement Host` acquires exclusive `kAudioDevicePropertyHogMode` on the feed device while streaming, and the driver enforces single-writer audio isolation inside RT-safe `kAudioServerPlugInIOOperationProcessOutput` (zeroing any non-owning `inClientID`'s buffer before `coreaudiod` mixes into `WriteMix`, releasing ownership cleanly on `StopIO` / `RemoveDeviceClient`). `Casement Host` installs the driver only after staging into a root-owned `mktemp -d` directory, rejecting symlinks, verifying `codesign --verify --deep --strict` against bundle ID `me.drewlevinson.casement.mic.driver` and the pinned Team ID (`7BVMD7TA97` / signed host Team ID), and enforcing `root:wheel` ownership with `u=rwX,go=rX` permissions.

## Build & Verify

```sh
cd CasementMic
make all
make test-asan
make test-tsan
```

All outputs build into `/tmp/` and never install into `/Library/Audio/Plug-Ins/HAL/`.
