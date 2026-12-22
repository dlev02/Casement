using Microsoft.Extensions.Logging.Abstractions;
using Vantage.Protocol.Host;
using Vantage.Protocol.Input;
using Vantage.Protocol.Messages;

namespace Vantage.Protocol.Tests;

public sealed class LiveMicAndInputOnlyTests
{
    private sealed class FakeLiveMicOutput : ILiveMicOutput
    {
        private readonly Lock _lock = new();
        private readonly Dictionary<Guid, Action<LiveMicStatus>> _subscribers = [];
        private Guid? _holder;
        private Guid? _streamId;

        public void ListeningChanged(bool listening)
        {
            lock (_lock)
            {
                foreach (var (id, callback) in _subscribers)
                    callback(Status(id) with { HostListening = listening });
            }
        }

        public readonly List<LiveMicAudio> Written = [];
        public readonly List<Guid> EndedHolders = [];
        public int ActiveSubscribers { get { lock (_lock) return _subscribers.Count; } }

        public LiveMicStatus Status(Guid holder)
        {
            lock (_lock)
            {
                if (_holder is { } active)
                {
                    return active == holder
                        ? new LiveMicStatus { State = LiveMicState.Active, StreamId = _streamId }
                        : new LiveMicStatus { State = LiveMicState.Busy, Message = "Busy" };
                }
                return new LiveMicStatus { State = LiveMicState.Ready };
            }
        }

        public LiveMicStatus Start(Guid streamId, Guid holder)
        {
            List<Action<LiveMicStatus>> notifyBusy = [];
            lock (_lock)
            {
                if (_holder is { } active && active != holder)
                    return new LiveMicStatus { State = LiveMicState.Busy, Message = "Busy" };
                _holder = holder;
                _streamId = streamId;
                foreach (var (id, cb) in _subscribers)
                {
                    if (id != holder) notifyBusy.Add(cb);
                }
            }
            foreach (var cb in notifyBusy) cb(new LiveMicStatus { State = LiveMicState.Busy, Message = "Busy" });
            return new LiveMicStatus { State = LiveMicState.Active, StreamId = streamId };
        }

        public void Write(LiveMicAudio audio, Guid holder)
        {
            lock (_lock)
            {
                if (_holder != holder || _streamId != audio.StreamId) return;
                Written.Add(audio);
            }
        }

        public void Stop(Guid? streamId, Guid holder)
        {
            List<Action<LiveMicStatus>> notify = [];
            lock (_lock)
            {
                if (_holder != holder) return;
                if (streamId is { } expected && _streamId != expected) return;
                _holder = null;
                _streamId = null;
                foreach (var (id, cb) in _subscribers)
                {
                    if (id != holder) notify.Add(cb);
                }
            }
            foreach (var cb in notify) cb(new LiveMicStatus { State = LiveMicState.Ready });
        }

        public void SessionEnded(Guid holder)
        {
            lock (_lock) EndedHolders.Add(holder);
            Unsubscribe(holder);
            Stop(null, holder);
        }

        public void Subscribe(Guid holder, Action<LiveMicStatus> onChange)
        {
            lock (_lock) _subscribers[holder] = onChange;
        }

        public void Unsubscribe(Guid holder)
        {
            lock (_lock) _subscribers.Remove(holder);
        }
    }

    private sealed class MutableStatusSource : IHostStatusSource
    {
        private readonly Lock _lock = new();
        private readonly List<Action> _watchers = [];
        private HostConditions _current = new(IsScreenLocked: false, IsSecureDesktop: false, IsDisplayAsleep: false, Message: null);

        public HostConditions Current { get { lock (_lock) return _current; } }

        public void SetLocked(bool locked)
        {
            List<Action> callbacks;
            lock (_lock)
            {
                _current = _current with { IsScreenLocked = locked, Message = locked ? "The PC is locked" : null };
                callbacks = [.. _watchers];
            }
            foreach (var cb in callbacks) cb();
        }

