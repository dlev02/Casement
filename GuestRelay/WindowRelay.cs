using System.Buffers;
using System.Buffers.Text;
using System.Diagnostics;
using System.Net.WebSockets;
using System.Security.Cryptography;
using System.Text;
using System.Threading.Channels;

sealed class WindowRelay(byte[] publishKey)
{
    private const int MaxFrame = 2 * 1024 * 1024;
    private const int MaxViewerMessage = 256;
    private const int MaxTextMessage = 160;
    private readonly Dictionary<string, Room> rooms = [];

    internal static byte[] Key(string value)
    {
        if (value.Length != 43 || !Base64Url.IsValid(value)) throw new FormatException("Invalid key.");
        var bytes = Base64Url.DecodeFromChars(value);
        if (bytes.Length != 32 || Base64Url.EncodeToString(bytes) != value) throw new FormatException("Invalid key.");
        return bytes;
    }

    internal async Task Publish(WebSocket socket, bool hostSupportsH264, CancellationToken stop)
    {
        await using var host = new Endpoint(socket, stop);
        var challenge = Base64Url.EncodeToString(RandomNumberGenerator.GetBytes(32));
        if (!await host.TextAsync(challenge, stop)) return;
        var request = (await host.HelloAsync(TimeSpan.FromSeconds(8))).Split('.');
        if (request.Length != 3 || request[1] is not ("3600" or "86400" or "604800")) return;
        var name = request[0];
        _ = Key(name);
        var transcript = Encoding.ASCII.GetBytes($"Casement publish v1\n{challenge}\n{name}\n{request[1]}");
        if (!CryptographicOperations.FixedTimeEquals(HMACSHA256.HashData(publishKey, transcript), Key(request[2]))) return;

        using var lifetime = CancellationTokenSource.CreateLinkedTokenSource(stop);
        lifetime.CancelAfter(TimeSpan.FromSeconds(int.Parse(request[1])));
        using var lifetimeLink = host.BindLifetime(lifetime.Token);
        var room = new Room(host, lifetime.Token, hostSupportsH264);
        lock (rooms)
        {
            if (rooms.Count >= 16 || !rooms.TryAdd(name, room)) return;
        }
        var receiveBuffer = ArrayPool<byte>.Shared.Rent(MaxFrame + 1);
        try
        {
            if (!await host.TextAsync("ready", lifetime.Token)) return;
            while (true)
            {
                var read = await host.ReadAsync(receiveBuffer, MaxFrame);
                if (read.Kind == WebSocketMessageType.Text)
                {
                    switch (Encoding.ASCII.GetString(receiveBuffer.AsSpan(0, read.Length)))
                    {
                        case "listen": room.Listen(); break;
                        case "kick": room.Disconnect(); break;
                        default: return;
                    }
                }
                else if (room.Viewer is { } viewer)
                {
                    if (!await viewer.ForwardBinaryAsync(receiveBuffer, read.Length, lifetime.Token))
                    {
                        viewer.Abort();
                    }
                }
            }
        }
        finally
        {
            ArrayPool<byte>.Shared.Return(receiveBuffer);
            lock (rooms) rooms.Remove(name);
            await lifetime.CancelAsync();
            room.Disconnect();
        }
    }

    internal async Task Watch(WebSocket socket, CancellationToken stop)
    {
        await using var viewer = new Endpoint(socket, stop);
        var name = await viewer.HelloAsync(TimeSpan.FromSeconds(8));
        _ = Key(name);
        Room? room;
        lock (rooms) rooms.TryGetValue(name, out room);
        if (room == null || !room.Join(viewer)) return;
        using var roomLink = viewer.BindLifetime(room.End);
        var inputBuffer = ArrayPool<byte>.Shared.Rent(MaxViewerMessage + 1);
        try
        {
            if (!await room.Host.TextAsync("join", room.End)) return;
            if (room.HostSupportsH264 && !await viewer.TextAsync("caps h264", room.End)) return;
            while (true)
            {
                var read = await viewer.ReadAsync(inputBuffer, MaxViewerMessage);
                if (read.Kind != WebSocketMessageType.Binary) return;
                if (!await room.Host.ForwardBinaryAsync(inputBuffer, read.Length, room.End)) return;
            }
        }
        finally
        {
            ArrayPool<byte>.Shared.Return(inputBuffer);
            room.Leave();
            if (!room.End.IsCancellationRequested)
            {
                try { await room.Host.TextAsync("left", room.End); }
                catch (Exception e) when (e is WebSocketException or OperationCanceledException or ObjectDisposedException or ChannelClosedException) { }
            }
        }
    }

