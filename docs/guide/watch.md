# Apple Watch companion app

Part of the project guide; [`CLAUDE.md`](../../CLAUDE.md) has the naming, layout and repo rules this assumes.

`VantageWatch` (`me.drewlevinson.casement.watchkitapp`, displayed as **Casement**) is a minimal watchOS 26+ companion app embedded inside the iOS build of `Vantage` (`platformFilters = (ios, )` on both the Embed Watch Content copy phase and target dependency, so macOS and visionOS builds never embed it).

## Architecture

- **WatchConnectivity relay (`Shared/WatchBridgeProtocol.swift`, `Vantage/Model/WatchBridge.swift`, `VantageWatch/VantageWatchApp.swift`)**: Apple Watch has no Tailscale app, and saved devices, pairing keys (`ClientIdentity`), and passwords (`DeviceSecrets`) live on the iPhone. `WatchBridge.shared` activates at iOS app launch in `VantageApp.init()` (so background launches woken by `WCSession.default.sendMessage` receive messages before any scene or `DeviceStore` exists) and pushes `[WatchComputer]` to `updateApplicationContext` whenever `DeviceStore.publishCatalog()` runs or Casement enters the background.
- **No secrets on the watch**: `WatchComputer` carries only each computer's ID, name, model label, platform flag, last-connected date, and boolean flags (`hasPassword`, `hasAccountName`). Passwords, account names, addresses, and cryptographic keys stay on the iPhone.
- **Wake, Lock, and Sleep**: `WatchBridge` opens a short-lived `ClientSession` with `inputOnly: true` (no Screen Recording, video, audio, or display resize; works while the iPhone is locked because `ClientIdentity` uses `AfterFirstUnlock`), sends `HostCommand` (`.wakeDisplay`, `.lockScreen`, `.sleepDisplay`), waits briefly (`350 ms`) for the frame to flush, and disconnects.
- **Unlock**: Never weakens `DeviceSecrets` Keychain accessibility (`unlockedOnly: true`). Refuses while the iPhone is locked (`!UIApplication.shared.isProtectedDataAvailable`), while App Lock is engaged, or when `PasswordConfirmation.isRequired` and the watch did not confirm wrist/passcode ownership (`ownerConfirmed`). On a Mac, confirms the lock screen is active over an `inputOnly` session and types via `ScreenSharingPassword` (falling back to the post-restart login window over Tailscale, never auto-sending to a plain LAN home address). On a Windows PC, wakes if asleep and types at the lock screen over `inputOnly`.

## UI and debug fixtures

- `VantageWatch/WatchContentView.swift` lists saved computers most-recently-used first (cached in watch `UserDefaults` so it renders immediately on launch) and opens a 2×2 control grid (**Wake**, **Unlock**, **Lock**, **Sleep**) sized for 40 mm through Ultra screens with a reserved status line so buttons never shift.
- `#if DEBUG` launch arguments (`WatchDebug` in `VantageWatchApp.swift`): pass `-VantageWatchSampleDevices` (and optionally `-VantageWatchOpen <1-based index>`) in the watchOS Simulator to inspect the list and control view without a paired iPhone.
