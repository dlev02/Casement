using System.Runtime.InteropServices;
using Microsoft.Extensions.Logging;
using Vantage.Host.Windows.Encode;
using Vantage.Host.Windows.Interop;
using Vantage.Protocol.Messages;
using Vortice.Direct3D;
using Vortice.Direct3D11;
using Vortice.DXGI;
using WinRT;
using IDirect3DDevice = global::Windows.Graphics.DirectX.Direct3D11.IDirect3DDevice;
using IDirect3DSurface = global::Windows.Graphics.DirectX.Direct3D11.IDirect3DSurface;

namespace Vantage.Host.Windows.Gpu;

/// <summary>
/// One D3D11 device on the adapter that drives a given monitor, shared by capture (the WGC frame
/// pool and texture copies), colour conversion (<c>ID3D11VideoProcessor</c>) and the Media
/// Foundation encoder (through an <c>IMFDXGIDeviceManager</c>). Created with
/// <c>VIDEO_SUPPORT | BGRA_SUPPORT</c> and multithread-protected, since MF drives it from its own threads.
/// </summary>
/// <remarks>
/// desk-pc has an NVIDIA RTX 5070 Ti and an AMD iGPU: the adapter is found by the output whose
/// <c>HMONITOR</c> is the captured monitor, never "the first adapter", so capture never crosses
/// adapters and the encoder is the GPU the monitor is plugged into.
/// </remarks>
public sealed class GpuDevice : IDisposable
{
    private readonly ID3D11Multithread _multithread;
    private int _references = 1;

    private GpuDevice(ID3D11Device device, ID3D11DeviceContext context, ID3D11Multithread multithread, ID3D11VideoDevice videoDevice,
                      ID3D11VideoContext videoContext, IDirect3DDevice winRtDevice, AdapterDescription1 adapter)
    {
        _multithread = multithread;
        Device = device;
        Context = context;
        VideoDevice = videoDevice;
        VideoContext = videoContext;
        WinRtDevice = winRtDevice;
        AdapterName = adapter.Description;
        AdapterLuid = ((long)adapter.Luid.HighPart << 32) | adapter.Luid.LowPart;
        VendorId = adapter.VendorId;
    }

    /// <summary>The D3D11 device.</summary>
    public ID3D11Device Device { get; }

    /// <summary>Its immediate context (thread-safe: the device is multithread-protected).</summary>
    public ID3D11DeviceContext Context { get; }

    /// <summary>For the colour converter.</summary>
    public ID3D11VideoDevice VideoDevice { get; }

    /// <summary>For the colour converter.</summary>
    public ID3D11VideoContext VideoContext { get; }

    /// <summary>The same device as a WinRT <c>IDirect3DDevice</c>, for the capture frame pool.</summary>
    public IDirect3DDevice WinRtDevice { get; }

    /// <summary>"NVIDIA GeForce RTX 5070 Ti".</summary>
    public string AdapterName { get; }

    /// <summary>The adapter LUID (for <c>MFT_ENUM_ADAPTER_LUID</c>), high part in the top 32 bits.</summary>
    public long AdapterLuid { get; }

    /// <summary>PCI vendor id (0x10DE NVIDIA, 0x1002 AMD, 0x8086 Intel).</summary>
    public uint VendorId { get; }

    /// <summary>True once the device was removed or reset (driver update, TDR); make a new one.</summary>
    public bool IsLost => Device.DeviceRemovedReason.Failure;