    private sealed class Room(Endpoint host, CancellationToken end, bool hostSupportsH264)
    {
        private bool listening;
        private Endpoint? viewer;
        internal Endpoint Host => host;
        internal CancellationToken End => end;
        internal bool HostSupportsH264 => hostSupportsH264;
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

    private readonly struct OutboundMessage(byte[]? pooledBuffer, ReadOnlyMemory<byte> data, WebSocketMessageType kind)
    {
        public readonly byte[]? PooledBuffer = pooledBuffer;
        public readonly ReadOnlyMemory<byte> Data = data;
        public readonly WebSocketMessageType Kind = kind;

        public void Return()
        {
            if (PooledBuffer is not null)
                ArrayPool<byte>.Shared.Return(PooledBuffer);
        }
    }

    // Decoupled receive and bounded-channel write loops per WebSocket.
    // Reuses per-endpoint timeout CTSs and pooled buffers to avoid per-frame allocations.
    private sealed class Endpoint : IAsyncDisposable
    {
        private const int OutboundCapacity = 32;
        private const int MaxMessagesPerSecond = 240;
        private const int MaxBytesPerSecond = 20 * 1024 * 1024;
        private static readonly TimeSpan IoTimeout = TimeSpan.FromSeconds(10);

        private readonly WebSocket socket;
        private readonly Channel<OutboundMessage> outbound;
        private readonly CancellationTokenSource endpointCts = new();
        private readonly CancellationTokenRegistration stopRegistration;
        private readonly CancellationTokenSource readTimeoutCts = new();
        private readonly CancellationTokenRegistration readStopRegistration;
        private readonly CancellationTokenSource sendTimeoutCts = new();
        private readonly CancellationTokenRegistration sendStopRegistration;
        private readonly Task writerTask;

        private long start = Stopwatch.GetTimestamp();
        private int messages;
        private int bytes;

        internal Endpoint(WebSocket socket, CancellationToken stop)
        {
            this.socket = socket;
            outbound = Channel.CreateBounded<OutboundMessage>(new BoundedChannelOptions(OutboundCapacity)
            {
                SingleReader = true,
                SingleWriter = false,
                FullMode = BoundedChannelFullMode.Wait
            });
            stopRegistration = stop.UnsafeRegister(static s => ((CancellationTokenSource)s!).Cancel(), endpointCts);
            readStopRegistration = endpointCts.Token.UnsafeRegister(static s => ((CancellationTokenSource)s!).Cancel(), readTimeoutCts);
            sendStopRegistration = endpointCts.Token.UnsafeRegister(static s => ((CancellationTokenSource)s!).Cancel(), sendTimeoutCts);
            writerTask = RunWriterAsync();
        }

        internal CancellationTokenRegistration BindLifetime(CancellationToken lifetime) =>
            lifetime.UnsafeRegister(static s => ((CancellationTokenSource)s!).Cancel(), endpointCts);

        internal void Abort()
        {
            try { endpointCts.Cancel(); } catch (ObjectDisposedException) { }
            try { socket.Abort(); } catch (ObjectDisposedException) { }
        }

        internal async Task<string> HelloAsync(TimeSpan timeout)
        {
            var buffer = ArrayPool<byte>.Shared.Rent(MaxTextMessage + 1);
            try
            {
                readTimeoutCts.CancelAfter(timeout);
                try
                {
                    var read = await ReadAsync(buffer, MaxTextMessage, alreadyArmed: true);
                    if (read.Kind != WebSocketMessageType.Text) throw new InvalidDataException();
                    return Encoding.ASCII.GetString(buffer.AsSpan(0, read.Length));
                }
                finally
                {
                    if (!readTimeoutCts.IsCancellationRequested)
                        readTimeoutCts.CancelAfter(Timeout.InfiniteTimeSpan);
                }
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(buffer);
            }
        }