        public void SetDisplayAsleep(bool asleep)
        {
            List<Action> callbacks;
            lock (_lock)
            {
                _current = _current with { IsDisplayAsleep = asleep };
                callbacks = [.. _watchers];
            }
            foreach (var cb in callbacks) cb();
        }

        public IDisposable Watch(Action onChanged)
        {
            lock (_lock) _watchers.Add(onChanged);
            return new Sub(this, onChanged);
        }

        private sealed class Sub(MutableStatusSource owner, Action callback) : IDisposable
        {
            public void Dispose()
            {
                lock (owner._lock) owner._watchers.Remove(callback);
            }
        }
    }

    private sealed class RecordingInjector : IInputInjector
    {
        public readonly List<InputAction> Actions = [];
        public void Send(ReadOnlySpan<InputAction> actions)
        {
            foreach (var action in actions) Actions.Add(action);
        }
    }

    [Fact]
    public async Task LiveMicLifecycleEnforcesSingleLeaseAndStopsOnLockAndDisconnect()
    {
        var liveMic = new FakeLiveMicOutput();
        var status = new MutableStatusSource();
        await using var host = new TestHost(liveMic: liveMic, status: status);
        var client = new TestClient();

        // Screen session with liveMic receives initial Ready status.
        var (conn, _, result) = await client.ConnectAsync(host.Port, "246810", liveMic: true);
        Assert.Equal(AuthStatus.Ok, result.Status);
        Assert.True(result.Capabilities!.LiveMic);
        var initial = await Loopback.Next<LiveMicStatus>(conn);
        Assert.Equal(LiveMicState.Ready, initial.State);
        Assert.Equal(1, liveMic.ActiveSubscribers);

        liveMic.ListeningChanged(true);
        Assert.True((await Loopback.Next<LiveMicStatus>(conn)).HostListening);

        // Select display so status monitoring starts for lock transitions.
        await conn.SendAsync(new SelectDisplay { Selection = new DisplaySelection.Display(1), TargetFPS = 30, Quality = QualityPreset.Auto });
        await Loopback.Next<VideoFrame>(conn);

        // Start live mic and stream PCM16LE audio.
        var streamId = Guid.NewGuid();
        await conn.SendAsync(new LiveMicControl { Action = LiveMicAction.Start, StreamId = streamId, SampleRate = 48_000, Channels = 1 });
        var active = await Loopback.Next<LiveMicStatus>(conn);
        Assert.Equal((LiveMicState.Active, streamId), (active.State, active.StreamId));

        liveMic.ListeningChanged(false);
        var quiet = await Loopback.Next<LiveMicStatus>(conn);
        Assert.Equal((LiveMicState.Active, streamId), (quiet.State, quiet.StreamId));
        Assert.False(quiet.HostListening);

        // Another holder sees Busy and cannot steal the lease.
        var otherHolder = Guid.NewGuid();
        Assert.Equal(LiveMicState.Busy, liveMic.Status(otherHolder).State);
        Assert.Equal(LiveMicState.Busy, liveMic.Start(Guid.NewGuid(), otherHolder).State);

        var pcm = new byte[] { 0x00, 0x10, 0x00, 0xF0 };
        await conn.SendAsync(new LiveMicAudio { StreamId = streamId, Sequence = 1, SampleRate = 48_000, Pcm16 = pcm });
        await conn.SendAsync(new Ping { SentAtNanos = 1 });
        while ((await Loopback.Next<Pong>(conn)).EchoNanos != 1) { }
        Assert.Single(liveMic.Written);
        Assert.Equal(streamId, liveMic.Written[0].StreamId);

        // A subsequent socket read must not overwrite a queued packet's retained PCM slice.
        await conn.SendAsync(new Ping { SentAtNanos = 2 });
        await Loopback.Next<Pong>(conn);
        Assert.Equal(pcm, liveMic.Written[0].Pcm16.ToArray());

        // Lock stops active live mic and notifies Unavailable.
        status.SetLocked(true);
        var lockStopped = await Loopback.Next<LiveMicStatus>(conn);
        Assert.Equal(LiveMicState.Unavailable, lockStopped.State);
        Assert.Equal(streamId, lockStopped.StreamId);

        // Starting while locked is refused.
        var blockedId = Guid.NewGuid();
        await conn.SendAsync(new LiveMicControl { Action = LiveMicAction.Start, StreamId = blockedId, SampleRate = 48_000, Channels = 1 });
        var refused = await Loopback.Next<LiveMicStatus>(conn);
        Assert.Equal(LiveMicState.Unavailable, refused.State);
        Assert.Contains("Unlock", refused.Message);

        // Unlock publishes a streamless Ready status so the client re-enables Live Mic, then restart works.
        status.SetLocked(false);
        var unlockedReady = await Loopback.Next<LiveMicStatus>(conn);
        Assert.Equal(LiveMicState.Ready, unlockedReady.State);
        Assert.Null(unlockedReady.StreamId);
        var restartedId = Guid.NewGuid();
        await conn.SendAsync(new LiveMicControl { Action = LiveMicAction.Start, StreamId = restartedId, SampleRate = 48_000, Channels = 1 });
        Assert.Equal(LiveMicState.Active, (await Loopback.Next<LiveMicStatus>(conn)).State);

        conn.Close();
        for (var i = 0; i < 50 && liveMic.ActiveSubscribers > 0; i++) await Task.Delay(20);
        Assert.Equal(0, liveMic.ActiveSubscribers);
        Assert.Single(liveMic.EndedHolders);
        Assert.Equal(LiveMicState.Ready, liveMic.Status(otherHolder).State);
    }

