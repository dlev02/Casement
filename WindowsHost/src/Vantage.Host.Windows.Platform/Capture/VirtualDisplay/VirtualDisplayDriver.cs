using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Extensions.Logging;
using Microsoft.Win32.SafeHandles;

namespace Vantage.Host.Windows.Capture.VirtualDisplay;

/// <summary>An indirect display driver that adds and removes monitors on request.</summary>
public interface IVirtualDisplayDriver : IDisposable
{
    /// <summary>Which driver answered (for the log and Settings): "Casement Virtual Display" or "SudoVDA".</summary>
    string Name { get; }

    /// <summary>Adds a monitor of <paramref name="spec"/>'s shape (or finds the one with its GUID). Throws when the driver refuses.</summary>
    VirtualDisplayTarget Add(VirtualDisplaySpec spec);

    /// <summary>Removes the monitor with that GUID; false when the driver didn't have it.</summary>
    bool Remove(Guid monitorId);

    /// <summary>Tells the driver which GPU renders virtual monitors (DXGI adapter LUID); false if unsupported or refused.</summary>
    bool SetRenderAdapter(long adapterLuid) => false;

    /// <summary>Resets the driver's watchdog; false when the driver has gone (uninstalled, restarted).</summary>
    bool Ping();
}

/// <summary>
/// <see cref="IVirtualDisplayDriver"/> over the driver's device interface (<see cref="VirtualDisplayProtocol"/>):
/// found with <c>CM_Get_Device_Interface_List</c>, opened with <c>CreateFile</c> (the driver's
/// device allows anyone in the session to read and write it, so no elevation), driven with
/// <c>DeviceIoControl</c>. One handle for the host's life.
/// </summary>
public sealed class VirtualDisplayDriver : IVirtualDisplayDriver
{
    private readonly SafeFileHandle _handle;
    private readonly Lock _lock = new();

    private VirtualDisplayDriver(SafeFileHandle handle, string name)
    {
        _handle = handle;
        Name = name;
    }

    /// <inheritdoc />
    public string Name { get; }

    /// <summary>The installed driver that speaks this host's protocol, or null (none installed, or too old).</summary>
    public static VirtualDisplayDriver? Open(ILogger log)
    {
        foreach (var interfaceGuid in VirtualDisplayProtocol.Interfaces)
        {
            foreach (var path in InterfacePaths(interfaceGuid))
            {
                var handle = CreateFileW(path, GenericRead | GenericWrite, FileShareRead | FileShareWrite, 0, OpenExisting, 0, 0);
                if (handle.IsInvalid)
                {
                    log.LogWarning("virtual display driver at {Path} wouldn't open ({Error})", path, Marshal.GetLastPInvokeError());
                    handle.Dispose();
                    continue;
                }
                var name = interfaceGuid == VirtualDisplayProtocol.CasementInterface ? "Casement Virtual Display" : "SudoVDA";
                var driver = new VirtualDisplayDriver(handle, name);
                var version = driver.Control(VirtualDisplayProtocol.GetProtocolVersion, [], 4) is { } bytes ? VirtualDisplayProtocol.DecodeVersion(bytes) : null;
                if (version is { } v && VirtualDisplayProtocol.Speaks(v))
                {
                    log.LogInformation("virtual display driver: {Name}, protocol {Major}.{Minor}.{Incremental}", name, v.Major, v.Minor, v.Incremental);
                    return driver;
                }
                log.LogWarning("virtual display driver {Name} speaks protocol {Version}; this host needs {Major}.{Minor}", name,
                               version is { } old ? $"{old.Major}.{old.Minor}.{old.Incremental}" : "unknown", VirtualDisplayProtocol.Major, VirtualDisplayProtocol.Minor);
                driver.Dispose();
            }
        }
        return null;
    }

    /// <summary>Whether a present device exposes <paramref name="interfaceGuid"/> (the driver is installed and started).</summary>
    public static bool IsPresent(Guid interfaceGuid) => InterfacePaths(interfaceGuid).Count > 0;