    /// <summary>
    /// Creates a device on the adapter whose output is <paramref name="monitor"/>. Falls back to the
    /// first hardware adapter with a warning only if no output matches (e.g. a monitor that just left).
    /// </summary>
    public static GpuDevice CreateForMonitor(nint monitor, ILogger log)
    {
        using var factory = DXGI.CreateDXGIFactory1<IDXGIFactory1>();
        IDXGIAdapter1? chosen = null;
        IDXGIAdapter1? firstHardware = null;
        for (uint index = 0; factory.EnumAdapters1(index, out var adapter).Success; index++)
        {
            var description = adapter.Description1;
            var isSoftware = (description.Flags & AdapterFlags.Software) != 0;
            var drivesMonitor = false;
            for (uint outputIndex = 0; adapter.EnumOutputs(outputIndex, out var output).Success; outputIndex++)
            {
                using (output)
                {
                    if (output.Description.Monitor == monitor) drivesMonitor = true;
                }
            }
            if (drivesMonitor && chosen is null)
            {
                chosen = adapter;
                continue;
            }
            if (!isSoftware && firstHardware is null)
            {
                firstHardware = adapter;
                continue;
            }
            adapter.Dispose();
        }

        if (chosen is null)
        {
            if (firstHardware is null) throw new InvalidOperationException("No hardware graphics adapter.");
            log.LogWarning("no adapter lists the captured monitor as an output; using {Adapter}", firstHardware.Description1.Description);
            chosen = firstHardware;
            firstHardware = null;
        }
        firstHardware?.Dispose();

        using (chosen)
        {
            return Create(chosen, log);
        }
    }

    /// <summary>
    /// Selects the preferred hardware DXGI adapter LUID for rendering virtual displays: prefers the
    /// hardware adapter with the largest dedicated VRAM that exposes a hardware HEVC/H.264 encoder,
    /// falling back to the largest-VRAM hardware adapter. Null if no hardware adapter exists.
    /// </summary>
    public static long? PreferredEncodeAdapterLuid(ILogger log)
    {
        try
        {
            using var factory = DXGI.CreateDXGIFactory1<IDXGIFactory1>();
            long? bestEncoderLuid = null;
            ulong bestEncoderVram = 0;
            string? bestEncoderName = null;
            long? bestHardwareLuid = null;
            ulong bestHardwareVram = 0;
            string? bestHardwareName = null;

            for (uint index = 0; factory.EnumAdapters1(index, out var adapter).Success; index++)
            {
                using (adapter)
                {
                    var description = adapter.Description1;
                    if ((description.Flags & AdapterFlags.Software) != 0) continue;
                    var luid = ((long)description.Luid.HighPart << 32) | description.Luid.LowPart;
                    var vram = (ulong)description.DedicatedVideoMemory;
                    if (bestHardwareLuid is null || vram > bestHardwareVram)
                    {
                        bestHardwareLuid = luid;
                        bestHardwareVram = vram;
                        bestHardwareName = description.Description;
                    }
                    var canEncode = MfVideoEncoder.HasHardwareEncoderOnAdapter(VideoCodec.Hevc, luid)
                        || MfVideoEncoder.HasHardwareEncoderOnAdapter(VideoCodec.H264, luid);
                    if (canEncode && (bestEncoderLuid is null || vram > bestEncoderVram))
                    {
                        bestEncoderLuid = luid;
                        bestEncoderVram = vram;
                        bestEncoderName = description.Description;
                    }
                }
            }

            if (bestEncoderLuid is { } chosen)
            {
                log.LogInformation("preferred virtual display render adapter: {Adapter} (LUID {Luid:X})", bestEncoderName, chosen);
                return chosen;
            }
            if (bestHardwareLuid is { } fallback)
            {
                log.LogInformation("preferred virtual display render adapter (fallback): {Adapter} (LUID {Luid:X})", bestHardwareName, fallback);
                return fallback;
            }
        }
        catch (Exception ex)
        {
            log.LogDebug("couldn't enumerate preferred render adapter: {Message}", ex.Message);
        }
        return null;
    }

