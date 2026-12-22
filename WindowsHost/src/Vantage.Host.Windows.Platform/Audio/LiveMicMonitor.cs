using System.Runtime.InteropServices;

namespace Vantage.Host.Windows.Audio;

/// <summary>One selected cable, sampled serially on the MTA while desktop sessions are subscribed.</summary>
internal sealed class LiveMicMonitor(string renderId)
{
    private string? _captureId;
    private long _nextDiscovery;
    private long? _quietSince;

    // The picker is deliberately more permissive. Never infer a microphone from "virtual", a
    // shared vendor, the default input, or a partial name. These are full driver endpoint pairs.
    internal static string? Pair(string renderName, IEnumerable<(string Id, string Name)> captures)
    {
        var expected = renderName.ToUpperInvariant() switch
        {
            "CABLE INPUT (VB-AUDIO VIRTUAL CABLE)" => "CABLE Output (VB-Audio Virtual Cable)",
            "SPEAKERS (STEAM STREAMING MICROPHONE)" => "Microphone (Steam Streaming Microphone)",
            _ => null,
        };
        if (expected is null) return null;
        string? match = null;
        foreach (var (id, name) in captures)
        {
            if (!expected.Equals(name, StringComparison.OrdinalIgnoreCase)) continue;
            if (match is not null) return null;
            match = id;
        }
        return match;
    }

    internal bool Available { get; private set; }
    internal bool? Listening { get; private set; }

    // Apps often close and reopen the mic when a call starts. Losing the pair, however, must
    // immediately end an automatic stream: a null wire value alone leaves the client's flag set.
    internal bool Observe(bool? active, long nowMs)
    {
        if (active == false && Listening == true)
        {
            _quietSince ??= nowMs;
            if (nowMs - _quietSince < 500) return false;
        }
        _quietSince = null;
        if (Listening == active) return false;
        Listening = active;
        return true;
    }

    internal int IntervalMs => _captureId is null ? 3000 : 250;

    internal bool Sample()
    {
        var wasAvailable = Available;
        bool? active = null;
        nint enumerator = 0, device = 0;
        try
        {
            var now = Environment.TickCount64;
            if (now >= _nextDiscovery)
            {
                _captureId = Discover();
                _nextDiscovery = now + 3000;
            }
            if (_captureId is not null)
            {
                enumerator = Wasapi.CreateEnumerator();
                Wasapi.Check(Wasapi.GetDevice(enumerator, _captureId, out device), "IMMDeviceEnumerator::GetDevice");
                active = Wasapi.HasActiveSession(device);
            }
        }
        catch (COMException)
        {
            _captureId = null;
        }
        finally
        {
            Wasapi.Release(ref device);
            Wasapi.Release(ref enumerator);
        }
        return Observe(active, Environment.TickCount64) || wasAvailable != Available;
    }

    private string? Discover()
    {
        var renders = WasapiLiveMicOutput.EnumerateEndpoints(Wasapi.eRender);
        var selected = renders.Find(e => e.Id.Equals(renderId, StringComparison.OrdinalIgnoreCase));
        Available = selected is not null;
        if (selected is null || !selected.LooksVirtual ||
            renders.Count(e => e.Name.Equals(selected.Name, StringComparison.OrdinalIgnoreCase)) != 1) return null;
        var captures = WasapiLiveMicOutput.EnumerateEndpoints(Wasapi.eCapture);
        return Pair(selected.Name, captures.Select(e => (e.Id, e.Name)));
    }
}
