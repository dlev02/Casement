# Casement 1.3 (13) — TestFlight

## Release source

The client and widget use version 1.3, build 13, built from `9dc126b` on `main`. Pairs with
[Casement Host 1.11](2026-11-30-host-1.11.md) published the same day.

## Archives and uploads

Release archives built with Xcode 27.2, signed with the App Store Connect API key (`326HWBKSV6`),
and uploaded with `asc xcode export --wait`. Each archive's bundle ID (`me.drewlevinson.casement`),
version (`1.3`), and build (`13`) were read back before export.

| Platform | Build ID | State |
| --- | --- | --- |
| iPhone / iPad | `a61bddf7-abf8-4333-a058-0a697d3723ad` | VALID |
| macOS | `7c1168e8-9f80-4e90-a47f-b15998248f6c` | VALID |
| visionOS | `a0407794-71d9-43b5-9415-612b1d22eaf5` | VALID |

Archives are in `~/Library/Developer/Xcode/Archives/2026-11-30/`, and the release scripts and logs
are in `~/Developer/Casement-Releases/1.3-13/`.

## Portal

- [What to Test](../app-store/testflight-1.3-build-13.txt) (`en-US`) is attached to all three builds.
- **Internal** group: `IN_BETA_TESTING` on all three platforms. The group takes every build
  automatically, so adding it by hand is refused ("Cannot add internal group to a build").
- **Testers** (external) group: attached on all three platforms.
  - iPhone / iPad: submitted and approved at once; `IN_BETA_TESTING` for external testers.
  - macOS: submitted; `WAITING_FOR_BETA_REVIEW`.
  - visionOS: not submitted (`READY_FOR_BETA_SUBMISSION`). visionOS build 12 was still
    `IN_BETA_REVIEW`, and a second build in the same train is refused while one waits. Submit it
    once build 12's review finishes: `asc testflight review submit --build-id a0407794-71d9-43b5-9415-612b1d22eaf5 --confirm`.

Nothing was submitted to App Review.

## Proof boundaries

The uploaded Release builds have not been installed on real hardware. The device checks are listed
in [What to Test](../app-store/testflight-1.3-build-13.txt): Direct Touch cursor hiding, Sharp Text
and the 4:4:4 still, iPhone landscape and portrait framing and the three Display Sizes, one-finger
Direct Touch scrolling with Natural Scrolling off, trackpad acceleration, and the session panel and
Info polish.
