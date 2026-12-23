using System.Buffers;
using System.Net;
using System.Net.Sockets;
using System.Text.Json;
using System.Threading.Channels;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using Vantage.Protocol.Messages;
using Vantage.Protocol.Net;
using Vantage.Protocol.Wire;

namespace Vantage.Protocol.Transport;

/// <summary>Settings for one <see cref="FramedConnection"/>.</summary>
public sealed record FramedConnectionOptions
{
    /// <summary>
    /// Decoded messages waiting to be taken before the reader stops reading, so a slow consumer
    /// (a file being written to disk) pushes back through TCP. The Mac host uses 64.
    /// </summary>
    public int MaxBufferedMessages { get; init; } = 64;

    /// <summary>Video frames queued (not yet written) above which new P-frames are dropped (spec §7.3).</summary>
    public int MaxQueuedVideoFrames { get; init; } = 4;

    /// <summary>Queued video bytes above which new P-frames are dropped.</summary>
    public int MaxQueuedVideoBytes { get; init; } = 2 * 1024 * 1024;

    /// <summary>
    /// Video frames queued at which no new encode starts (<see cref="IVideoLane.TryMarkBacklogged"/>).
    /// Below <see cref="MaxQueuedVideoFrames"/> by the encoder's two frames in flight, so those still
    /// fit when they come out and the picture needs no keyframe to catch up.
    /// </summary>
    public int EncodeStopVideoFrames { get; init; } = 2;

    /// <summary>Queued video bytes at which no new encode starts.</summary>
    public int EncodeStopVideoBytes { get; init; } = 1024 * 1024;

    /// <summary>
    /// <c>audioPacket</c>s queued (not yet written) above which new ones are refused: 50 is half a
    /// second, past which the client's jitter buffer would cut the backlog anyway.
    /// </summary>
    public int MaxQueuedAudioPackets { get; init; } = 50;
}

/// <summary>A frame kind this build doesn't know: its payload was read and skipped (spec §3).</summary>
/// <param name="RawKind">The kind byte.</param>
/// <param name="Length">Payload bytes skipped.</param>
public sealed record UnknownMessage(byte RawKind, uint Length) : IMessage
{
    public MessageKind Kind => (MessageKind)RawKind;
}

/// <summary>A known kind whose payload didn't decode. During the handshake: close; afterwards: log and drop.</summary>
/// <param name="MessageKind">The frame's kind.</param>
/// <param name="Error">Why it didn't decode.</param>
public sealed record UndecodableMessage(MessageKind MessageKind, Exception Error) : IMessage
{
    public MessageKind Kind => MessageKind;
}

/// <summary>
/// One framed TCP connection (Swift <c>MessageChannel</c>): exact reads of header then payload;
/// one writer task that writes whole frames in order from three lanes — control first, then
/// video, then bulk — so a 256 KiB file chunk or a keyframe never interleaves with another frame
/// and a pong never waits behind a queue of video. The video lane is bounded: at
/// <see cref="FramedConnectionOptions.EncodeStopVideoFrames"/> frames the pipeline stops encoding, and past
/// <see cref="FramedConnectionOptions.MaxQueuedVideoFrames"/> frames or
/// <see cref="FramedConnectionOptions.MaxQueuedVideoBytes"/> bytes, new droppable frames (P-frames)
/// are refused whole, and the sender forces an IDR once the lane drains. Audio packets ride the
/// control lane (<see cref="PostAudio"/>): 10 ms of sound is ~180 bytes, so it costs a pong
/// nothing to wait behind one, while behind video or file chunks it would arrive in bursts the
/// client's buffer has to cut.
/// </summary>
public sealed class FramedConnection : IAsyncDisposable, IVideoLane
{
    /// <summary>Socket send/receive buffer target (1 MiB) to absorb 4K IDR bursts without kernel backpressure stalls.</summary>
    public const int SocketBufferBytes = 1024 * 1024;
    /// <summary>The smallest send buffer <see cref="SizeSendBuffer"/> sets.</summary>
    public const int MinSendBufferBytes = 256 * 1024;
    /// <summary>Userspace read buffer (64 KiB) so small input/control bursts drain in a single syscall.</summary>
    private const int ReadBufferBytes = 64 * 1024;
    /// <summary>Maximum coalesced small-frame write batch (64 KiB).</summary>
    private const int WriteCoalesceBytes = 64 * 1024;
    private const int MaxCoalescedFrames = 32;

