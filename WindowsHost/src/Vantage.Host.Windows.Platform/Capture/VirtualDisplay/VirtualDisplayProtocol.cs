using System.Buffers.Binary;
using System.Text;

namespace Vantage.Host.Windows.Capture.VirtualDisplay;

/// <summary>Where the driver put a monitor it added: the adapter and target DisplayConfig knows it by.</summary>
/// <param name="AdapterLuid">The indirect display adapter's LUID (low part, then high part, as 64 bits).</param>
/// <param name="TargetId">The monitor's target id on that adapter.</param>
public readonly record struct VirtualDisplayTarget(long AdapterLuid, uint TargetId);

/// <summary>
/// The control interface of the indirect display driver: SudoVDA's (SudoMaker, MIT), which
/// Casement's own build of it keeps (<c>docs/research/windows-virtual-display.md</c>). Buffered
/// <c>DeviceIoControl</c> calls on the driver's device interface, little-endian, the structures of
/// its <c>sudovda-ioctl.h</c> (pure, so <c>VirtualDisplayTests</c> pin every byte).
/// </summary>
public static class VirtualDisplayProtocol
{
    /// <summary>Casement Virtual Display's own device interface (set in its fork of the driver).</summary>
    public static readonly Guid CasementInterface = new("225780ba-9eab-472c-bd69-273d70bc857d");

    /// <summary>SudoVDA's (as Apollo installs it): the same protocol, used when Casement's own isn't installed.</summary>
    public static readonly Guid SudoVdaInterface = new("e5bcc234-1e0c-418a-a0d4-ef8b7501414d");

    /// <summary>The interfaces to look for, best first.</summary>
    public static readonly Guid[] Interfaces = [CasementInterface, SudoVdaInterface];

    /// <summary>The protocol this host speaks: 0.2.x (the driver answers <see cref="GetProtocolVersion"/>).</summary>
    public const int Major = 0, Minor = 2;

    /// <summary><c>CTL_CODE(FILE_DEVICE_UNKNOWN, function, METHOD_BUFFERED, FILE_ANY_ACCESS)</c>.</summary>
    public static uint ControlCode(int function) => (0x22u << 16) | ((uint)function << 2);

    /// <summary>Adds a monitor (or returns the one with that GUID): <see cref="EncodeAdd"/> in, <see cref="DecodeAddOut"/> back.</summary>
    public static readonly uint Add = ControlCode(0x800);

    /// <summary>Removes a monitor: <see cref="EncodeRemove"/> in.</summary>
    public static readonly uint Remove = ControlCode(0x801);

    /// <summary>Which GPU renders the virtual monitors (LUID in).</summary>
    public static readonly uint SetRenderAdapter = ControlCode(0x802);

    /// <summary>The watchdog's timeout and countdown, in seconds.</summary>
    public static readonly uint GetWatchdog = ControlCode(0x803);

    /// <summary>Resets the watchdog. Without one for its timeout (3 s by default) the driver removes every monitor it added.</summary>
    public static readonly uint Ping = ControlCode(0x888);

    /// <summary>The driver's protocol version (<see cref="DecodeVersion"/>).</summary>
    public static readonly uint GetProtocolVersion = ControlCode(0x8FF);

    /// <summary>Size of <c>VIRTUAL_DISPLAY_ADD_PARAMS</c>: three <c>UINT</c>s, a GUID, two 14-byte names.</summary>
    public const int AddSize = 56;

    /// <summary>Size of <c>VIRTUAL_DISPLAY_ADD_OUT</c>: a <c>LUID</c> and a <c>UINT</c>.</summary>
    public const int AddOutSize = 12;

    /// <summary>Size of a Windows <c>LUID</c> for <see cref="SetRenderAdapter"/> (low part, then high part).</summary>
    public const int RenderAdapterSize = 8;

    /// <summary><c>VIRTUAL_DISPLAY_ADD_PARAMS</c> for <paramref name="spec"/>.</summary>
    public static byte[] EncodeAdd(VirtualDisplaySpec spec, string name, string serial)
    {
        var buffer = new byte[AddSize];
        BinaryPrimitives.WriteUInt32LittleEndian(buffer.AsSpan(0), (uint)spec.Width);
        BinaryPrimitives.WriteUInt32LittleEndian(buffer.AsSpan(4), (uint)spec.Height);
        BinaryPrimitives.WriteUInt32LittleEndian(buffer.AsSpan(8), (uint)spec.RefreshRate);
        spec.MonitorId.TryWriteBytes(buffer.AsSpan(12, 16));
        WriteName(buffer.AsSpan(28, 14), name);
        WriteName(buffer.AsSpan(42, 14), serial);
        return buffer;
    }

    /// <summary><c>VIRTUAL_DISPLAY_REMOVE_PARAMS</c>.</summary>
    public static byte[] EncodeRemove(Guid monitorId) => monitorId.ToByteArray();

    /// <summary>Encodes an adapter LUID (low part, then high part) for <see cref="SetRenderAdapter"/>.</summary>
    public static byte[] EncodeRenderAdapter(long adapterLuid)
    {
        var buffer = new byte[RenderAdapterSize];
        BinaryPrimitives.WriteUInt32LittleEndian(buffer.AsSpan(0), (uint)(adapterLuid & 0xFFFFFFFF));
        BinaryPrimitives.WriteInt32LittleEndian(buffer.AsSpan(4), (int)(adapterLuid >> 32));
        return buffer;
    }

    /// <summary><c>VIRTUAL_DISPLAY_ADD_OUT</c>, or null when the driver returned too little.</summary>
    public static VirtualDisplayTarget? DecodeAddOut(ReadOnlySpan<byte> output)
    {
        if (output.Length < AddOutSize) return null;
        var low = BinaryPrimitives.ReadUInt32LittleEndian(output);
        var high = BinaryPrimitives.ReadInt32LittleEndian(output[4..]);
        return new VirtualDisplayTarget(((long)high << 32) | low, BinaryPrimitives.ReadUInt32LittleEndian(output[8..]));
    }

    /// <summary><c>SUVDA_PROTOCAL_VERSION</c>: major, minor, incremental, test build.</summary>
    public static (int Major, int Minor, int Incremental, bool TestBuild)? DecodeVersion(ReadOnlySpan<byte> output) =>
        output.Length < 4 ? null : (output[0], output[1], output[2], output[3] != 0);

    /// <summary>Whether a driver of this version understands <see cref="EncodeAdd"/> as this host writes it.</summary>
    public static bool Speaks((int Major, int Minor, int Incremental, bool TestBuild) version) =>
        version.Major == Major && version.Minor >= Minor;

    /// <summary>A LUID as <c>DISPLAYCONFIG</c> structures carry it.</summary>
    public static long Luid(uint lowPart, int highPart) => ((long)highPart << 32) | lowPart;

    private static void WriteName(Span<byte> field, string text)
    {
        // CHAR[14], NUL-terminated ASCII; the driver copies it into the EDID.
        var ascii = Encoding.ASCII.GetBytes(text.Length > field.Length - 1 ? text[..(field.Length - 1)] : text);
        ascii.CopyTo(field);
    }
}
