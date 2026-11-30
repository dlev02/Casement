using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;

namespace Vantage.Protocol.Net;

/// <summary>Which peers may connect (spec §1; <c>TailscaleListener.isTailnetPeer</c>).</summary>
public static class PeerPolicy
{
    /// <summary>Maps an IPv4-mapped IPv6 address (<c>::ffff:a.b.c.d</c>) to plain IPv4; anything else unchanged.</summary>
    public static IPAddress Normalize(IPAddress address) => address.IsIPv4MappedToIPv6 ? address.MapToIPv4() : address;

    /// <summary>Tailscale's CGNAT range 100.64.0.0/10 or its ULA range fd7a:115c:a1e0::/48.</summary>
    public static bool IsTailnet(IPAddress address)
    {
        address = Normalize(address);
        Span<byte> bytes = stackalloc byte[16];
        if (!address.TryWriteBytes(bytes, out var written)) return false;
        return address.AddressFamily switch
        {
            AddressFamily.InterNetwork => written == 4 && bytes[0] == 100 && (bytes[1] & 0xC0) == 0x40,
            AddressFamily.InterNetworkV6 => written == 16 && bytes[0] == 0xFD && bytes[1] == 0x7A && bytes[2] == 0x11
                                            && bytes[3] == 0x5C && bytes[4] == 0xA1 && bytes[5] == 0xE0,
            _ => false,
        };
    }

    /// <summary>
    /// Whether a connection from <paramref name="address"/> may get as far as the accept loop's
    /// next check: an address in Tailscale's ranges, or 127.0.0.1 / ::1 when
    /// <paramref name="allowLoopback"/> (DEBUG builds). Everything else is closed without reading.
    /// </summary>
    public static bool IsAllowed(IPAddress address, bool allowLoopback)
    {
        address = Normalize(address);
        if (IsTailnet(address)) return true;
        return allowLoopback && IPAddress.IsLoopback(address);
    }

    /// <summary>
    /// Whether an accepted connection is taken: loopback only when <paramref name="allowLoopback"/>,
    /// otherwise a peer in Tailscale's ranges that reached one of this PC's own Tailscale addresses
    /// (<paramref name="local"/> in <paramref name="ownTailscaleAddresses"/>). Tailscale's range is
    /// also carrier-grade NAT's shared space and other VPNs' default, so the range alone proves
    /// nothing (the Mac host's <c>PeerReach.classify</c>).
    /// </summary>
    public static bool IsAllowed(IPAddress remote, IPAddress? local, IReadOnlySet<IPAddress> ownTailscaleAddresses, bool allowLoopback)
    {
        remote = Normalize(remote);
        if (IPAddress.IsLoopback(remote)) return allowLoopback;
        return IsTailnet(remote) && local is not null && ownTailscaleAddresses.Contains(WithoutScope(Normalize(local)));
    }

    /// <summary>This PC's own addresses in Tailscale's ranges, on any interface that is up.</summary>
    public static IReadOnlySet<IPAddress> LocalTailscaleAddresses()
    {
        var addresses = new HashSet<IPAddress>();
        try
        {
            foreach (var adapter in NetworkInterface.GetAllNetworkInterfaces())
            {
                if (adapter.OperationalStatus != OperationalStatus.Up) continue;
                foreach (var unicast in adapter.GetIPProperties().UnicastAddresses)
                {
                    var address = WithoutScope(Normalize(unicast.Address));
                    if (IsTailnet(address)) addresses.Add(address);
                }
            }
        }
        catch (NetworkInformationException)
        {
            // None known: nothing counts as Tailscale (fails closed).
        }
        return addresses;
    }

    private static IPAddress WithoutScope(IPAddress address) =>
        address.AddressFamily == AddressFamily.InterNetworkV6 && address.ScopeId != 0 ? new IPAddress(address.GetAddressBytes()) : address;
}
