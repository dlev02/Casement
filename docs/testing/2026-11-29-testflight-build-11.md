# Casement 1.3 (11) — TestFlight

## Release source

The client and widget use version 1.3, build 11, built from `47bb79d` on `dlev/december-update`
(pull request #25, not yet merged). The two commits after it on the branch change only a test's
timing (`ff33a3a`) and the Mac host's release build (`6061438`), nothing the client compiles.
[Casement Host 1.9](2026-11-29-host-1.9.md) went out the same day; much of this build needs it.

## Archives and uploads

Release archives with Xcode 27.2, signed with the 326HWBKSV6 API key and uploaded with
`asc xcode export --wait`. Each archive's bundle ID, version and build were read back.

| Platform | Build ID | State |
| --- | --- | --- |
| iPhone / iPad | `bf468f66-76f0-4afb-a1cc-37ae9bad95a0` | VALID |
| macOS | `f912b540-486b-48ca-9820-3ed2b83c3a34` | VALID |
| visionOS | `dc17eeda-800b-4366-8b34-39a5f4f29ca4` | VALID |

Archives are in `~/Library/Developer/Xcode/Archives/2026-11-29/`, the script and logs in
`~/Developer/Casement-Releases/1.3-11/`. The archived iPhone app claims both Keychain groups, its own
and the shared one Apple Account pairing uses.

## Portal

- [What to Test](../app-store/testflight-1.3-build-11.txt) is on every build.
- Internal group: in testing. External Testers group: added and submitted to beta app review on all
  three platforms, waiting for review when this was written. Nothing was submitted to App Review.

## Proof boundaries

Before the upload, both Swift test suites (94 and 199), the Windows host's tests, lint, and the
iPhone, Vision Pro, Mac client and Mac host builds passed on the branch. CI's `apple` job failed once
on `47bb79d` on a test whose timing was too tight for the runner, and all three jobs passed on
`ff33a3a` and `6061438`. Four end-to-end runs on iPhone and iPad simulators against test hosts came before, each
followed by fixes.

The uploaded Release builds weren't installed, and nothing in this update has run on a real device.
The fourteen checks in What to Test are the list, the Tailscale rule first: connecting and pairing
with a code over Tailscale should work as before. One picture in the update log, 120 frames a
second, still needs a real ProMotion iPhone and a real Mac.
