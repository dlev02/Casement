# Metadata: one app record for iOS, macOS, and visionOS

The client is one target, `Vantage`, with one bundle id. In App Store Connect that is
**"Casement: Remote Desktop"**, app id `6821765234`, bundle id `me.drewlevinson.casement`
(registered as UNIVERSAL), SKU `CASEMENT2026`, primary language English (U.S.). The project still
builds `com.benjaminlevinson.vantage` until the rename lands; the first upload must use the new
bundle id. One record carries three platforms (iOS, macOS, visionOS) with universal purchase, free.
App-level fields (name, subtitle, privacy policy URL, categories, age rating, App Privacy, content
rights, price, availability) are shared. Each platform has its own App Store version (1.0) with its
own description, keywords, URLs, promotional text, copyright, review details, and screenshots, so
the version file below is pushed once per platform.

English (U.S.) only. The text uses U.S. spelling ("color"), unlike the README.

## Canonical files (asc layout)

| File | Fields |
| --- | --- |
| `metadata/app-info/en-US.json` | `name`, `subtitle`, `privacyPolicyUrl` |
| `metadata/version/1.3/en-US.json` | `description`, `keywords`, `marketingUrl`, `promotionalText`, `supportUrl`, `whatsNew` |

`whatsNew` is left out of 1.0 on purpose: App Store Connect does not take What’s New for an app’s first
version. The 1.3 canonical file (`metadata/version/1.3/en-US.json`) carries the current description,
promotional text, and a short What's New (the ten things people will notice, not the whole
[update log](../releases/1.3.md)).
When pushing 1.3 to a platform before its first public release, use a scoped copy with `whatsNew`
omitted; all three TestFlight builds get the full [What to Test](testflight-1.3-build-11.txt) notes.

App Store Connect can expose both live and editable App Information records. Resolve the
editable record with `asc apps info list`, then pass its explicit `--app-info` to metadata
commands. Read back a completed push with the same `--dry-run` command and require zero changes.

```sh
asc metadata validate --dir docs/app-store/metadata --output table
asc metadata validate --dir docs/app-store/metadata --check-urls   # once the repo is public
for p in IOS MAC_OS VISION_OS; do
  asc metadata push --app 6821765234 --version 1.0 --platform $p --dir docs/app-store/metadata --dry-run --output table
done
```

The README's "State in App Store Connect" section says what has been pushed.

## Name

**`Casement: Remote Desktop`** (24 of 30). On the device the app is just "Casement"; in the
description and everywhere else the product is "Casement", and the companion is "Casement Host".

Why the rename: a different developer's **"Porthole: Remote Desktop"** (TRD Ventures LLC,
`net.trdventures.porthole`, $9.99, Utilities, iPhone and iPad, getporthole.app) went live on
2026-09-29 and is also a Mac remote-desktop app that recommends Tailscale. Two remote-desktop apps
called Porthole would have invited user confusion and a 4.1 / 5.2 complaint. `naming.md` has the
shortlist and the checks behind Casement (a hinged window that opens outward). Get a professional
trademark clearance (USPTO plus EUIPO/UKIPO) before announcing.

"Remote Desktop" in the name puts the two most-searched words for this kind of app into the
most heavily weighted field, so neither is repeated in the subtitle or keywords.

## Subtitle

**`Control computers, privately`** (28 of 30). No word from the name (casement, remote, desktop).
It indexes "control" and "computers", and says the pitch (private, your own network). It's
app-level, so it shows on the iPhone, iPad, Mac, and Vision Pro listings alike: that's why it names
what you control rather than the device you control it from.

It used to be `Control Mac & PC, privately`. App Review rejected visionOS 1.1 (build 7) on
2026-11-11 under Guideline 5.2.5 for "terms for Mac in the app subtitle in an inappropriate
manner", although macOS 1.0 had passed with it. Keep Apple product names (Mac, iPad, iPhone,
Vision Pro) out of the name, subtitle and keywords; the description can say what it runs on and
connects to.

Alternative, counted by `check-lengths.py`: `Your computers, privately` (25).

## Promotional text (170)

