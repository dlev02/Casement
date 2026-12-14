using Vantage.Protocol.Messages;
using Vantage.Protocol.Video;

namespace Vantage.Host.Windows.Encode;

/// <summary>
/// Small H.264 / HEVC Annex-B helpers for the encoder and the <c>--dump-h264</c> writer. The
/// protocol library does the real AVCC conversion; these only look at NAL types. The overloads
/// without a codec are H.264. Pure; unit-tested on macOS.
/// </summary>
public static class NalUnits
{
    /// <summary>NAL unit type of an IDR slice.</summary>
    public const int Idr = 5;

    /// <summary>NAL unit type of a sequence parameter set.</summary>
    public const int Sps = 7;

    /// <summary>NAL unit type of a picture parameter set.</summary>
    public const int Pps = 8;

    /// <summary>Access unit delimiter.</summary>
    public const int AccessUnitDelimiter = 9;

    private static ReadOnlySpan<byte> StartCode3 => [0, 0, 1];

    /// <summary>
    /// The NAL units in an Annex-B buffer as (offset, length) of each unit's payload (after its
    /// start code, including the NAL header byte). Trailing zero bytes before the next start code
    /// are left out. Uses SIMD <c>Span&lt;byte&gt;.IndexOf([0, 0, 1])</c>.
    /// </summary>
    public static List<(int Offset, int Length)> Split(ReadOnlySpan<byte> annexB)
    {
        var units = new List<(int, int)>();
        var pos = 0;
        var start = -1;
        while (pos < annexB.Length)
        {
            var found = annexB[pos..].IndexOf(StartCode3);
            if (found < 0) break;
            var match = pos + found;
            if (start >= 0) units.Add((start, TrimZeros(annexB, start, match)));
            pos = match + 3;
            start = pos;
        }
        if (start >= 0 && start < annexB.Length) units.Add((start, annexB.Length - start));
        return units;
    }

    /// <summary>The H.264 <c>nal_unit_type</c> of each unit, in order.</summary>
    public static List<int> Types(ReadOnlySpan<byte> annexB) => Types(annexB, VideoCodec.H264);

    /// <summary>The <c>nal_unit_type</c> of each unit of <paramref name="codec"/>, in order (HEVC: bits 1–6 of the first header byte).</summary>
    public static List<int> Types(ReadOnlySpan<byte> annexB, VideoCodec codec)
    {
        var types = new List<int>();
        var pos = 0;
        var start = -1;
        while (pos < annexB.Length)
        {
            var found = annexB[pos..].IndexOf(StartCode3);
            if (found < 0) break;
            var match = pos + found;
            if (start >= 0)
            {
                var length = TrimZeros(annexB, start, match);
                if (length > 0) types.Add(NalType.Of(annexB.Slice(start, length), codec));
            }
            pos = match + 3;
            start = pos;
        }
        if (start >= 0 && start < annexB.Length) types.Add(NalType.Of(annexB[start..], codec));
        return types;
    }

    /// <summary>Whether the buffer holds an H.264 unit of <paramref name="type"/> (zero allocation).</summary>
    public static bool Contains(ReadOnlySpan<byte> annexB, int type) => Contains(annexB, type, VideoCodec.H264);

    /// <summary>Whether the buffer holds a unit of <paramref name="type"/> for <paramref name="codec"/> (zero allocation).</summary>
    public static bool Contains(ReadOnlySpan<byte> annexB, int type, VideoCodec codec)
    {
        var pos = 0;
        var start = -1;
        while (pos < annexB.Length)
        {
            var found = annexB[pos..].IndexOf(StartCode3);
            if (found < 0) break;
            var match = pos + found;
            if (start >= 0 && TrimZeros(annexB, start, match) > 0 && NalType.Of(annexB.Slice(start, 1), codec) == type)
                return true;
            pos = match + 3;
            start = pos;
        }
        return start >= 0 && start < annexB.Length && NalType.Of(annexB.Slice(start, 1), codec) == type;
    }

    /// <summary>The SPS type for <paramref name="codec"/> (7, or HEVC's 33).</summary>
    public static int SpsType(VideoCodec codec) => codec == VideoCodec.Hevc ? HevcNalType.Sps : Sps;

    /// <summary>Whether the buffer holds a picture a decoder can start at: an H.264 IDR, or an HEVC IRAP (IDR, CRA, BLA) (zero allocation).</summary>
    public static bool HasKeyframe(ReadOnlySpan<byte> annexB, VideoCodec codec)
    {
        var hevc = codec == VideoCodec.Hevc;
        var pos = 0;
        var start = -1;
        while (pos < annexB.Length)
        {
            var found = annexB[pos..].IndexOf(StartCode3);
            if (found < 0) break;
            var match = pos + found;
            if (start >= 0 && TrimZeros(annexB, start, match) > 0 && IsKeyframeByte(annexB[start], hevc))
                return true;
            pos = match + 3;
            start = pos;
        }
        return start >= 0 && start < annexB.Length && IsKeyframeByte(annexB[start], hevc);

        static bool IsKeyframeByte(byte header, bool isHevc) => isHevc
            ? HevcNalType.IsRandomAccess((header >> 1) & 0x3F)
            : (header & 0x1F) == Idr;
    }

    /// <summary>
    /// Converts length-prefixed (AVCC, 4-byte big-endian) NAL units to Annex-B with 4-byte start
    /// codes, putting <paramref name="parameterSets"/> (raw SPS/PPS, or VPS/SPS/PPS) first when given.
    /// </summary>
    public static byte[] AvccToAnnexB(ReadOnlySpan<byte> avcc, IReadOnlyList<byte[]>? parameterSets = null)
    {
        using var output = new MemoryStream(avcc.Length + 64);
        ReadOnlySpan<byte> startCode = [0, 0, 0, 1];
        if (parameterSets is not null)
        {
            foreach (var set in parameterSets)
            {
                output.Write(startCode);
                output.Write(set);
            }
        }
        var position = 0;
        while (position + 4 <= avcc.Length)
        {
            var length = (avcc[position] << 24) | (avcc[position + 1] << 16) | (avcc[position + 2] << 8) | avcc[position + 3];
            position += 4;
            if (length < 0 || position + length > avcc.Length) throw new FormatException("Truncated AVCC NAL unit.");
            output.Write(startCode);
            output.Write(avcc.Slice(position, length));
            position += length;
        }
        return output.ToArray();
    }

    private static int TrimZeros(ReadOnlySpan<byte> data, int start, int end)
    {
        var last = end;
        while (last > start && data[last - 1] == 0) last--;
        return last - start;
    }
}
