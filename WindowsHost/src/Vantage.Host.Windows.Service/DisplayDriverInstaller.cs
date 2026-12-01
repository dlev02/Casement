using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Cryptography.X509Certificates;
using System.Security.Principal;
using System.Text;
using Microsoft.Extensions.Logging;
using Microsoft.Win32;
using Vantage.Host.Windows.Capture.VirtualDisplay;

namespace Vantage.Host.Windows.Service;

/// <summary>
/// <c>install-display</c> and <c>uninstall-display</c>, run elevated by Casement Host (one UAC
/// prompt at the PC): puts Casement Virtual Display, the indirect display driver package Setup
/// ships in <c>VirtualDisplay\</c> beside the host, into Windows' driver store and creates its one
/// root-enumerated device, the way <c>devcon install</c> does; and takes all of it away again.
/// Exit code 0 means done. The driver is user-mode (UMDF IddCx) and Casement Host only ever talks
/// to it through its device interface.
/// </summary>
internal static class DisplayDriverInstaller
{
    /// <summary>The Display device class, {4d36e968-e325-11ce-bfc1-08002be10318}.</summary>
    private static readonly Guid DisplayClass = new("4d36e968-e325-11ce-bfc1-08002be10318");

    public static int Install(ILogger log)
    {
        if (!IsElevated()) return Fail(log, "install-display must run as administrator");
        if (VirtualDisplayInstall.PackageInf(AppContext.BaseDirectory) is not { } inf)
            return Fail(log, $"no {VirtualDisplayInstall.PackageFolderName}\\{VirtualDisplayInstall.InfName} beside {Environment.ProcessPath}");
        log.LogInformation("installing {Inf}", inf);

        var trusted = TrustPublisher(log, Path.Combine(Path.GetDirectoryName(inf)!, VirtualDisplayInstall.CertificateName));

        var published = new StringBuilder(260);
        if (!SetupCopyOEMInfW(inf, null, SpostPath, 0, published, published.Capacity, out _, 0))
            return Fail(log, $"Windows didn't take the driver package ({Marshal.GetLastPInvokeError()}: {new Win32Exception(Marshal.GetLastPInvokeError()).Message})");
        log.LogInformation("driver package in the store as {Name}", published);

        if (!DeviceExists(log) && !CreateDevice(log)) return Fail(log, "couldn't create the virtual display device");
        if (!UpdateDriverForPlugAndPlayDevicesW(0, VirtualDisplayInstall.HardwareId, inf, InstallFlagForce, out var reboot))
            return Fail(log, $"Windows didn't install the driver on its device ({Marshal.GetLastPInvokeError()})");

        using (var key = Registry.LocalMachine.CreateSubKey(VirtualDisplayInstall.RegistryKey))
        {
            key.SetValue("Certificates", trusted.ToArray(), RegistryValueKind.MultiString);
        }
        log.LogInformation("installed{Reboot}", reboot ? "; Windows wants a restart" : "");
        return 0;
    }

    public static int Uninstall(ILogger log)
    {
        if (!IsElevated()) return Fail(log, "uninstall-display must run as administrator");
        var published = RemoveDevices(log);
        foreach (var name in published)
        {
            if (SetupUninstallOEMInfW(name, SuoiForceDelete, 0)) log.LogInformation("removed {Name} from the driver store", name);
            else log.LogWarning("couldn't remove {Name} from the driver store ({Error})", name, Marshal.GetLastPInvokeError());
        }

        using (var key = Registry.LocalMachine.OpenSubKey(VirtualDisplayInstall.RegistryKey))
        {
            if (key?.GetValue("Certificates") is string[] thumbprints) Untrust(log, thumbprints);
        }
        Registry.LocalMachine.DeleteSubKeyTree(VirtualDisplayInstall.RegistryKey, throwOnMissingSubKey: false);
        log.LogInformation("uninstalled");
        return 0;
    }