    private readonly Socket _socket;
    private readonly FramedConnectionOptions _options;
    private readonly ILogger _log;
    private readonly Channel<IMessage> _inbound;
    private readonly CancellationTokenSource _closing = new();
    private readonly Lock _lock = new();
    private readonly Queue<Outbound> _control = new();
    private readonly Queue<Outbound> _video = new();
    private readonly Queue<Outbound> _bulk = new();
    private readonly SemaphoreSlim _wake = new(0, 1);
    private readonly TaskCompletionSource _closed = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private int _videoBytes;
    private int _videoFrames; // in _video, not counting a videoConfig
    private int _sendBufferBytes = SocketBufferBytes;
    private int _audioPackets;
    private bool _wakeSignaled;
    private bool _started;
    private bool _isClosed;

    /// <summary>Wraps a connected socket (tunes it for the protocol). Call <see cref="Start"/>.</summary>
    public FramedConnection(Socket socket, FramedConnectionOptions? options = null, ILogger? logger = null)
    {
        _socket = socket;
        _options = options ?? new FramedConnectionOptions();
        _log = logger ?? NullLogger.Instance;
        _inbound = Channel.CreateBounded<IMessage>(new BoundedChannelOptions(Math.Max(1, _options.MaxBufferedMessages))
        {
            SingleReader = true,
            SingleWriter = true,
            FullMode = BoundedChannelFullMode.Wait,
        });
        ConfigureSocket(socket);
        var remote = socket.RemoteEndPoint as IPEndPoint;
        RemoteEndPoint = remote ?? new IPEndPoint(IPAddress.None, 0);
        PeerAddress = PeerPolicy.Normalize(RemoteEndPoint.Address);
    }

    /// <summary>The peer's address and port.</summary>
    public IPEndPoint RemoteEndPoint { get; }

    /// <summary>The peer's address, IPv4-mapped addresses mapped to IPv4.</summary>
    public IPAddress PeerAddress { get; }

    /// <summary>Completes when the connection has closed (either side, or an error).</summary>
    public Task Completion => _closed.Task;

    /// <summary>Whether the connection has closed.</summary>
    public bool IsClosed
    {
        get { lock (_lock) return _isClosed; }
    }

    /// <summary>Why it closed, when it was an error.</summary>
    public Exception? CloseError { get; private set; }

    /// <summary>Video frames queued and not yet written.</summary>
    public int QueuedVideoFrames
    {
        get { lock (_lock) return _video.Count; }
    }

    /// <inheritdoc />
    public bool IsVideoBacklogged
    {
        get { lock (_lock) return VideoBackloggedLocked(); }
    }

    /// <inheritdoc />
    public bool TryMarkBacklogged()
    {
        lock (_lock)
        {
            if (_isClosed || !VideoBackloggedLocked()) return false;
            _videoDropped = true;
            return true;
        }
    }

    /// <summary>Raised (writer thread) when the video lane empties after it refused a frame or held an encode back.</summary>
    public event Action? VideoDrained;

    private bool _videoDropped;

