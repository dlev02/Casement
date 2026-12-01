using Vantage.Host.Windows.DesktopHelper;

namespace Vantage.Host.Windows.Capture.VirtualDisplay;

/// <summary>
/// Casement Virtual Display, the driver package: where Setup puts it, what it's called, and the
/// one-time elevated install (<c>CasementHostService.exe install-display</c>, which Windows asks
/// permission for at the PC, as for Casement Host Service). See
/// <c>docs/research/windows-virtual-display.md</c> for how the package is built and signed.
/// </summary>
public static class VirtualDisplayInstall
{
    /// <summary>The folder beside the host's executable that holds the package.</summary>
    public const string PackageFolderName = "VirtualDisplay";

    /// <summary>The package's INF (with its <c>.dll</c> and <c>.cat</c> beside it).</summary>
    public const string InfName = "CasementVirtualDisplay.inf";

    /// <summary>
    /// The certificate the package is signed with, when it ships one: added to the PC's Trusted
    /// Publishers so Windows installs without asking again, and to Trusted Root only when it is
    /// self-signed. Removed again on uninstall.
    /// </summary>
    public const string CertificateName = "CasementVirtualDisplay.cer";

    /// <summary>The root-enumerated device's hardware id (the INF's).</summary>
    public const string HardwareId = @"Root\Casement\VirtualDisplay";

    /// <summary>Where the install notes what it added (certificate thumbprints), for uninstall.</summary>
    public const string RegistryKey = @"SOFTWARE\Casement\VirtualDisplay";

    /// <summary>The package beside <paramref name="hostFolder"/>'s executable, or null when this build has none.</summary>
    public static string? PackageInf(string hostFolder)
    {
        var inf = Path.Combine(hostFolder, PackageFolderName, InfName);
        return File.Exists(inf) ? inf : null;
    }

    /// <summary>Whether Casement's own driver is installed and running (its device interface is there).</summary>
    public static bool IsInstalled => VirtualDisplayDriver.IsPresent(VirtualDisplayProtocol.CasementInterface);

    /// <summary>
    /// Runs <c>CasementHostService.exe install-display</c> (or <c>uninstall-display</c>) from the
    /// host's folder as administrator. True when it finished; false when the prompt was declined
    /// or it failed (its log is <c>%ProgramData%\Casement Host Service\install-display.log</c>).
    /// </summary>
    public static Task<bool> RunElevatedAsync(string hostFolder, bool install) =>
        HelperInstall.RunElevatedAsync(hostFolder, install ? "install-display" : "uninstall-display");
}
