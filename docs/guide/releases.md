# App Store, releases and versions

Part of the project guide; [`CLAUDE.md`](../../CLAUDE.md) has the naming, layout and repo rules this assumes.

- **In the app**: About links Website, Source Code and Privacy Policy (`AppInfo`
  `websiteURL`/`githubURL`/`privacyURL`; the repo has been public since 2026-10-11), and Report a
  Problem has its own row in Settings (Help › Report a Problem… on a Mac). What's New (Settings ›
  What's New, Help › What's New on a Mac, and a sheet once after an update) links the GitHub release
  notes and source. The
  Ko-fi donation link lives only on GitHub: App Review guideline 3.1.1 rejects in-app links that
  take money outside in-app purchase, so never add it to the app.
- **User-facing text** (rule in the project guide, "User-facing text moves with the behaviour"): a
  user-facing change updates the FAQ, README, PRIVACY/TERMS, the Windows Help page and the App
  Store text in the same change. The App Store text of a version already submitted stays as
  submitted; a change after it goes into the next version's `metadata/version/<version>/en-US.json`
  (copy the last one to start it) and its What's New.
- **What's New** (the in-app update log, `Vantage/Model/WhatsNew.swift`): before every App Store
  release, and every TestFlight release with user-facing changes, add or update the release in
  `WhatsNewCatalog.releases` (newest first) and bump its `id`. The `id` decides who sees the sheet:
  an existing install sees the newest release once for each new `id`, and a fresh install records it
  as seen when its welcome finishes. So a new version gets a new `id` (`1.8`), and a TestFlight
  build that adds to a version testers already saw gets one too (`1.7-2`); a typo fix keeps the `id`.
  - Group entries into **New**, **Improved** and **Fixed**, each with an SF Symbol that exists on
    iOS 26 and macOS 26. A `platforms` value hides an entry where the feature isn't there.
  - Write short, plain-English summaries, and say where to find the feature or turn it on or off
    ("Settings › Connection › Picture in Picture"). Check the path against the code.
  - Credit a contributor by GitHub handle, with a link to the issue or pull request.
  - No screenshots needed. Never a Ko-fi or other donation link, never an AI attribution.
  - List only what ships in that build: leave out a pull request that isn't merged.
  - Check it with `-VantageWhatsNew` ([client.md](client.md), What's New).
- **App Store readiness**: `Vantage/PrivacyInfo.xcprivacy` declares UserDefaults (CA92.1), file
  timestamps (C617.1, 3B52.1: `FileTransferEngine`'s partials and user-picked files), disk space
  (E174.1: the free-space check before a receive), and system boot time (35F9.1: uptime clocks for
  latency); the widget's declares UserDefaults. Add a category whenever code starts using another
  required-reason API. `ITSAppUsesNonExemptEncryption = NO` (both Vantage configs): all crypto is
  Apple's (CryptoKit, CommonCrypto for the ARD login): authentication, integrity, and from 1.2 (9)
  the encryption of a local network session (`docs/app-store/export-compliance.md` has the reasoning;
  bundling a crypto library would change the answer).
  Casement Host can't be on the Mac App Store (unsandboxed, CGEvent injection); it ships as a
  notarized Developer ID download.
- **Releases and versions**: version numbers live only in the pbxproj (`MARKETING_VERSION` and
  `CURRENT_PROJECT_VERSION` per target; the client and widget share one pair, the host has its
  own) and a bump is its own commit ("Set build N for the App Store"). What's New above has its
  release and new `id` before the build is archived. The client ships through
  App Store Connect (one universal record for iOS, macOS and visionOS; TestFlight first): the
  listing, review notes, privacy answers, screenshot sets and the `asc` metadata files are in
  `docs/app-store/` (`README.md` is the index; `python3 -I docs/app-store/check-lengths.py`
  counts every limited field). Once the builds are processed, `scripts/submit-testflight.sh
  <version> <build> docs/app-store/testflight-<version>-build-<build>.txt` attaches What to Test
  and the external Testers group on all three platforms and submits each for Beta App Review,
  skipping (and printing the command for) any platform where an earlier build of the same version
  is still in beta review, which App Store Connect would refuse and can't withdraw; `--dry-run`
  only reports. Before submitting a version for App Store review, run `asc age-rating view` and
  answer any question Apple has added since the last submission: an unanswered one fails
  preflight (1.5 needed `datingAndRelationships` and `sharedLocation`; see
  `docs/app-store/age-rating.md`). Casement Host ships on GitHub Releases tagged `host-x.y`
  (notarized Mac DMG and zip plus the Windows Setup files and zips, with SHA-256 checksums; `v1.0` was the first). From
  1.4 a Windows release also needs its signed `windows-update.json` and `.sig` (see Updates in [windows-host.md](windows-host.md))
  and a Mac release its signed `appcast.xml`, which `scripts/make-mac-release.sh <version>` makes along with
  the DMG, zip and checksums (see Host updates in [mac-host.md](mac-host.md)). It notarizes with the App Store Connect API key in
  `ASC_PRIVATE_KEY_PATH`, `ASC_KEY_ID` and `ASC_ISSUER_ID` (`--throwaway` makes a test run of any version).
  The Windows files are built on the test PC; it uploads them to the draft `host-x.y` release with its
  own `gh release upload` (this Mac has no SSH key for the PC), and the draft's assets are downloaded
  and hashed once more before publishing (2026-12-12, Host 1.18).
  Device delivery logs go in `docs/testing/<date>.md`. `.github/workflows/issue-fix.yml`
  hands each new bug report (or an issue labelled `fix-this`) to Drew's "Bug report to draft
  PR" routine, which may open a draft PR from `fix/issue-<n>`; nothing there merges.
- **Casement Host's provisioning profile** (virtual HID, 2026-11-29): the host claims
  `com.apple.developer.hid.virtual.device` (virtual mouse and keyboard, Virtual HID in
  [input.md](input.md)) only when it's built with a Developer ID provisioning profile that grants
  it. That is a restricted entitlement: an app claiming it without a matching, unexpired profile for
  its certificate is killed by macOS at launch (measured: exit 137), and through the updater such a
  build would reach every installed host with no later update able to follow. So the key lives only
  in `VantageHost/VantageHost-VirtualHID.entitlements`, never in `VantageHost.entitlements` or the
  pbxproj (`scripts/lint.sh` refuses it there), and `scripts/make-mac-release.sh --hid-profile
  <file>` (or `CASEMENT_HOST_PROFILE`) applies it: before building, `scripts/check-host-profile.sh
  profile` checks the file is a CMS-signed profile for team 7BVMD7TA97's
  `me.drewlevinson.casement.host`, a Developer ID one (no device list), granting the entitlement, for
  the certificate that signs, and not expiring within a year (installed hosts stop launching when it
  expires); after the usual export the app is signed again (only the top level) with the profile
  embedded and the entitlement, app identifier and team added, and `check-host-profile.sh app` checks
  the embedded profile is that file and grants everything the signature claims. Without a profile the
  release is as before, and `check-host-profile.sh plain` fails it if it claims anything a profile
  must grant. Either way the signed app is then launched with `--launch-check` (it exits 0 before
  starting anything; a build macOS won't run is killed first). `--stop-before-notarizing` builds,
  signs and checks without notarization credentials, for trying the pipeline. **Getting the profile**
  (Drew, in the developer portal): Certificates, Identifiers & Profiles → Identifiers →
  `me.drewlevinson.casement.host` → Capabilities / Additional Capabilities → HID Virtual Device on
  (done 2026-11-29) → Save; then Profiles → + → Distribution → **Developer ID** → App ID
  `me.drewlevinson.casement.host` → the Developer ID Application certificate the script finds in the
  Keychain → name it "Casement Host Developer ID" → Generate → Download. Make it again after changing
  the App ID's capabilities or renewing that certificate. It holds no secret but isn't kept in the
  repository; the copy made 2026-11-29 expires 2044-11-24 and lives in the release folder outside the
  repo. A Debug build can't carry the key until the App ID also has "HID Virtual Device
  (development)" ticked; until then `scripts/sign-host-with-profile.sh` re-signs a copy for local tests.
  **The shared Keychain group** (Apple Account pairing, 2026-11-29, [connection.md](connection.md)):
  `keychain-access-groups` = `7BVMD7TA97.me.drewlevinson.casement.shared` is restricted on a Mac the
  same way, so it lives in the same profile-only file and the same scripts add it
  (`make-mac-release.sh` writes the array; `check-host-profile.sh profile` requires the profile to
  grant a group covering it, `app` that the signature claims it, `plain` still refuses it without a
  profile; `lint.sh` refuses it in `VantageHost.entitlements`). Developer ID profiles grant
  `7BVMD7TA97.*` by default (the 2026-11-29 one does), so no portal change was needed. The client
  lists the group in `Vantage.entitlements` and `VantageMac.entitlements` (its own group first, so
  existing items stay where they are); team-prefixed groups need no capability on the App ID, and
  automatic signing's profiles grant them. Before a release, check in Aside that the client's App
  Store profile still lists `keychain-access-groups` and that a TestFlight build reads an item a
  profile-signed host wrote (the device check in connection.md).
