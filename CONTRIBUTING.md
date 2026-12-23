# Contributing

Thanks for your interest in Casement. Bug reports, ideas, and pull requests are all welcome.

## Reporting bugs and ideas

[Open an issue](https://github.com/dlev02/Casement/issues/new/choose) using the bug report or feature request form. For connection problems, include whether Tailscale shows both devices as connected. For security problems, see [SECURITY.md](SECURITY.md) instead.

## Pull requests

1. Read [`CLAUDE.md`](CLAUDE.md) and the guide in [`docs/guide`](docs/guide) for the area you're changing. Together they're the engineering guide for the whole project: architecture, conventions, debug flags, and the decisions behind them. The research notes in [`docs/research`](docs/research/README.md) back the trickier parts.
2. Keep each pull request to one change, and describe what it does for someone using the app.
3. Run `scripts/install-git-hooks.sh` once, so each commit and push is checked against the repo's rules, and read [`CODING_STANDARDS.md`](CODING_STANDARDS.md), the standard reviews hold a change to. Run `scripts/check.sh` before you open it (it runs both Swift test suites and builds the host, iOS, visionOS when available, and macOS clients). Also run the check for any extra area you touch:
   - `WindowsHost/`: `dotnet test --solution Vantage.Windows.slnx` from `WindowsHost/`.
   - `GuestRelay/` or the browser viewer: `node Tests/GuestHandshake/viewer.mjs` and `dotnet build GuestRelay/GuestRelay.csproj --configuration Release`.
   - `CasementMic/`: `make all && make test-asan && make test-tsan` from `CasementMic/`.
4. If you change a wire message, update both the Swift and the C# golden vectors (see "Golden vectors" in [`docs/guide/windows-host.md`](docs/guide/windows-host.md)).
5. Casement spans the Mac host (plus `CasementMic/`), Windows host, iPad, iPhone, Apple Watch (`VantageWatch/`), Mac client, visionOS, and external displays (1×, 2×, and 3× scales). Check shared client or model changes against all of them and mention in your pull request which combinations you tested.
6. For keyboard, pointer, or modifier changes, check both client and host state on Mac and Windows, including missing key-up events and interrupted system shortcuts.
7. New toggles that remap or intercept existing shortcuts should default to off (opt-in) unless the original shortcut can never reach the remote computer cleanly without breaking normal usage.
8. If you open multiple related pull requests, keep them either independent or cleanly stacked on the same base rather than duplicating helper files with different behavior.
9. Maintainers are happy to help with release notes, Help & FAQ wording, and follow-up polish.

## Licensing of contributions

Casement is licensed under the [GPL-3.0](LICENSE). By submitting a contribution, you agree that:

- It's your own work, or you have the right to submit it.
- It's licensed under the GPL-3.0, like the rest of the project.
- Drew Levinson may also distribute it as part of Casement through app stores, such as Apple's App Store, whose terms add restrictions that the GPL alone wouldn't allow.

The last point keeps the free App Store version possible. It doesn't change your rights, or anyone else's, under the GPL.