    [Fact]
    public async Task InputOnlyIsAdmittedWithoutCaptureDoesNotDisplaceScreenAndIgnoresStreamMessages()
    {
        var liveMic = new FakeLiveMicOutput();
        await using var hostNoCapture = new TestHost(captureUnsupported: true, liveMic: liveMic);
        var client = new TestClient();

        // Input-only works even when screen capture is unsupported.
        var (inputConn, _, inputResult) = await client.ConnectAsync(hostNoCapture.Port, "246810", inputOnly: true, liveMic: true);
        Assert.Equal(AuthStatus.Ok, inputResult.Status);
        Assert.True(inputResult.Capabilities!.InputOnlySessions);
        Assert.True(inputResult.Capabilities.Clipboard);
        Assert.Empty(inputResult.Capabilities.Codecs);
        Assert.Equal(0, inputResult.Capabilities.MaxFPS);
        Assert.Null(inputResult.Capabilities.LiveMic);
        Assert.Null(inputResult.Displays);
        Assert.True(Assert.Single(hostNoCapture.Listener.Sessions).IsInputOnly);
        Assert.Equal(0, liveMic.ActiveSubscribers);

        // Stream-only messages are ignored; input messages pass through.
        await inputConn.SendAsync(new SelectDisplay { Selection = new DisplaySelection.Display(1), TargetFPS = 30, Quality = QualityPreset.Auto });
        await inputConn.SendAsync(new LiveMicControl { Action = LiveMicAction.Start, StreamId = Guid.NewGuid(), SampleRate = 48_000, Channels = 1 });
        await inputConn.SendAsync(new AudioRequest { Enabled = true });
        await inputConn.SendAsync(new CurtainRequest { Enabled = true });
        await inputConn.SendAsync(new PointerEvent { Action = PointerAction.MoveBy, X = 12, Y = -4 });
        await inputConn.SendAsync(new PointerEvent { Action = PointerAction.Down, Button = PointerButton.Left, X = 0, Y = 0 });
        await inputConn.SendAsync(new PointerEvent { Action = PointerAction.Up, Button = PointerButton.Left, X = 0, Y = 0 });
        await inputConn.SendAsync(new KeyEvent { KeyCode = 0x31, IsDown = true });
        await inputConn.SendAsync(new Ping { SentAtNanos = 99 });
        Assert.Equal(99ul, (await Loopback.Next<Pong>(inputConn)).EchoNanos);
        lock (hostNoCapture.Input.Events)
        {
            Assert.Contains(hostNoCapture.Input.Events, e => e is PointerEvent { Action: PointerAction.MoveBy, X: 12, Y: -4 });
            Assert.Contains(hostNoCapture.Input.Events, e => e is PointerEvent { Action: PointerAction.Down });
            Assert.Contains(hostNoCapture.Input.Events, e => e is KeyEvent { KeyCode: 0x31, IsDown: true });
        }
        inputConn.Close();

        // Coexistence: screen session + input-only session do NOT displace each other.
        await using var host = new TestHost();
        var clientA = new TestClient();
        var clientB = new TestClient();
        var (screenConn, _, screenResult) = await clientA.ConnectAsync(host.Port, "246810");
        Assert.Equal(AuthStatus.Ok, screenResult.Status);
        Assert.True(screenResult.Capabilities!.InputOnlySessions);

        var (companionConn, _, companionResult) = await clientB.ConnectAsync(host.Port, host.Listener.Pairing.NewCode(), inputOnly: true);
        Assert.Equal(AuthStatus.Ok, companionResult.Status);
        Assert.Equal(2, host.Listener.Sessions.Count);
        Assert.Contains(host.Listener.Sessions, s => !s.IsInputOnly && !s.IsFilesOnly);
        Assert.Contains(host.Listener.Sessions, s => s.IsInputOnly);

        // A new screen session displaces the old screen session but leaves input-only alive.
        var clientC = new TestClient();
        var (newScreenConn, _, newScreenResult) = await clientC.ConnectAsync(host.Port, host.Listener.Pairing.NewCode());
        Assert.Equal(AuthStatus.Ok, newScreenResult.Status);
        for (var i = 0; i < 50 && host.Listener.Sessions.Count(s => !s.IsInputOnly && !s.IsFilesOnly) != 1; i++) await Task.Delay(20);
        Assert.Equal(2, host.Listener.Sessions.Count);
        Assert.Contains(host.Listener.Sessions, s => s.IsInputOnly);

        newScreenConn.Close();
        companionConn.Close();
        screenConn.Close();
    }

