# Casement Virtual Display (the driver)

Casement Host gives a device a display of its own exact pixels through an Indirect Display Driver:
Casement's build of SudoVDA (SudoMaker, MIT and CC0; Microsoft's IndirectDisplay sample, MIT). Why
this driver, how Windows signing works for it, and what Casement Host does with it are in
[`docs/research/windows-virtual-display.md`](../../docs/research/windows-virtual-display.md).

The host already speaks the driver's protocol (`src/Vantage.Host.Windows.Platform/Capture/VirtualDisplay/`)
and also finds an installed SudoVDA (Apollo's), so it can be tried before this build exists.

## Make the fork

Start from SudoVDA commit `a4b09fa2aa731a964d0cb5d139cb1e6240e4da12` (2025-04-14, protocol 0.2.1)
and change only these, so Casement's driver never collides with an Apollo install:

| Where | SudoVDA | Casement Virtual Display |
| --- | --- | --- |
| `sudovda-ioctl.h` `SUVDA_INTERFACE_GUID` | `{e5bcc234-1e0c-418a-a0d4-ef8b7501414d}` | `{225780ba-9eab-472c-bd69-273d70bc857d}` (`VirtualDisplayProtocol.CasementInterface`) |
| `sudovda-ioctl.h` `SUVDA_HARDWARE_ID` and the INF's models | `Root\SudoMaker\SudoVDA` | `Root\Casement\VirtualDisplay` (`VirtualDisplayInstall.HardwareId`) |
| INF file, catalog, DLL | `SudoVDA.inf`, `sudovda.cat`, `SudoVDA.dll` | `CasementVirtualDisplay.inf`, `.cat`, `.dll` (`VirtualDisplayInstall.InfName`) |
| INF `[Strings]` | SudoMaker, "SudoMaker Virtual Display Adapter" | "Casement", "Casement Virtual Display" |
| INF `DeviceGroupId`, `UmdfService` | `SudoVDAGroup`, `SudoVDA` | `CasementVirtualDisplayGroup`, `CasementVirtualDisplay` |
| INF device `Security` | `D:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;GRGW;;;WD)` | `D:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;GRGW;;;IU)` (interactive users, not everyone) |
| `Driver.cpp` registry key | `SOFTWARE\SudoMaker\SudoVDA` | `SOFTWARE\Casement\VirtualDisplay\Driver` |

Keep the IOCTL codes, the structures and `VDAProtocolVersion` exactly as they are (the host checks
for 0.2.x); keep SudoVDA's and Microsoft's licence notices in the source.

## Build and sign

1. Visual Studio 2022 with "Desktop development with C++" and the matching Windows Driver Kit, on a
   GitHub Actions `windows-2022` runner (it has both) or any PC with them. Build Release for x64
   (ARM64 too, but see signing). `stampinf` sets `DriverVer`.
2. Sign the catalog (`Inf2Cat`, then `signtool sign /fd SHA256 /tr <timestamp URL> /td SHA256`):
   - **SignPath Foundation** (free for open source, apply first): signs the CI build; ship the leaf
     certificate as `CasementVirtualDisplay.cer` so install adds it to Trusted Publishers.
   - **Self-signed, for Drew's own PCs only**: `New-SelfSignedCertificate -Type CodeSigningCert`
     (Code Signing usage only), keep the `.pfx` out of git (`*.pfx` is ignored) and export the
     public `.cer` beside the package; install then trusts it as a root too, and uninstall removes it.
   - **ARM64** needs Microsoft attestation signing (Partner Center, EV certificate): until then ARM64
     PCs fall back to the monitor's own modes.
3. Put `CasementVirtualDisplay.inf`, `.dll`, `.cat` (and `.cer`) in `driver/dist/<arch>/` (ignored
   by git). `scripts/publish.ps1` and `scripts/make-release.ps1` copy them into the host's
   `VirtualDisplay\` folder through `scripts/copy-virtual-display.ps1`; Settings › Display then shows
   Virtual display › Install….