    private static GpuDevice Create(IDXGIAdapter1 adapter, ILogger log)
    {
        var description = adapter.Description1;
        FeatureLevel[] levels = [FeatureLevel.Level_11_1, FeatureLevel.Level_11_0];
        var result = D3D11.D3D11CreateDevice(adapter, DriverType.Unknown,
                                             DeviceCreationFlags.BgraSupport | DeviceCreationFlags.VideoSupport,
                                             levels, out ID3D11Device device, out ID3D11DeviceContext context);
        result.CheckError();

        var multithread = device.QueryInterface<ID3D11Multithread>();
        multithread.SetMultithreadProtected(true);

        var videoDevice = device.QueryInterface<ID3D11VideoDevice>();
        var videoContext = context.QueryInterface<ID3D11VideoContext>();

        IDirect3DDevice winRtDevice;
        using (var dxgiDevice = device.QueryInterface<IDXGIDevice>())
        {
            ComCalls.Check(ComCalls.CreateDirect3D11DeviceFromDXGIDevice(dxgiDevice.NativePointer, out var inspectable),
                           "CreateDirect3D11DeviceFromDXGIDevice");
            try
            {
                winRtDevice = MarshalInterface<IDirect3DDevice>.FromAbi(inspectable);
            }
            finally
            {
                Marshal.Release(inspectable);
            }
        }

        log.LogInformation("GPU: {Adapter} (vendor 0x{Vendor:X4}, LUID {Luid:X}), feature level {Level}",
                           description.Description, description.VendorId,
                           ((long)description.Luid.HighPart << 32) | description.Luid.LowPart, device.FeatureLevel);
        return new GpuDevice(device, context, multithread, videoDevice, videoContext, winRtDevice, description);
    }

    /// <summary>
    /// The <c>ID3D11Texture2D</c> behind a WinRT capture surface (via <c>IDirect3DDxgiInterfaceAccess</c>).
    /// The caller owns the returned reference.
    /// </summary>
    public static ID3D11Texture2D TextureFromSurface(IDirect3DSurface surface)
    {
        var abi = MarshalInterface<IDirect3DSurface>.FromManaged(surface);
        try
        {
            var iid = ComCalls.IID_IDirect3DDxgiInterfaceAccess;
            ComCalls.Check(Marshal.QueryInterface(abi, in iid, out var access), "QueryInterface(IDirect3DDxgiInterfaceAccess)");
            try
            {
                ComCalls.Check(ComCalls.GetDxgiInterface(access, ComCalls.IID_ID3D11Texture2D, out var texture), "IDirect3DDxgiInterfaceAccess.GetInterface");
                return new ID3D11Texture2D(texture);
            }
            finally
            {
                Marshal.Release(access);
            }
        }
        finally
        {
            Marshal.Release(abi);
        }
    }

    /// <summary>
    /// Creates a device on the first hardware adapter, or on WARP, for tests that need a GPU but no
    /// monitor. Throws when there is none (the test then skips).
    /// </summary>
    internal static GpuDevice CreateForTesting(bool warp, ILogger log)
    {
        using var factory = DXGI.CreateDXGIFactory1<IDXGIFactory4>();
        IDXGIAdapter1 adapter;
        if (warp)
        {
            factory.EnumWarpAdapter(out IDXGIAdapter1? warpAdapter).CheckError();
            adapter = warpAdapter!;
        }
        else
        {
            factory.EnumAdapters1(0, out adapter).CheckError();
        }
        using (adapter)
        {
            return Create(adapter, log);
        }
    }

    /// <summary>
    /// Holds the device's multithread lock until disposed, so a sequence of context calls (bind,
    /// dispatch, unbind; map, read, unmap) can't interleave with the encoder's or capture's. Each
    /// call is already atomic; a sequence isn't. Recursive, like the lock each call takes.
    /// </summary>
    public ContextScope LockContext()
    {
        _multithread.Enter();
        return new ContextScope(_multithread);
    }

    /// <summary>Releases <see cref="LockContext"/>'s lock.</summary>
    public readonly struct ContextScope(ID3D11Multithread multithread) : IDisposable
    {
        /// <inheritdoc />
        public void Dispose() => multithread.Leave();
    }

    /// <summary>Takes another reference (capture, pooled textures, comparer, converter and the encoder each hold one).</summary>
    public GpuDevice AddReference()
    {
        while (true)
        {
            var current = Volatile.Read(ref _references);
            if (current <= 0) throw new ObjectDisposedException(nameof(GpuDevice));
            if (Interlocked.CompareExchange(ref _references, current + 1, current) == current) return this;
        }
    }

    /// <summary>Drops a reference; the device goes when the last one does.</summary>
    public void Dispose()
    {
        if (Interlocked.Decrement(ref _references) != 0) return;
        (WinRtDevice as IDisposable)?.Dispose();
        VideoContext.Dispose();
        VideoDevice.Dispose();
        _multithread.Dispose();
        Context.Dispose();
        Device.Dispose();
    }
}