> Control your Mac or Windows PC from iPhone, iPad, Mac, or Apple Vision Pro, over Tailscale, your home network, or your own VPN. Free, open source, no account.

158 characters. You can change it at any time without a new review.

## Keywords (100 bytes)

`screen,sharing,computer,access,viewer,anywhere,keyboard,mouse,trackpad,file,transfer,private,laptop`

99 bytes, 13 terms. How they were chosen:

- None repeats a word from the name or subtitle. Apple indexes those already, so "casement",
  "remote", "desktop", "control", "mac", and "pc" are left out. ("private" isn't "privately";
  keep it, since stemming isn't guaranteed.)
- No spaces after commas, and singular forms only (Apple matches plurals).
- No competitor names or trademarks (Screens, Jump, TeamViewer, AnyDesk, Tailscale, Windows,
  WireGuard, iPad, iPhone, Vision Pro), per Guideline 2.3.7.
- No "vnc" or "rdp": Casement doesn't speak either protocol, so they would be misleading (2.3.1).
- Changed from the Porthole draft: `control` moved to the subtitle; `mirror` dropped (searches for
  "screen mirror" mean phone-to-TV mirroring, the wrong audience); `anywhere` and `laptop` added
  ("access my laptop from anywhere").
- The same set goes to all three platforms. Per-platform tweaks are possible later (each
  platform's version has its own keywords): on the Mac, `window` for `trackpad`; on visionOS,
  `spatial` for `trackpad`.

## Description

The current text is in `metadata/version/1.3/en-US.json` (3,578 of 4,000; 1.0's is in
`metadata/version/1.0/`). Plain text, "•" bullets, no emoji, hype or em dashes. It names Casement Host and where to get it (`github.com/dlev02/Casement/releases`),
says it's free and open source, and contains no donation link. Notes:

- It names the Casement Host download and Tailscale up front, because the app does nothing without
  them (2.3.1 and 4.2.3).
- The same text goes to all three platforms, so the iPhone and iPad features are qualified
  ("iPhone and iPad: a session panel…"). 1.0's text also named widgets, which work only once the
  App Group entitlement is added for the new bundle id (see app-review.md, risk 6); 1.3's doesn't.
- 1.0's text didn't claim sync over iCloud, which needs the iCloud Key-Value Storage capability.
  Both client entitlements files carry it now, so 1.3's says shortcuts sync through iCloud.
- It ends with the trademark line from `TERMS.md`.

## What's New (1.0.1 onward; not used for 1.0)

> Welcome to Casement. Control your Mac or Windows PC from iPhone, iPad, Mac, and Apple Vision Pro, privately over your own Tailscale network.

For later releases, use the `release-notes` skill (plain-English, changelog style).

## URLs

| Field | Value | Where it's set |
| --- | --- | --- |
| Support URL | https://github.com/dlev02/Casement/issues | each platform's version localization |
| Marketing URL | https://github.com/dlev02/Casement | each platform's version localization |
| Privacy Policy URL | https://github.com/dlev02/Casement/blob/main/PRIVACY.md | app info localization (shared) |

The repo is private until just before submission, so all three return 404 today; they must load
signed out before you submit (`asc metadata validate --check-urls`). The app's About links must
use the same URLs (`Vantage/UI/SettingsScreen.swift`, `AppInfo`). Consider a support page with an
email address as well (app-review.md, risk 12).

## Copyright

`2026 Drew Levinson`, set on each platform's version (`asc versions update --copyright`). The Mac
`NSHumanReadableCopyright` already says "© 2026 Drew Levinson". The seller name the store shows
comes from the developer account, not this field.

## Categories

| | Category | Why |
| --- | --- | --- |
| Primary | **Utilities** | Where people look for remote-desktop and network tools: Screens 5, AnyDesk, Tailscale. It also matches `LSApplicationCategoryType = public.app-category.utilities` in the build. |
| Secondary | **Productivity** | Reaching your own computer's apps and files from anywhere. Jump Desktop, Windows App, and Splashtop pick Business, but Casement is personal and has no business features. |

## Character and byte counts

Run `python3 -I docs/app-store/check-lengths.py`. The output is in README.md.
