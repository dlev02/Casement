# A virtual display for Casement Host on Windows

Researched 2026-11-30 for the left and right bars an 11" iPad Pro (1210 × 834 points at 2×,
2420 × 1668 px, 1.451:1) shows when it streams a 16:9 PC. Sources are listed at the end; anything
not yet run on a PC is marked **unverified**.

## The problem

`DisplayModes.Choose` can only pick a mode the monitor lists. A 16:9 4K monitor (the test PC's
ASUS PG32UCDM) lists nothing near 1.451, so an 11" iPad gets 2048 × 1536 (4:3): 91.9 % of its
screen, with bars left and right. Windows App (Remote Desktop) fills the iPad because its session
is a display Windows makes at the device's exact pixels (`RdpCoreTS` event 168 on the test PC:
2420 × 1570 for an iPad). The Mac host does the same with its own virtual display. Two ways exist
to give a PC that shape.

## Verdict

**An Indirect Display Driver (IddCx, user-mode), Casement's own build of SudoVDA, installed once
from Settings › Display, with the monitor-mode fitter kept as the fallback. No NVAPI.**

| | IddCx virtual display | NVIDIA custom resolution (NVAPI) |
| --- | --- | --- |
| Exact shape (2420 × 1668, portrait, any phone) | Yes: the driver takes any size per request | Only modes the monitor's scaler accepts; the PC's own screen shows it letterboxed |
| GPUs | Any (IddCx renders on a chosen adapter) | NVIDIA only; AMD and Intel would each need their own SDK |
| PG32UCDM at 4K 240 Hz (DSC) | Unaffected: never touches the cable | **Blocked**: custom resolutions are greyed out while DSC is active |
| The PC's own monitor | Untouched (stays at its mode) | Switches mode while the device is connected |
| Install | One-time driver install (one UAC prompt), like Casement Host Service | None |
| Crash safety | The driver's watchdog removes the display 3 s after the host stops pinging | A changed mode stays until Windows or the host puts it back |

NVAPI would be dead code on Drew's monitor and on every DSC monitor (most 4K high-refresh panels),
NVIDIA-only everywhere else, and still flaky where it is allowed (below). It is not worth
maintaining beside or instead of the driver. A person who adds a custom resolution by hand
(NVIDIA Control Panel, AMD Software, CRU) already gets it: the fallback lists it and
`DisplayModes.Choose` takes an exact-shape mode at its own refresh rate
(`DisplayModesTests.AModeOfTheViewportsExactShapeWinsAtItsOwnRefreshRate`).

## Approach 1: an Indirect Display Driver

### What it is

IddCx (the Indirect Display class extension, Windows 10 1607+) lets a UMDF 2 driver add monitors
that Windows treats as real: they appear in Display settings, take a mode and scale, can be the
main display, and are captured by Windows.Graphics.Capture and Desktop Duplication like any other.
Sunshine, Apollo, Parsec and Virtual Display Driver all use one for the same reason. Microsoft's
`IndirectDisplay` sample (MIT) is the common ancestor.

### Candidates

| Driver | Licence | Signing (2026) | Control from Casement Host |
| --- | --- | --- | --- |
| **SudoVDA** (SudoMaker; ships with Apollo) | "MIT and CC0 or Public Domain" for SudoMaker's changes, MIT for Microsoft's sample and MTT's code: GPL-3.0 compatible | Apollo and `sunshine-vdisplay` (GPL-3.0) install it with its own certificate added to the PC's stores | **IOCTLs**: add a monitor of any width × height × Hz with a GUID, remove it by GUID, ping a watchdog, set the render GPU, read the protocol version. Exactly the Mac host's per-session model |
| Virtual Display Driver (VirtualDrivers, "MTT") | MIT | Signed through SignPath Foundation (an OV certificate, not Microsoft) | A named pipe and an XML settings file: a new resolution means editing the file and reloading the driver, which takes every virtual monitor down |
| Parsec VDD | Parsec's own driver; `nomi-san/parsec-vdd` is an MIT wrapper around Parsec's binary | Signed by Parsec | IOCTLs, but the driver isn't Casement's to redistribute: no licence we found grants it |
| Our own from Microsoft's sample | MIT | Ours to arrange | Whatever we write; SudoVDA is that work already done |

SudoVDA wins: permissive licence, a control interface that is already the right shape, a watchdog
for crash safety, and a fork of it is fully Casement's to build and sign. Its header pins the
protocol (`Common/Include/sudovda-ioctl.h`, protocol 0.2.1 at commit `a4b09fa`, 2025-04-14).

### Signing on Windows 11 24H2 and 25H2

- **Kernel-mode drivers** need Microsoft's signature since Windows 10 1607 with Secure Boot on
  (Driver Signing Policy). An IddCx driver is user-mode (UMDF), so this rule is not the one that
  applies, but see ARM64 below.