    [Fact]
    public void CoalescerSumsMoveByAndTranslatorEmitsRelativeMovesAndDisplaylessClicks()
    {
        var coalescer = new PointerMoveCoalescer();
        Assert.False(coalescer.Enqueue(new PointerEvent { Action = PointerAction.MoveBy, X = 1.5f, Y = -2.25f }, out var flushed));
        Assert.Null(flushed);
        Assert.True(coalescer.Enqueue(new PointerEvent { Action = PointerAction.MoveBy, X = 2.5f, Y = 0.75f }, out flushed));
        Assert.Null(flushed);
        // Switching to Move must flush the accumulated MoveBy without merging.
        Assert.False(coalescer.Enqueue(new PointerEvent { Action = PointerAction.Move, X = 10, Y = 20 }, out flushed));
        Assert.Equal((PointerAction.MoveBy, 4.0f, -1.5f), (flushed!.Action, flushed.X, flushed.Y));

        var injector = new RecordingInjector();
        using var translator = new WindowsInputTranslator(injector, NullLogger.Instance);
        // No SetDisplay called: fractional MoveBy accumulates and emits relative actions.
        translator.Pointer(new PointerEvent { Action = PointerAction.MoveBy, X = 0.6f, Y = -0.4f });
        Assert.Empty(injector.Actions);
        translator.Pointer(new PointerEvent { Action = PointerAction.MoveBy, X = 0.7f, Y = -0.8f });
        Assert.Equal([InputAction.MoveBy(1, -1)], injector.Actions);

        // Display-less click presses at current cursor position and releases via ReleaseAll.
        injector.Actions.Clear();
        translator.Pointer(new PointerEvent { Action = PointerAction.Down, Button = PointerButton.Right, X = 0, Y = 0, Modifiers = KeyModifiers.Shift });
        Assert.Equal(InputActionType.Key, injector.Actions[0].Type);
        Assert.Equal(InputAction.MouseButtonHere(MouseButton.Right, true), injector.Actions[1]);
        Assert.False(injector.Actions[1].HasCoordinates);

        injector.Actions.Clear();
        translator.ReleaseAll();
        Assert.Contains(InputAction.MouseButtonHere(MouseButton.Right, false), injector.Actions);
        Assert.Contains(injector.Actions, a => a.Type == InputActionType.Key && !a.IsDown);

        // An input-only translator that never injected touches must not cancel a shared touch injector.
        var sharedTouch = new CountingTouchInjector();
        using (var inputOnlyTranslator = new WindowsInputTranslator(injector, NullLogger.Instance, touchInjector: sharedTouch))
        {
            inputOnlyTranslator.Pointer(new PointerEvent { Action = PointerAction.MoveBy, X = 2, Y = 3 });
        }
        Assert.Equal(0, sharedTouch.CancelCalls);
    }