        internal async Task<(WebSocketMessageType Kind, int Length)> ReadAsync(byte[] buffer, int maxBytes, bool alreadyArmed = false)
        {
            var count = 0;
            var armed = alreadyArmed;
            // A read may contain less than one TCP segment, even for a single WebSocket
            // fragment. Leave room for a 2 MiB picture on a small-MTU connection.
            var limit = maxBytes > 1024 ? 4096 : 256;
            try
            {
                for (var parts = 0; parts < limit; parts++)
                {
                    var remaining = (maxBytes + 1) - count;
                    var read = await socket.ReceiveAsync(buffer.AsMemory(count, remaining), readTimeoutCts.Token);
                    count += read.Count;
                    if (count > maxBytes || read.MessageType == WebSocketMessageType.Close ||
                        read.MessageType == WebSocketMessageType.Text && count > MaxTextMessage)
                        throw new InvalidDataException();
                    if (!read.EndOfMessage)
                    {
                        if (!armed)
                        {
                            readTimeoutCts.CancelAfter(IoTimeout);
                            armed = true;
                        }
                        continue;
                    }
                    if (Stopwatch.GetElapsedTime(start) >= TimeSpan.FromSeconds(1))
                    {
                        start = Stopwatch.GetTimestamp();
                        messages = bytes = 0;
                    }
                    if (count == 0 || ++messages > MaxMessagesPerSecond || (bytes += count) > MaxBytesPerSecond)
                        throw new InvalidDataException();
                    return (read.MessageType, count);
                }
                throw new InvalidDataException();
            }
            finally
            {
                if (armed && !alreadyArmed && !readTimeoutCts.IsCancellationRequested)
                    readTimeoutCts.CancelAfter(Timeout.InfiniteTimeSpan);
            }
        }

        internal ValueTask<bool> TextAsync(string value, CancellationToken callerStop)
        {
            var payload = Encoding.ASCII.GetBytes(value);
            return EnqueueAsync(new OutboundMessage(null, payload, WebSocketMessageType.Text), callerStop);
        }

        internal async ValueTask<bool> ForwardBinaryAsync(byte[] source, int length, CancellationToken callerStop)
        {
            var copy = ArrayPool<byte>.Shared.Rent(length);
            var transferred = false;
            try
            {
                Buffer.BlockCopy(source, 0, copy, 0, length);
                var message = new OutboundMessage(copy, copy.AsMemory(0, length), WebSocketMessageType.Binary);
                transferred = await EnqueueAsync(message, callerStop);
                return transferred;
            }
            finally
            {
                if (!transferred)
                    ArrayPool<byte>.Shared.Return(copy);
            }
        }

        private async ValueTask<bool> EnqueueAsync(OutboundMessage message, CancellationToken callerStop)
        {
            try
            {
                if (endpointCts.IsCancellationRequested || callerStop.IsCancellationRequested) return false;
                if (outbound.Writer.TryWrite(message)) return true;
                while (await outbound.Writer.WaitToWriteAsync(endpointCts.Token))
                {
                    if (callerStop.IsCancellationRequested) return false;
                    if (outbound.Writer.TryWrite(message)) return true;
                }
                return false;
            }
            catch (Exception e) when (e is OperationCanceledException or ChannelClosedException or ObjectDisposedException)
            {
                return false;
            }
        }

        private async Task RunWriterAsync()
        {
            try
            {
                var reader = outbound.Reader;
                while (await reader.WaitToReadAsync(endpointCts.Token))
                {
                    while (reader.TryRead(out var msg))
                    {
                        try
                        {
                            sendTimeoutCts.CancelAfter(IoTimeout);
                            await socket.SendAsync(msg.Data, msg.Kind, true, sendTimeoutCts.Token);
                            if (!sendTimeoutCts.IsCancellationRequested)
                                sendTimeoutCts.CancelAfter(Timeout.InfiniteTimeSpan);
                        }
                        finally
                        {
                            msg.Return();
                        }
                    }
                }
            }
            catch (Exception e) when (e is WebSocketException or OperationCanceledException or ObjectDisposedException or IOException)
            {
                Abort();
            }
            finally
            {
                outbound.Writer.TryComplete();
                while (outbound.Reader.TryRead(out var remaining))
                {
                    remaining.Return();
                }
            }
        }

        public async ValueTask DisposeAsync()
        {
            outbound.Writer.TryComplete();
            try { endpointCts.Cancel(); } catch (ObjectDisposedException) { }
            try { await writerTask; } catch { }
            while (outbound.Reader.TryRead(out var remaining))
            {
                remaining.Return();
            }
            await stopRegistration.DisposeAsync();
            await readStopRegistration.DisposeAsync();
            await sendStopRegistration.DisposeAsync();
            readTimeoutCts.Dispose();
            sendTimeoutCts.Dispose();
            endpointCts.Dispose();
        }
    }
}