    /// <summary>
    /// Adds the package's certificate to Trusted Publishers (and, only when it is self-signed, to
    /// Trusted Root, which a self-signed publisher needs). Returns "store:thumbprint" for each added.
    /// </summary>
    private static List<string> TrustPublisher(ILogger log, string certificateFile)
    {
        var added = new List<string>();
        if (!File.Exists(certificateFile)) return added; // signed by a publisher Windows already trusts
        using var certificate = X509CertificateLoader.LoadCertificateFromFile(certificateFile);
        var stores = certificate.SubjectName.RawData.AsSpan().SequenceEqual(certificate.IssuerName.RawData)
            ? new[] { StoreName.TrustedPublisher, StoreName.Root }
            : [StoreName.TrustedPublisher];
        foreach (var name in stores)
        {
            using var store = new X509Store(name, StoreLocation.LocalMachine);
            store.Open(OpenFlags.ReadWrite);
            if (store.Certificates.Find(X509FindType.FindByThumbprint, certificate.Thumbprint, validOnly: false).Count > 0) continue;
            store.Add(certificate);
            added.Add($"{name}:{certificate.Thumbprint}");
            log.LogInformation("trusted {Subject} in {Store}", certificate.Subject, name);
        }
        return added;
    }

    private static void Untrust(ILogger log, string[] entries)
    {
        foreach (var entry in entries)
        {
            var parts = entry.Split(':', 2);
            if (parts.Length != 2 || !Enum.TryParse<StoreName>(parts[0], out var name)) continue;
            using var store = new X509Store(name, StoreLocation.LocalMachine);
            store.Open(OpenFlags.ReadWrite);
            foreach (var certificate in store.Certificates.Find(X509FindType.FindByThumbprint, parts[1], validOnly: false))
            {
                store.Remove(certificate);
                log.LogInformation("no longer trusting {Subject} in {Store}", certificate.Subject, name);
                certificate.Dispose();
            }
        }
    }

    private static bool DeviceExists(ILogger log)
    {
        var found = false;
        ForEachDevice((set, data) =>
        {
            found = true;
            return false;
        });
        if (found) log.LogInformation("the virtual display device already exists");
        return found;
    }

    /// <summary>Creates <c>ROOT\DISPLAY\n</c> with the driver's hardware id, as <c>devcon install</c> does.</summary>
    private static unsafe bool CreateDevice(ILogger log)
    {
        var classGuid = DisplayClass;
        var set = SetupDiCreateDeviceInfoList(ref classGuid, 0);
        if (set == InvalidHandle) return false;
        try
        {
            var data = new SpDevinfoData { Size = (uint)sizeof(SpDevinfoData) };
            if (!SetupDiCreateDeviceInfoW(set, "Display", ref classGuid, null, 0, DicdGenerateId, ref data))
            {
                log.LogError("SetupDiCreateDeviceInfo failed ({Error})", Marshal.GetLastPInvokeError());
                return false;
            }
            var ids = Encoding.Unicode.GetBytes(VirtualDisplayInstall.HardwareId + "\0\0");
            if (!SetupDiSetDeviceRegistryPropertyW(set, ref data, SpdrpHardwareId, ids, (uint)ids.Length))
            {
                log.LogError("setting the hardware id failed ({Error})", Marshal.GetLastPInvokeError());
                return false;
            }
            if (!SetupDiCallClassInstaller(DifRegisterDevice, set, ref data))
            {
                log.LogError("registering the device failed ({Error})", Marshal.GetLastPInvokeError());
                return false;
            }
            log.LogInformation("created the virtual display device");
            return true;
        }
        finally
        {
            SetupDiDestroyDeviceInfoList(set);
        }
    }

    /// <summary>Removes every device with the driver's hardware id; returns the driver store names (<c>oemN.inf</c>) they used.</summary>
    private static List<string> RemoveDevices(ILogger log)
    {
        var published = new List<string>();
        ForEachDevice((set, data) =>
        {
            if (DriverInf(set, data) is { } name && !published.Contains(name, StringComparer.OrdinalIgnoreCase)) published.Add(name);
            if (DiUninstallDevice(0, set, ref data, 0, out _)) log.LogInformation("removed the virtual display device");
            else log.LogWarning("couldn't remove the virtual display device ({Error})", Marshal.GetLastPInvokeError());
            return true;
        });
        return published;
    }

    /// <summary>Calls <paramref name="visit"/> for each Display-class device (present or not) with the driver's hardware id, until it returns false.</summary>
    private static unsafe void ForEachDevice(Func<nint, SpDevinfoData, bool> visit)
    {
        var classGuid = DisplayClass;
        var set = SetupDiGetClassDevsW(ref classGuid, null, 0, 0);
        if (set == InvalidHandle) return;
        try
        {
            for (uint index = 0; ; index++)
            {
                var data = new SpDevinfoData { Size = (uint)sizeof(SpDevinfoData) };
                if (!SetupDiEnumDeviceInfo(set, index, ref data)) return;
                if (HardwareIds(set, data).Contains(VirtualDisplayInstall.HardwareId, StringComparer.OrdinalIgnoreCase) && !visit(set, data)) return;
            }
        }
        finally
        {
            SetupDiDestroyDeviceInfoList(set);
        }
    }