    [Fact]
    public async Task InputOnlyWakesSleepingDisplayWithoutInjectingIntoUnseenDesktop()
    {
        await using var host = new TestHost(displayAsleep: true);
        var client = new TestClient();

        var (conn, _, result) = await client.ConnectAsync(host.Port, "246810", inputOnly: true);
        Assert.Equal(AuthStatus.Ok, result.Status);
        var initialStatus = await Loopback.Next<HostStatus>(conn);
        Assert.True(initialStatus.IsDisplayAsleep);

        // First companion input wakes the sleeping display without injecting into the unseen desktop.
        await conn.SendAsync(new KeyEvent { KeyCode = 0x31, IsDown = true });
        HostStatus awakeStatus;
        do awakeStatus = await Loopback.Next<HostStatus>(conn); while (awakeStatus.IsDisplayAsleep != false);
        lock (host.Input.Events) Assert.Empty(host.Input.Events);

        // Once awake, companion input goes through.
        await conn.SendAsync(new KeyEvent { KeyCode = 0x31, IsDown = true });
        await conn.SendAsync(new Ping { SentAtNanos = 8 });
        while ((await Loopback.Next<Pong>(conn)).EchoNanos != 8) { }
        lock (host.Input.Events) Assert.Contains(host.Input.Events, e => e is KeyEvent { KeyCode: 0x31, IsDown: true });

        // Display sleeping again mid-session also gates companion input until it wakes.
        host.Display.SleepDisplay();
        HostStatus asleepAgain;
        do asleepAgain = await Loopback.Next<HostStatus>(conn); while (asleepAgain.IsDisplayAsleep != true);
        lock (host.Input.Events) host.Input.Events.Clear();

        await conn.SendAsync(new KeyEvent { KeyCode = 0x31, IsDown = true });
        await conn.SendAsync(new Ping { SentAtNanos = 9 });
        while ((await Loopback.Next<Pong>(conn)).EchoNanos != 9) { }
        lock (host.Input.Events) Assert.Empty(host.Input.Events);

        await conn.SendAsync(new HostCommandMessage { Command = HostCommand.WakeDisplay });
        do awakeStatus = await Loopback.Next<HostStatus>(conn); while (awakeStatus.IsDisplayAsleep != false);

        conn.Close();
    }

    private sealed class CountingTouchInjector : ITouchInjector
    {
        public bool IsAvailable => true;
        public int CancelCalls;
        public bool SendTouch(ReadOnlySpan<TouchPoint> contacts) => false;
        public void CancelAll() => CancelCalls++;
        public void Dispose() { }
    }
}