    /// <summary>
    /// The TCP tuning of <c>VantageNetwork.tcpParameters()</c>: no Nagle, 1 MiB send/receive
    /// buffers, keepalive after 5 s idle, every 2 s, 3 probes (about 11 s to notice a dead peer).
    /// </summary>
    public static void ConfigureSocket(Socket socket)
    {
        socket.NoDelay = true;
        try
        {
            socket.SendBufferSize = SocketBufferBytes;
            socket.ReceiveBufferSize = SocketBufferBytes;
        }
        catch (SocketException)
        {
            // Platforms that cap socket buffers keep their default.
        }
        socket.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.KeepAlive, true);
        try
        {
            socket.SetSocketOption(SocketOptionLevel.Tcp, SocketOptionName.TcpKeepAliveTime, 5);
            socket.SetSocketOption(SocketOptionLevel.Tcp, SocketOptionName.TcpKeepAliveInterval, 2);
            socket.SetSocketOption(SocketOptionLevel.Tcp, SocketOptionName.TcpKeepAliveRetryCount, 3);
        }
        catch (SocketException)
        {
            // Older platforms: plain keepalive still helps.
        }
    }

    /// <summary>
    /// Sizes the send buffer for a live stream (screen sessions; a file channel keeps
    /// <see cref="SocketBufferBytes"/>): 1 MiB at 10 Mbit/s is most of a second of old picture, sent
    /// before anything newer once the link slows down. Call it again as the bitrate moves.
    /// </summary>
    /// <param name="bitrateKbps">The stream's bitrate.</param>
    /// <param name="roundTripMillis">The link's round trip without queueing, or NaN while unknown.</param>
    public void SizeSendBuffer(int bitrateKbps, double roundTripMillis)
    {
        try
        {
            var bytes = SendBufferBytesFor(bitrateKbps, roundTripMillis, IdealSendBacklog());
            if (bytes == _sendBufferBytes) return;
            _socket.SendBufferSize = bytes;
            _sendBufferBytes = bytes;
        }
        catch (Exception error) when (error is SocketException or ObjectDisposedException)
        {
            // Closing, or a platform that won't: the buffer stays as it is.
        }
    }

    /// <summary>
    /// 100 ms of the bitrate, or two round trips when that is more (less would cap a long-distance
    /// link's throughput), never under what TCP says it needs to keep the link full
    /// (<paramref name="idealBacklog"/>); in 64 KiB steps from <see cref="MinSendBufferBytes"/> to
    /// <see cref="SocketBufferBytes"/>.
    /// </summary>
    public static int SendBufferBytesFor(int bitrateKbps, double roundTripMillis, long idealBacklog)
    {
        const long step = 64 * 1024;
        var millis = double.IsFinite(roundTripMillis) ? Math.Max(100, roundTripMillis * 2) : 100;
        var wanted = Math.Max((long)(bitrateKbps * millis / 8), idealBacklog); // kbit/s × ms = bits
        return (int)Math.Clamp((wanted + step - 1) / step * step, MinSendBufferBytes, SocketBufferBytes);
    }

    /// <summary><c>SIO_IDEAL_SEND_BACKLOG_QUERY</c>: the bytes Windows wants queued to keep this connection's window full; 0 elsewhere.</summary>
    private long IdealSendBacklog()
    {
        const int idealSendBacklogQuery = 0x4004747B;
        if (!OperatingSystem.IsWindows()) return 0;
        try
        {
            var answer = new byte[4];
            return _socket.IOControl(idealSendBacklogQuery, null, answer) == answer.Length ? BitConverter.ToUInt32(answer) : 0;
        }
        catch (SocketException)
        {
            return 0;
        }
    }

    /// <summary>Connects to <paramref name="host"/>:<paramref name="port"/> (8 s limit) and starts the connection.</summary>
    public static async Task<FramedConnection> ConnectAsync(string host, int port, FramedConnectionOptions? options = null,
                                                             ILogger? logger = null, CancellationToken cancellationToken = default)
    {
        var addresses = await Dns.GetHostAddressesAsync(host, cancellationToken).ConfigureAwait(false);
        var address = addresses.First();
        var socket = new Socket(address.AddressFamily, SocketType.Stream, ProtocolType.Tcp);
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        timeout.CancelAfter(TimeSpan.FromSeconds(8));
        try
        {
            await socket.ConnectAsync(new IPEndPoint(address, port), timeout.Token).ConfigureAwait(false);
        }
        catch
        {
            socket.Dispose();
            throw;
        }
        var connection = new FramedConnection(socket, options, logger);
        connection.Start();
        return connection;
    }

    /// <summary>Starts the reader and writer.</summary>
    public void Start()
    {
        lock (_lock)
        {
            if (_started) return;
            _started = true;
        }
        _ = Task.Run(ReadLoopAsync);
        _ = Task.Run(WriteLoopAsync);
    }

    /// <summary>
    /// The next message, or null once the connection has closed. Unknown kinds arrive as
    /// <see cref="UnknownMessage"/>, bad payloads as <see cref="UndecodableMessage"/>. One reader at a time.
    /// </summary>
    public async ValueTask<IMessage?> ReceiveAsync(CancellationToken cancellationToken = default)
    {
        try
        {
            return await _inbound.Reader.ReadAsync(cancellationToken).ConfigureAwait(false);
        }
        catch (ChannelClosedException)
        {
            return null;
        }
    }

    /// <summary>Takes the next already-buffered inbound message without waiting, if any.</summary>
    public bool TryReceive(out IMessage? message) => _inbound.Reader.TryRead(out message);

    /// <summary>Queues a control message and completes when it has been written to the socket. Throws if the connection closes first.</summary>
    public Task SendAsync(IMessage message)
    {
        var outbound = new Outbound(MessageCodec.EncodeFramePooled(message), null, IsVideo: false, Droppable: false,
                                    new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously), null);
        Enqueue(_control, outbound);
        return outbound.Done!.Task;
    }

    /// <summary>Queues a control message without waiting (replies from a receive loop, pongs, status).</summary>
    public void Post(IMessage message) =>
        Enqueue(_control, new Outbound(MessageCodec.EncodeFramePooled(message), null, false, false, null, null));

    /// <summary>
    /// Queues a video-lane message (<c>videoConfig</c>, <c>videoFrame</c>). A
    /// <paramref name="droppable"/> one (a P-frame) is refused whole, returning false, while the
    /// lane is over its limits; the caller must then force an IDR (wait for <see cref="VideoDrained"/>).
    /// When a non-droppable frame (keyframe or config) arrives at frame capacity, stale queued
    /// droppable deltas are dropped while preserving prior keyframes and configs.
    /// </summary>
    public bool PostVideo(IMessage message, bool droppable)
    {
        lock (_lock)
        {
            if (_isClosed) return false;
            if (droppable && VideoFullLocked())
            {
                _videoDropped = true;
                return false;
            }
        }
        var pooled = MessageCodec.EncodeFramePooled(message);
        return EnqueueVideo(new Outbound(pooled, null, IsVideo: true, Droppable: droppable, null, null, IsFrame: message is VideoFrame));
    }

    /// <inheritdoc />
    public bool PostVideoFrame(VideoFrame frame, PooledBuffer? preFramed, bool droppable)
    {
        if (preFramed is null) return PostVideo(frame, droppable);
        lock (_lock)
        {
            if (_isClosed)
            {
                preFramed.Dispose();
                return false;
            }
            if (droppable && VideoFullLocked())
            {
                _videoDropped = true;
                preFramed.Dispose();
                return false;
            }
        }
        frame.WriteWireHeaders(preFramed.Span);
        return EnqueueVideo(new Outbound(preFramed, null, IsVideo: true, Droppable: droppable, null, null, IsFrame: true));
    }

    /// <summary>
    /// Queues an <c>audioPacket</c> on the control lane without waiting. Refused (false) while
    /// <see cref="FramedConnectionOptions.MaxQueuedAudioPackets"/> are already waiting, so a stalled
    /// socket can't pile up sound: the client sees a sequence gap and resets its decoder, then
    /// carries on with current audio instead of seconds-old audio.
    /// </summary>
    public bool PostAudio(IMessage message)
    {
        lock (_lock)
        {
            if (_isClosed || _audioPackets >= _options.MaxQueuedAudioPackets) return false;
            _audioPackets++;
        }
        Enqueue(_control, new Outbound(MessageCodec.EncodeFramePooled(message), null, IsVideo: false, Droppable: false, null, null, IsAudio: true));
        return true;
    }

    /// <summary>
    /// Queues a bulk message (file chunks, clipboard) behind control and video. <paramref name="completion"/>
    /// runs once it has been written (null) or failed; use it to keep a few chunks in flight.
    /// </summary>
    public void PostBulk(IMessage message, Action<Exception?>? completion = null)
    {
        PooledBuffer frame;
        try
        {
            frame = MessageCodec.EncodeFramePooled(message);
        }
        catch (Exception error)
        {
            completion?.Invoke(error);
            return;
        }
        Enqueue(_bulk, new Outbound(frame, null, false, false, null, completion));
    }

    /// <summary>Queues an already-framed message on the control lane (tests: unknown kinds, bad payloads).</summary>
    internal void PostRaw(byte[] frame) => Enqueue(_control, new Outbound(null, frame, false, false, null, null));

    /// <summary>Closes the connection; queued sends fail, <see cref="ReceiveAsync"/> returns null.</summary>
    public void Close() => Finish(null);

    /// <inheritdoc />
    public ValueTask DisposeAsync()
    {
        Close();
        return ValueTask.CompletedTask;
    }

    private bool VideoFullLocked() =>
        _video.Count >= _options.MaxQueuedVideoFrames || _videoBytes >= _options.MaxQueuedVideoBytes;

    private bool VideoBackloggedLocked() =>
        _videoFrames >= _options.EncodeStopVideoFrames || _videoBytes >= _options.EncodeStopVideoBytes || VideoFullLocked();

    private bool EnqueueVideo(Outbound outbound)
    {
        List<Outbound>? dropped = null;
        lock (_lock)
        {
            if (_isClosed)
            {
                outbound.Release();
                return false;
            }
            if (outbound.Droppable && VideoFullLocked())
            {
                _videoDropped = true;
                outbound.Release();
                return false;
            }
            // If a non-droppable keyframe/config arrives while the video lane is at its frame cap,
            // evict stale queued droppable deltas while strictly preserving earlier keyframes/configs.
            if (!outbound.Droppable && _video.Count >= _options.MaxQueuedVideoFrames)
            {
                var count = _video.Count;
                for (var i = 0; i < count; i++)
                {
                    var existing = _video.Dequeue();
                    if (existing.Droppable)
                    {
                        _videoBytes -= existing.Length;
                        if (existing.IsFrame) _videoFrames--;
                        (dropped ??= []).Add(existing);
                    }
                    else
                    {
                        _video.Enqueue(existing);
                    }
                }
            }
            _video.Enqueue(outbound);
            _videoBytes += outbound.Length;
            if (outbound.IsFrame) _videoFrames++;
            SignalWriterLocked();
        }
        if (dropped is not null)
        {
            foreach (var item in dropped) item.Release();
        }
        return true;
    }

    private void Enqueue(Queue<Outbound> lane, Outbound outbound)
    {
        lock (_lock)
        {
            if (!_isClosed)
            {
                lane.Enqueue(outbound);
                SignalWriterLocked();
                return;
            }
        }
        Fail(outbound, new IOException("The connection is closed."));
    }

    private void SignalWriterLocked()
    {
        if (!_wakeSignaled)
        {
            _wakeSignaled = true;
            _wake.Release();
        }
    }

    private bool TryPeekNextLengthLocked(out int length)
    {
        if (_control.TryPeek(out var c)) { length = c.Length; return true; }
        if (_video.TryPeek(out var v)) { length = v.Length; return true; }
        if (_bulk.TryPeek(out var b)) { length = b.Length; return true; }
        length = 0;
        return false;
    }

    private Outbound? DequeueLocked()
    {
        if (_control.Count > 0)
        {
            var control = _control.Dequeue();
            if (control.IsAudio) _audioPackets--;
            return control;
        }
        if (_video.Count > 0)
        {
            var next = _video.Dequeue();
            _videoBytes -= next.Length;
            if (next.IsFrame) _videoFrames--;
            return next;
        }
        return _bulk.Count > 0 ? _bulk.Dequeue() : null;
    }

    private async Task WriteLoopAsync()
    {
        var token = _closing.Token;
        var batch = new List<Outbound>(MaxCoalescedFrames);
        var coalesceBuffer = ArrayPool<byte>.Shared.Rent(WriteCoalesceBytes);
        try
        {
            while (true)
            {
                batch.Clear();
                var batchBytes = 0;
                var sentVideo = false;
                var drained = false;
                lock (_lock)
                {
                    if (DequeueLocked() is { } first)
                    {
                        batch.Add(first);
                        batchBytes = first.Length;
                        sentVideo = first.IsVideo;
                        if (batchBytes <= WriteCoalesceBytes)
                        {
                            while (batch.Count < MaxCoalescedFrames
                                && TryPeekNextLengthLocked(out var nextLen)
                                && batchBytes + nextLen <= WriteCoalesceBytes)
                            {
                                var extra = DequeueLocked()!;
                                batch.Add(extra);
                                batchBytes += extra.Length;
                                sentVideo |= extra.IsVideo;
                            }
                        }
                        drained = sentVideo && _video.Count == 0 && _videoDropped;
                    }
                    else
                    {
                        _wake.Wait(0);
                        _wakeSignaled = false;
                    }
                }
                if (batch.Count == 0)
                {
                    await _wake.WaitAsync(token).ConfigureAwait(false);
                    continue;
                }

                if (batch.Count == 1)
                {
                    await SendAllAsync(batch[0].Memory, token).ConfigureAwait(false);
                }
                else
                {
                    var offset = 0;
                    foreach (var item in batch)
                    {
                        item.Memory.Span.CopyTo(coalesceBuffer.AsSpan(offset));
                        offset += item.Length;
                    }
                    await SendAllAsync(coalesceBuffer.AsMemory(0, offset), token).ConfigureAwait(false);
                }

                for (var i = 0; i < batch.Count; i++)
                {
                    var done = batch[i];
                    done.Release();
                    done.Done?.TrySetResult();
                    done.Completion?.Invoke(null);
                }
                batch.Clear();
                if (drained)
                {
                    lock (_lock) _videoDropped = false;
                    VideoDrained?.Invoke();
                }
            }
        }
        catch (Exception error) when (error is OperationCanceledException or ObjectDisposedException)
        {
            Finish(null);
            foreach (var item in batch) Fail(item, new IOException("The connection was closed."));
        }
        catch (Exception error)
        {
            Finish(error);
            foreach (var item in batch) Fail(item, new IOException("The connection was lost.", error));
        }
        finally
        {
            ArrayPool<byte>.Shared.Return(coalesceBuffer);
        }
    }

    private async ValueTask SendAllAsync(ReadOnlyMemory<byte> data, CancellationToken token)
    {
        var written = 0;
        while (written < data.Length)
        {
            var sent = await _socket.SendAsync(data[written..], SocketFlags.None, token).ConfigureAwait(false);
            if (sent == 0) throw new IOException("The connection closed while writing.");
            written += sent;
        }
    }

    private async Task ReadLoopAsync()
    {
        var token = _closing.Token;
        var readBuffer = ArrayPool<byte>.Shared.Rent(ReadBufferBytes);
        var readPos = 0;
        var readLen = 0;
        try
        {
            while (true)
            {
                // Ensure the 8-byte frame header is buffered; clean EOF only at a frame boundary.
                if (readLen - readPos < Frame.HeaderLength)
                {
                    var gotHeader = await FillAtLeastAsync(Frame.HeaderLength, allowCleanEofAtZero: true).ConfigureAwait(false);
                    if (!gotHeader) break;
                }
                var parsed = Frame.ReadHeader(readBuffer.AsSpan(readPos, Frame.HeaderLength));
                readPos += Frame.HeaderLength;

                IMessage message;
                if (!parsed.IsKnownKind)
                {
                    if (parsed.Length > 0) await SkipBufferedAsync((int)parsed.Length).ConfigureAwait(false);
                    message = new UnknownMessage(parsed.RawKind, parsed.Length);
                }
                else if (parsed.Length == 0)
                {
                    message = DecodeSafe(parsed.Kind, ReadOnlyMemory<byte>.Empty);
                }
                else if (!RetainsPayloadBuffer(parsed.Kind) && parsed.Length <= ReadBufferBytes)
                {
                    var length = (int)parsed.Length;
                    if (readLen - readPos < length)
                        await FillAtLeastAsync(length, allowCleanEofAtZero: false).ConfigureAwait(false);
                    message = DecodeSafe(parsed.Kind, readBuffer.AsMemory(readPos, length));
                    readPos += length;
                }
                else
                {
                    var payload = new byte[parsed.Length];
                    await ReadIntoAsync(payload).ConfigureAwait(false);
                    message = DecodeSafe(parsed.Kind, payload);
                }
                await _inbound.Writer.WriteAsync(message, token).ConfigureAwait(false);
            }
            Finish(null);
        }
        catch (Exception error) when (error is OperationCanceledException or ObjectDisposedException)
        {
            Finish(null);
        }
        catch (Exception error)
        {
            if (!IsClosed) _log.LogDebug("receive loop ended: {Error}", error.Message);
            Finish(error);
        }
        finally
        {
            ArrayPool<byte>.Shared.Return(readBuffer);
        }

        async ValueTask<bool> FillAtLeastAsync(int needed, bool allowCleanEofAtZero)
        {
            var available = readLen - readPos;
            if (available >= needed) return true;
            if (readPos > 0)
            {
                if (available > 0) Buffer.BlockCopy(readBuffer, readPos, readBuffer, 0, available);
                readPos = 0;
                readLen = available;
            }
            while (readLen < needed)
            {
                var count = await _socket.ReceiveAsync(readBuffer.AsMemory(readLen, ReadBufferBytes - readLen), SocketFlags.None, token).ConfigureAwait(false);
                if (count == 0)
                {
                    if (allowCleanEofAtZero && readLen == 0) return false;
                    throw new IOException("The connection closed in the middle of a message.");
                }
                readLen += count;
            }
            return true;
        }

        async ValueTask ReadIntoAsync(byte[] destination)
        {
            var copied = 0;
            var available = readLen - readPos;
            if (available > 0)
            {
                var take = Math.Min(available, destination.Length);
                Buffer.BlockCopy(readBuffer, readPos, destination, 0, take);
                readPos += take;
                copied += take;
            }
            while (copied < destination.Length)
            {
                var count = await _socket.ReceiveAsync(destination.AsMemory(copied), SocketFlags.None, token).ConfigureAwait(false);
                if (count == 0) throw new IOException("The connection closed in the middle of a message.");
                copied += count;
            }
        }

        async ValueTask SkipBufferedAsync(int remaining)
        {
            var available = readLen - readPos;
            if (available > 0)
            {
                var take = Math.Min(available, remaining);
                readPos += take;
                remaining -= take;
            }
            while (remaining > 0)
            {
                var count = await _socket.ReceiveAsync(readBuffer.AsMemory(0, Math.Min(remaining, ReadBufferBytes)), SocketFlags.None, token).ConfigureAwait(false);
                if (count == 0) throw new IOException("The connection closed in the middle of a message.");
                remaining -= count;
            }
        }
    }

    private static IMessage DecodeSafe(MessageKind kind, ReadOnlyMemory<byte> payload)
    {
        try
        {
            return MessageCodec.Decode(kind, payload);
        }
        catch (Exception error) when (error is JsonException or WireFormatException or FrameException or FormatException or NotSupportedException)
        {
            return new UndecodableMessage(kind, error);
        }
    }

    /// <summary>Binary kinds whose decoded object retains a slice of the payload buffer rather than copying out fields.</summary>
    private static bool RetainsPayloadBuffer(MessageKind kind) => kind is
        MessageKind.VideoFrame or MessageKind.StillFrame or MessageKind.AudioPacket
        or MessageKind.MicAudio or MessageKind.LiveMicAudio or MessageKind.FileChunkToClient or MessageKind.FileChunkToHost;

    private void Finish(Exception? error)
    {
        List<Outbound> pending;
        lock (_lock)
        {
            if (_isClosed) return;
            _isClosed = true;
            CloseError = error;
            pending = [.. _control, .. _video, .. _bulk];
            _control.Clear();
            _video.Clear();
            _bulk.Clear();
            _videoBytes = 0;
            _videoFrames = 0;
            _audioPackets = 0;
        }
        _closing.Cancel();
        try
        {
            _socket.Shutdown(SocketShutdown.Both);
        }
        catch (Exception shutdownError) when (shutdownError is SocketException or ObjectDisposedException)
        {
            // Already gone.
        }
        _socket.Dispose();
        _inbound.Writer.TryComplete();
        var failure = new IOException("The connection was closed.", error);
        foreach (var outbound in pending) Fail(outbound, failure);
        _closed.TrySetResult();
    }

    private static void Fail(Outbound outbound, Exception error)
    {
        outbound.Release();
        outbound.Done?.TrySetException(error);
        outbound.Completion?.Invoke(error);
    }

    private sealed class Outbound(PooledBuffer? pooled, byte[]? raw, bool IsVideo, bool Droppable, TaskCompletionSource? done, Action<Exception?>? completion, bool IsAudio = false, bool IsFrame = false)
    {
        public PooledBuffer? Pooled { get; } = pooled;
        public byte[]? Raw { get; } = raw;
        public bool IsVideo { get; } = IsVideo;
        public bool Droppable { get; } = Droppable;
        public TaskCompletionSource? Done { get; } = done;
        public Action<Exception?>? Completion { get; } = completion;
        public bool IsAudio { get; } = IsAudio;
        /// <summary>A <c>videoFrame</c>, not the <c>videoConfig</c> ahead of one.</summary>
        public bool IsFrame { get; } = IsFrame;

        public int Length => Pooled?.Length ?? Raw!.Length;
        public ReadOnlyMemory<byte> Memory => Pooled is not null ? Pooled.Memory : Raw!;
        public void Release() => Pooled?.Dispose();
    }
}