    private static string[] HardwareIds(nint set, SpDevinfoData data)
    {
        var buffer = new byte[2048];
        if (!SetupDiGetDeviceRegistryPropertyW(set, ref data, SpdrpHardwareId, out _, buffer, (uint)buffer.Length, out var size)) return [];
        return Encoding.Unicode.GetString(buffer, 0, (int)Math.Min(size, (uint)buffer.Length)).Split('\0', StringSplitOptions.RemoveEmptyEntries);
    }

    /// <summary>The device's driver key's <c>InfPath</c>: the package's name in the driver store.</summary>
    private static string? DriverInf(nint set, SpDevinfoData data)
    {
        var key = SetupDiOpenDevRegKey(set, ref data, DicsFlagGlobal, 0, DiregDrv, KeyRead);
        if (key == InvalidHandle) return null;
        using var handle = new Microsoft.Win32.SafeHandles.SafeRegistryHandle(key, ownsHandle: true);
        using var driverKey = RegistryKey.FromHandle(handle);
        return driverKey.GetValue("InfPath") as string;
    }

    private static bool IsElevated()
    {
        using var identity = WindowsIdentity.GetCurrent();
        return new WindowsPrincipal(identity).IsInRole(WindowsBuiltInRole.Administrator);
    }

    private static int Fail(ILogger log, string message)
    {
        log.LogError("{Message}", message);
        return 1;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct SpDevinfoData
    {
        public uint Size;
        public Guid ClassGuid;
        public uint DevInst;
        public nuint Reserved;
    }

    private static readonly nint InvalidHandle = -1;
    private const uint SpostPath = 1, SuoiForceDelete = 1, InstallFlagForce = 1, DicdGenerateId = 1, SpdrpHardwareId = 1, DifRegisterDevice = 0x19;
    private const uint DicsFlagGlobal = 1, DiregDrv = 2, KeyRead = 0x20019;

    [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetupCopyOEMInfW(string source, string? mediaLocation, uint mediaType, uint style, StringBuilder destination, int destinationSize,
                                                out uint requiredSize, nint destinationComponent);

    [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetupUninstallOEMInfW(string infName, uint flags, nint reserved);

    [DllImport("setupapi.dll", SetLastError = true)]
    private static extern nint SetupDiCreateDeviceInfoList(ref Guid classGuid, nint parent);

    [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern nint SetupDiGetClassDevsW(ref Guid classGuid, string? enumerator, nint parent, uint flags);

    [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetupDiCreateDeviceInfoW(nint set, string name, ref Guid classGuid, string? description, nint parent, uint flags,
                                                        ref SpDevinfoData data);

    [DllImport("setupapi.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetupDiSetDeviceRegistryPropertyW(nint set, ref SpDevinfoData data, uint property, byte[] buffer, uint size);

    [DllImport("setupapi.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetupDiGetDeviceRegistryPropertyW(nint set, ref SpDevinfoData data, uint property, out uint type, byte[] buffer, uint size,
                                                                 out uint required);

    [DllImport("setupapi.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetupDiCallClassInstaller(uint function, nint set, ref SpDevinfoData data);

    [DllImport("setupapi.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetupDiEnumDeviceInfo(nint set, uint index, ref SpDevinfoData data);

    [DllImport("setupapi.dll", SetLastError = true)]
    private static extern nint SetupDiOpenDevRegKey(nint set, ref SpDevinfoData data, uint scope, uint profile, uint keyType, uint access);

    [DllImport("setupapi.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetupDiDestroyDeviceInfoList(nint set);

    [DllImport("newdev.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool UpdateDriverForPlugAndPlayDevicesW(nint parent, string hardwareId, string infPath, uint flags,
                                                                  [MarshalAs(UnmanagedType.Bool)] out bool rebootRequired);

    [DllImport("newdev.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DiUninstallDevice(nint parent, nint set, ref SpDevinfoData data, uint flags, [MarshalAs(UnmanagedType.Bool)] out bool rebootRequired);
}
