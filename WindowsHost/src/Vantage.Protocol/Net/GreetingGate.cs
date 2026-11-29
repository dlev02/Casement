using System.Net;

namespace Vantage.Protocol.Net;

/// <summary>
/// Caps connections that haven't said what they are yet: <see cref="MaxTotal"/> at once, and
/// <see cref="MaxPerSource"/> from one address (loopback, a DEBUG test client, only the total), so
/// nobody who can reach the port holds sockets and buffers open before signing in. Each slot is
/// held from accept until the first message (or its limit). The Mac host's <c>GreetingGate</c>
/// has the same numbers.
/// </summary>
public sealed class GreetingGate
{
    public const int MaxTotal = 16;
    public const int MaxPerSource = 2;

    private readonly Lock _lock = new();
    private readonly Dictionary<IPAddress, int> _bySource = [];
    private int _total;

    /// <summary>Takes a slot for a connection from <paramref name="source"/>; false when it must be refused.</summary>
    public bool TryEnter(IPAddress source)
    {
        source = PeerPolicy.Normalize(source);
        lock (_lock)
        {
            if (_total >= MaxTotal) return false;
            var current = _bySource.GetValueOrDefault(source);
            if (!IPAddress.IsLoopback(source) && current >= MaxPerSource) return false;
            _bySource[source] = current + 1;
            _total++;
            return true;
        }
    }

    /// <summary>Gives back the slot <see cref="TryEnter"/> took.</summary>
    public void Leave(IPAddress source)
    {
        source = PeerPolicy.Normalize(source);
        lock (_lock)
        {
            if (!_bySource.TryGetValue(source, out var current)) return;
            if (current <= 1) _bySource.Remove(source); else _bySource[source] = current - 1;
            _total--;
        }
    }
}