- **x64, UMDF**: the driver package's catalog must be signed by a certificate that chains to a root
  the PC trusts; with the publisher also in Trusted Publishers, Windows installs it without asking.
  Field evidence: Apollo and `sunshine-vdisplay` install SudoVDA on stock Windows 11 by adding its
  certificate to Trusted Root and Trusted Publishers, with Secure Boot on and no test signing; VDD
  installs with its SignPath signature. `bcdedit /set testsigning on` is never needed on x64.
- **Unverified on x64 with Memory Integrity (HVCI) on**: on ARM64 the driver store refuses any
  catalog that isn't Microsoft-rooted "and Code Integrity is enforced" (setupapi log in VDD issue
  #465, SignPath chain fully trusted, 2026-10-20). Whether an x64 PC with Memory Integrity on
  applies the same rule is the first thing to check on the PC (Windows Security › Device security ›
  Core isolation). If it does, the only route is Microsoft attestation signing.
- **ARM64**: Microsoft attestation signing only (Partner Center, which needs an EV code-signing
  certificate, a yearly cost: Drew's decision). Until then an ARM64 PC keeps the monitor-mode
  fitter; the host needs no change, since it falls back whenever no driver answers.
- **WHQL** (HLK test passes) is not required for any of this; attestation is enough for client
  Windows.

How Casement signs its build, best first:

1. **SignPath Foundation** (free code signing for open-source projects; VDD uses it). GPL-3.0
   qualifies; SignPath signs what a public CI build produced, so the driver is built in GitHub
   Actions. No root is added to anyone's PC; the package ships its leaf certificate
   (`CasementVirtualDisplay.cer`) only so install can add it to Trusted Publishers and Windows
   doesn't ask a second time.
2. **A self-signed certificate** with only the Code Signing usage, its key kept off the repo and
   out of CI logs (like the Sparkle key). Install adds it to Trusted Root and Trusted Publishers and
   uninstall removes both. Its weakness: whoever holds the key can sign code every such PC trusts,
   so this is a stopgap for Drew's own PCs, not for public releases.
3. **Microsoft attestation**: needed for ARM64 (and x64 if Memory Integrity blocks 1 and 2).

### How Casement Host drives it (built, `WindowsHost/src/Vantage.Host.Windows.Platform/Capture/VirtualDisplay/`)

- `VirtualDisplayPlan` (pure): the viewport's points × scale, each side even, the long side held
  to 5120 px and the short side at least 720 px; 120 Hz (60 when the device asks for 60 or less);
  the scale from `DisplayScales.Choose`, which now reads its 1024 × 720-point floor as long side ×
  short side so portrait displays work; a monitor GUID hashed from the shape and rate (Windows
  keeps one set of settings per shape, as the Mac host's product number does). 11" iPad:
  2420 × 1668 at 200 %; iPhone portrait: 1206 × 2622 at 150 %.
- `VirtualDisplayProtocol` (pure): the IOCTL codes and byte layouts of `sudovda-ioctl.h`, and the
  two device interfaces it looks for: Casement's own fork's
  (`{225780ba-9eab-472c-bd69-273d70bc857d}`) first, then SudoVDA's
  (`{e5bcc234-1e0c-418a-a0d4-ef8b7501414d}`), so an Apollo install works too and the host side can
  be tested on the PC before Casement's build exists.
- `VirtualDisplayDriver`: `CM_Get_Device_Interface_List`, `CreateFile`, `DeviceIoControl`; refuses
  a driver whose protocol isn't 0.2.x.
- `VirtualDisplayTopology`: finds the new monitor's `\\.\DISPLAYn` through `QueryDisplayConfig`,
  sets its mode (`ChangeDisplaySettingsEx(CDS_FULLSCREEN)`, never saved), makes it main by moving
  every source so it sits at 0, 0 (`SetDisplayConfig` without `SDC_SAVE_TO_DATABASE`), and sets
  its scale. By default physical monitors keep their windows. The [Windows guide](../guide/windows-host.md) covers virtual-only mode.
- `VirtualDisplayFitter` (`IDisplayFitter`): adds, waits ≤ 5 s for Windows to turn the monitor on,
  shows it, then removes the previous one (a rotation is make-before-break); the same shape is
  `Unchanged`; another device is `Busy`; restore removes it, and Windows puts back the arrangement
  it keeps for the monitors left. It pings the watchdog every second while a display is up, so a
  crash normally loses the display within 3 s. No driver, or any failure, falls back to the
  monitor-mode `DisplayFitter`, unchanged. `DisplayEnumerator` names the display "Casement Virtual"
  and marks it `isVirtual`.
- `DisplayChoice` stops waiting for the old main display to change size once a different display
  is main (that saved a second on every virtual fit).
- Install: Settings › Display › Virtual display › Install… runs
  `CasementHostService.exe install-display` elevated (`DisplayDriverInstaller`): trusts the
  package's certificate if it ships one, `SetupCopyOEMInf`, creates `ROOT\DISPLAY\n` with hardware
  id `Root\Casement\VirtualDisplay`, `UpdateDriverForPlugAndPlayDevices`; `uninstall-display`
  removes the device (`DiUninstallDevice`), the store package (`SetupUninstallOEMInf` with the
  device's `InfPath`) and the certificates it added (noted in `HKLM\SOFTWARE\Casement\VirtualDisplay`).
  Uninstalling Casement Host runs it too.

### Behaviour notes for the PC check

- The driver picks the GPU with the most memory to render on unless told otherwise
  (`SET_RENDER_ADAPTER`): the RTX 5070 Ti, which also encodes, so no copy between adapters. On a
  laptop with two GPUs it may pick the one the encoder doesn't use (**unverified**).
- SudoVDA sets up a hardware cursor on its monitors; Casement sends the pointer separately, so
  check that Windows.Graphics.Capture's picture and the pointer shape both still behave.
- SudoVDA's device lets anyone in the session open it (`(A;;GRGW;;;WD)`): any local program could
  add or remove virtual monitors, nothing more. The fork narrows it to interactive users.
- The watchdog is the driver's, not per client: another program pinging it (Apollo) keeps
  Casement's display alive too. In virtual-only mode this can leave local screens dark after a crash.
- HDR is off (SDR 8-bit unless `sdrBits` is set), which is what the encoder wants.

## Approach 2: NVAPI custom resolutions

- `NvAPI_DISP_TryCustomDisplay` and `NvAPI_DISP_SaveCustomDisplay` add a timing to one GPU output.
  NVIDIA's own forum (2026-04-30, RTX A400) reports it returning `NVAPI_ERROR` unless the same
  resolution was first added in NVIDIA Control Panel; earlier threads (2019–2023) report the same
  and are unanswered.
- **DSC**: with Display Stream Compression active, NVIDIA Control Panel's Customize button is
  greyed out and the driver "does not allow specific DSC customization" (NVIDIA forum moderator,
  2023). The PG32UCDM at 3840 × 2160 240 Hz over DisplayPort 1.4 runs with DSC, as does nearly every
  4K high-refresh monitor; the API path goes through the same driver policy. Dropping to a refresh
  rate without DSC to make room for a custom mode would cost the person their 240 Hz.
- Even where it works, the monitor's scaler must accept the timing (many reject non-EDID timings
  with "out of range"), and the PC's own screen shows the device's shape letterboxed.
- AMD (ADL / ADLX custom resolutions) and Intel (IGCL) would each need their own code with the same
  monitor-side limits; neither was tested.

## Remaining steps on the PC

1. **Host side, today**: install SudoVDA (Apollo's installer, or `sunshine-vdisplay install-driver`),
   run the host from this branch, connect an 11" iPad with Fit Display on: the log should show
   `virtual display driver: SudoVDA, protocol 0.2.x` and `\\.\DISPLAYn is a virtual display at
   2420x1668 @ 120 Hz at 200%`, the iPad should fill edge to edge, the PG32UCDM should stay at
   3840 × 2160 240 Hz, and disconnecting should remove the display and make the monitor main again.
   Then: rotate the iPad (make-before-break), kill `VantageHost.exe` while connected (the display
   should vanish within ~3 s and the monitor be main again), and check Memory Integrity's state.
2. **The fork** (`WindowsHost/driver/README.md` has the exact edits): build Casement Virtual Display
   from SudoVDA `a4b09fa` with Visual Studio 2022 + the WDK (a GitHub Actions Windows runner has
   both; the test PC has no Visual Studio), sign it (SignPath Foundation application, or a
   self-signed code-signing certificate for Drew's own PCs), and put the package in
   `WindowsHost/driver/dist/<arch>/`, which `copy-virtual-display.ps1` copies into a build.
3. **Install from Settings**: Display › Virtual display › Install… (one UAC prompt), connect, then
   Remove… and check Device Manager, `pnputil /enum-drivers` and the certificate stores are clean.

## Sources

- Microsoft, Driver Signing Policy (updated 2025-07-18): learn.microsoft.com/windows-hardware/drivers/install/kernel-mode-code-signing-policy--windows-vista-and-later-
- Microsoft, IndirectDisplay sample: github.com/microsoft/Windows-driver-samples/tree/main/video/IndirectDisplay
- SudoMaker/SudoVDA README, `sudovda-ioctl.h`, `Driver.cpp`, `SudoVDA.inf` at `a4b09fa`: github.com/SudoMaker/SudoVDA
- VirtualDrivers/Virtual-Display-Driver LICENSE (MIT) and issue #465 (ARM64 signing, setupapi log): github.com/VirtualDrivers/Virtual-Display-Driver
- SignPath Foundation's VDD project page: signpath.org/projects/virtual-display-driver/
- Zayrick/sunshine-vdisplay (GPL-3.0, redistributes SudoVDA and installs its certificate): github.com/Zayrick/sunshine-vdisplay
- nomi-san/parsec-vdd (wrapper around Parsec's driver): github.com/nomi-san/parsec-vdd
- NVIDIA developer forum, "NvAPI_DISP_TryCustomDisplay works only after custom resolution added in Nvidia Control Panel" (2026-04-30) and "DSC in windows with embedded display" (2023-11)
- Unify, "NVIDIA Custom Resolution Greyed Out" (2025-04-25): custom resolutions need DSC off
