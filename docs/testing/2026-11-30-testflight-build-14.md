# Casement 1.3 (14) — TestFlight and App Store

## Release source

The client and widget use version 1.3, build 14, built from `fb444df` (PR #31). Pairs with
[Casement Host 1.12](2026-11-30-host-1.12.md) published the same day.

## Archives and uploads

Release archives built with Xcode 27.2 and uploaded with `asc xcode export --wait`, the same
script as build 13 (`~/Developer/Casement-Releases/1.3-14/`). Each archive's bundle ID, version and
build were read back before export.

| Platform | Build ID | State |
| --- | --- | --- |
| iPhone / iPad | `5b6d326c-8fa6-4a4d-b915-d44a88a37841` | VALID |
| macOS | `585ee3fa-7878-4f70-ada0-6b60a1362f77` | VALID |
| visionOS | `f49eaa4c-fb94-46fc-aac7-5de6106a7a82` | VALID |

## TestFlight

`scripts/submit-testflight.sh 1.3 14 docs/app-store/testflight-1.3-build-14.txt` set
[What to Test](../app-store/testflight-1.3-build-14.txt), added the external Testers group and
submitted each build: iPhone / iPad and visionOS went straight to `IN_BETA_TESTING`, macOS to
`WAITING_FOR_BETA_REVIEW`.

## App Store

The App Store had 1.1 on all three platforms. Version 1.3 was created on each (copied from 1.1,
release type After Approval, copyright 2026 Drew Levinson), the metadata in
`docs/app-store/metadata/version/1.3/en-US.json` pushed (a read-back dry run found no differences),
the review notes replaced with `review-notes.txt`, build 14 attached, and each submitted for review:

| Platform | Version ID | Submission |
| --- | --- | --- |
| iOS | `b23ee422-cdba-40b5-9e81-798417e592fd` | `be9348cd-0e47-4867-8f2a-594cf3ff0f5a` |
| macOS | `34d89500-e529-4b7b-8a7c-86a9d5f09e5a` | `00533cd4-67a7-4f55-97c0-a5cc583f159f` |
| visionOS | `98700b96-27a4-4ea9-8416-4e60415d917e` | `344529a4-e824-4aad-90d7-e4b7d0fa081e` |

`asc validate` reported no blocking issue on iOS before submitting. Screenshots and the review
contact carried over from 1.1; the walkthrough videos attached to 1.1's review details did not, and
can't be downloaded through the API, so the review notes now say they went with 1.1 and offer to
send them again.

## Proof boundaries

The uploaded Release builds have not been installed on real hardware. Automatic unlocking, the PC's
return from a parked Remote Desktop session and the file-name check have only run in the simulator
and in unit tests.