    /// <inheritdoc />
    public VirtualDisplayTarget Add(VirtualDisplaySpec spec)
    {
        var input = VirtualDisplayProtocol.EncodeAdd(spec, VirtualDisplayPlan.MonitorName, VirtualDisplayPlan.SerialFor(spec));
        var output = Control(VirtualDisplayProtocol.Add, input, VirtualDisplayProtocol.AddOutSize)
                     ?? throw new Win32Exception(Marshal.GetLastPInvokeError(), $"the virtual display driver refused {spec}");
        return VirtualDisplayProtocol.DecodeAddOut(output) ?? throw new InvalidOperationException("the virtual display driver answered too little");
    }

    /// <inheritdoc />
    public bool Remove(Guid monitorId) => Control(VirtualDisplayProtocol.Remove, VirtualDisplayProtocol.EncodeRemove(monitorId), 0) is not null;

    /// <inheritdoc />
    public bool SetRenderAdapter(long adapterLuid) =>
        Control(VirtualDisplayProtocol.SetRenderAdapter, VirtualDisplayProtocol.EncodeRenderAdapter(adapterLuid), 0) is not null;

    /// <inheritdoc />
    public bool Ping() => Control(VirtualDisplayProtocol.Ping, [], 0) is not null;

    /// <inheritdoc />
    public void Dispose()
    {
        // A queued watchdog callback can still be inside Control after its timer is disposed.
        lock (_lock) _handle.Dispose();
    }

    private unsafe byte[]? Control(uint code, byte[] input, int outputSize)
    {
        var output = new byte[outputSize];
        lock (_lock)
        {
            if (_handle.IsClosed) return null;
            fixed (byte* inBuffer = input)
            fixed (byte* outBuffer = output)
            {
                return DeviceIoControl(_handle, code, input.Length == 0 ? null : inBuffer, (uint)input.Length,
                                       outputSize == 0 ? null : outBuffer, (uint)outputSize, out var returned, 0)
                       && returned >= outputSize
                    ? output
                    : null;
            }
        }
    }

    /// <summary>The present devices that expose <paramref name="interfaceGuid"/>.</summary>
    private static unsafe List<string> InterfacePaths(Guid interfaceGuid)
    {
        var paths = new List<string>();
        for (var attempt = 0; attempt < 3; attempt++)
        {
            if (CM_Get_Device_Interface_List_SizeW(out var length, ref interfaceGuid, null, CmGetDeviceInterfaceListPresent) != CrSuccess || length <= 1)
                return paths;
            var buffer = new char[length];
            fixed (char* list = buffer)
            {
                var result = CM_Get_Device_Interface_ListW(ref interfaceGuid, null, list, length, CmGetDeviceInterfaceListPresent);
                if (result == CrBufferSmall) continue;
                if (result != CrSuccess) return paths;
            }
            paths.AddRange(new string(buffer).Split('\0', StringSplitOptions.RemoveEmptyEntries));
            return paths;
        }
        return paths;
    }

    private const uint GenericRead = 0x80000000, GenericWrite = 0x40000000, FileShareRead = 1, FileShareWrite = 2, OpenExisting = 3;
    private const uint CmGetDeviceInterfaceListPresent = 0, CrSuccess = 0, CrBufferSmall = 0x1A;

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SafeFileHandle CreateFileW(string name, uint access, uint share, nint security, uint disposition, uint flags, nint template);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern unsafe bool DeviceIoControl(SafeFileHandle device, uint code, void* input, uint inputSize, void* output, uint outputSize,
                                                      out uint returned, nint overlapped);

    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    private static extern unsafe uint CM_Get_Device_Interface_List_SizeW(out uint length, ref Guid interfaceClass, char* deviceId, uint flags);

    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    private static extern unsafe uint CM_Get_Device_Interface_ListW(ref Guid interfaceClass, char* deviceId, char* buffer, uint length, uint flags);
}
