# Casement 1.3 (12) — TestFlight

## Release source

The client and widget use version 1.3, build 12, built from `4eb53e7` on `main` (after merging pull
request #26). Pairs with [Casement Host 1.10](2026-11-29-host-1.10.md) published the same day.

## Archives and uploads

Release archives built with Xcode 27.2, signed with the App Store Connect API key (`326HWBKSV6`),
and uploaded with `asc xcode export --wait`. Each archive's bundle ID (`me.drewlevinson.casement`),
version (`1.3`), and build (`12`) were read back before export.

| Platform | Build ID | State |
| --- | --- | --- |
| iPhone / iPad | `49db64f5-4cb3-45da-8c0c-93801d39c613` | VALID |
| macOS | `640b36ef-3367-4694-9c69-062853ceb002` | VALID |
| visionOS | `bd30e01c-c9c5-4879-8882-f260c46d9347` | VALID |

Archives are in `~/Library/Developer/Xcode/Archives/2026-11-29/`, and the release script and logs
are in `~/Developer/Casement-Releases/1.3-12/`.

## Portal

- [What to Test](../app-store/testflight-1.3-build-12.txt) (`en-US`) is attached to all three builds.
- **Internal** group: `IN_BETA_TESTING` on all three platforms (live now).
- **Testers** (external) group: attached on all three platforms. The first Beta App Review submit
  returned "Another build in the same train is already in beta review" because build 11 was still
  waiting for review. App Store Connect can't withdraw a beta submission, so build 11 was expired on
  all three platforms and build 12 submitted; all three are `WAITING_FOR_BETA_REVIEW`. Nothing was
  submitted to App Review.

## Proof boundaries

Before uploading, CI (`rules`, `apple`, `windows`), `VantageCore` tests (103), root Swift tests
(213), `scripts/lint.sh`, and all four Xcode targets passed. The uploaded Release builds have not
yet been installed on real hardware; key device checks are listed in
[What to Test](../app-store/testflight-1.3-build-12.txt) (virtual display fit on iPad and portrait
iPhone, iPad keyboard dismiss + Apps rail taps, Direct Touch one-finger scroll, grouped Control
Strip pills, keyboard viewport minimap, Face ID first-tap unlock, custom photo covers, iCloud sync,
and another VPN disconnecting Tailscale).
