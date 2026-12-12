using System.Buffers.Text;
using System.Diagnostics;
using System.Net.WebSockets;
using System.Security.Cryptography;
using System.Text;

sealed class WindowRelay(byte[] publishKey)
{
    private const int MaxFrame = 2 * 1024 * 1024;
    private readonly Dictionary<string, Room> rooms = [];

    internal static byte[] Key(string value)
    {
        if (value.Length != 43 || !Base64Url.IsValid(value)) throw new FormatException("Invalid key.");
        var bytes = Base64Url.DecodeFromChars(value);
        if (bytes.Length != 32 || Base64Url.EncodeToString(bytes) != value) throw new FormatException("Invalid key.");
        return bytes;
    }

    internal async Task Publish(WebSocket socket, CancellationToken stop)
    {
        var host = new Endpoint(socket);
        using var hello = CancellationTokenSource.CreateLinkedTokenSource(stop);
        hello.CancelAfter(TimeSpan.FromSeconds(8));
        var challenge = Base64Url.EncodeToString(RandomNumberGenerator.GetBytes(32));
        await host.Text(challenge, hello.Token);
        var request = (await host.Hello(hello.Token)).Split('.');
        if (request.Length != 3 || request[1] is not ("3600" or "86400" or "604800")) return;
        var name = request[0];
        _ = Key(name);
        var transcript = Encoding.ASCII.GetBytes($"Casement publish v1\n{challenge}\n{name}\n{request[1]}");
        if (!CryptographicOperations.FixedTimeEquals(HMACSHA256.HashData(publishKey, transcript), Key(request[2]))) return;

        using var lifetime = CancellationTokenSource.CreateLinkedTokenSource(stop);
        lifetime.CancelAfter(TimeSpan.FromSeconds(int.Parse(request[1])));
        var room = new Room(host, lifetime.Token);
        lock (rooms)
        {
            if (rooms.Count >= 16 || !rooms.TryAdd(name, room)) return;
        }
        try
        {
            await host.Text("ready", lifetime.Token);
            var frame = new byte[MaxFrame + 1];
            while (true)
            {
                var read = await host.Read(frame, lifetime.Token);
                if (read.Kind == WebSocketMessageType.Text)
                {
                    switch (Encoding.ASCII.GetString(frame.AsSpan(0, read.Length)))
                    {
                        case "listen": room.Listen(); break;
                        case "kick": room.Disconnect(); break;
                        default: return;
                    }
                }
                else if (room.Viewer is { } viewer)
                {
                    try { await viewer.Binary(frame.AsMemory(0, read.Length), lifetime.Token); }
                    catch (Exception e) when (e is WebSocketException or OperationCanceledException or ObjectDisposedException)
                    {
                        viewer.Abort();
                    }
                }
            }
        }
        finally
        {
            lock (rooms) rooms.Remove(name);
            await lifetime.CancelAsync();
            room.Disconnect();
        }
    }

    internal async Task Watch(WebSocket socket, CancellationToken stop)
    {
        var viewer = new Endpoint(socket);
        using var hello = CancellationTokenSource.CreateLinkedTokenSource(stop);
        hello.CancelAfter(TimeSpan.FromSeconds(8));
        var name = await viewer.Hello(hello.Token);
        _ = Key(name);
        Room? room;
        lock (rooms) rooms.TryGetValue(name, out room);
        if (room == null || !room.Join(viewer)) return;
        using var lifetime = CancellationTokenSource.CreateLinkedTokenSource(stop, room.End);
        try
        {
            await room.Host.Text("join", lifetime.Token);
            var input = new byte[257];
            while (true)
            {
                var read = await viewer.Read(input, lifetime.Token);
                if (read.Kind != WebSocketMessageType.Binary) return;
                await room.Host.Binary(input.AsMemory(0, read.Length), lifetime.Token);
            }
        }
        finally
        {
            room.Leave();
            if (!room.End.IsCancellationRequested) await room.Host.Text("left", room.End);
        }
    }

    private sealed class Room(Endpoint host, CancellationToken end)
    {
        private bool listening;
        private Endpoint? viewer;
        internal Endpoint Host => host;
        internal CancellationToken End => end;
        internal Endpoint? Viewer { get { lock (this) return viewer; } }

        // No handover to another browser until the Mac has acknowledged the previous
        // disconnect. This also drains old encrypted frames before the next handshake.
        internal void Listen() { lock (this) listening = viewer == null; }
        internal bool Join(Endpoint client)
        {
            lock (this)
            {
                if (!listening || end.IsCancellationRequested || viewer != null) return false;
                listening = false;
                viewer = client;
                return true;
            }
        }

        internal void Leave() { lock (this) viewer = null; }
        internal void Disconnect() => Viewer?.Abort();
    }

    // One bounded receive and at most one write per direction. Backpressure reaches the
    // publisher. Fragmenting a message does not get around its size, time or rate limit.
    private sealed class Endpoint(WebSocket socket)
    {
        private readonly SemaphoreSlim writer = new(1, 1);
        private long start = Stopwatch.GetTimestamp();
        private int messages;
        private int bytes;

        internal void Abort() => socket.Abort();

        internal async Task<string> Hello(CancellationToken stop)
        {
            var buffer = new byte[161];
            var read = await Read(buffer, stop);
            if (read.Kind != WebSocketMessageType.Text) throw new InvalidDataException();
            return Encoding.ASCII.GetString(buffer.AsSpan(0, read.Length));
        }

        internal async Task<(WebSocketMessageType Kind, int Length)> Read(byte[] buffer, CancellationToken stop)
        {
            var count = 0;
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(stop);
            // A read may contain less than one TCP segment, even for a single WebSocket
            // fragment. Leave room for a 2 MiB picture on a small-MTU connection.
            var limit = buffer.Length > 1024 ? 4096 : 256;
            for (var parts = 0; parts < limit; parts++)
            {
                var read = await socket.ReceiveAsync(buffer.AsMemory(count), timeout.Token);
                if (parts == 0) timeout.CancelAfter(TimeSpan.FromSeconds(10));
                count += read.Count;
                if (count >= buffer.Length || read.MessageType == WebSocketMessageType.Close ||
                    read.MessageType == WebSocketMessageType.Text && count > 160)
                    throw new InvalidDataException();
                if (!read.EndOfMessage) continue;
                if (Stopwatch.GetElapsedTime(start) >= TimeSpan.FromSeconds(1))
                {
                    start = Stopwatch.GetTimestamp();
                    messages = bytes = 0;
                }
                if (count == 0 || ++messages > 80 || (bytes += count) > 14 * 1024 * 1024)
                    throw new InvalidDataException();
                return (read.MessageType, count);
            }
            throw new InvalidDataException();
        }

        internal Task Text(string value, CancellationToken stop) => Send(Encoding.ASCII.GetBytes(value), WebSocketMessageType.Text, stop);
        internal Task Binary(ReadOnlyMemory<byte> value, CancellationToken stop) => Send(value, WebSocketMessageType.Binary, stop);

        private async Task Send(ReadOnlyMemory<byte> data, WebSocketMessageType kind, CancellationToken stop)
        {
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(stop);
            deadline.CancelAfter(TimeSpan.FromSeconds(10));
            await writer.WaitAsync(deadline.Token);
            try { await socket.SendAsync(data, kind, true, deadline.Token); }
            finally { writer.Release(); }
        }
    }
}
