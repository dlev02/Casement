using Microsoft.Extensions.Logging;
using Vantage.Protocol.Input;
using Vantage.Protocol.Messages;

namespace Vantage.Protocol.Host;

/// <summary>
/// One session's input, on a queue of its own: pointer, touch, scroll, keys, typed text and the
/// device's clipboard reach the PC in the order they were sent, without waiting behind the session's
/// queue (an encoder taking its time, a capture being replaced). It owns the <see cref="IInputSink"/>
/// and everything that decides when an event reaches it: merging queued pointer moves, the settle
/// after typed or pasted text before a trailing Return, the display-sleep rule, and a secure desktop.
/// </summary>
/// <remarks>
/// <para>
/// Two things make input wait, in order: a message that changes what input lands on (a
/// <c>selectDisplay</c>, Lock, Sleep) through <see cref="Hold"/>, and a clipboard from the device
/// still being written, since the paste after it needs it. Pointer moves alone go on past the
/// clipboard and the settle, so the pointer never freezes. <c>releaseAllInput</c> waits for nothing: it
/// lets go of everything at once and cancels the input still waiting.
/// </para>
/// <para>
/// The session's queue may wait for this one; this one never waits for the session's.
/// <see cref="Move"/>, <see cref="Take"/> and <see cref="Hold"/> are the receive loop's, one at a time.
/// </para>
/// </remarks>
internal sealed class InputLane
{
    /// <summary>Input waiting its turn; a null message is where a <see cref="Hold"/> begins.</summary>
    private readonly record struct Waiting(IMessage? Message, Action? Done);

    private readonly HostEnvironment _env;
    private readonly ClipboardPaster _paster;
    private readonly CaptureSupervisor _supervisor;
    private readonly Func<HostStatus?> _toldStatus;
    private readonly Action _noteInput;
    private readonly ILogger _log;
    private readonly SerialQueue _queue;
    private readonly Lock _moveLock = new();
    private readonly PointerMoveCoalescer _moves = new();
    private int _holdsAsked; // holds not yet released, from any thread
    private int _secureDesktop; // 1 while Windows shows a desktop input can't reach, from any thread
    private volatile bool _abandoned;

    // The lane's queue only.
    private IInputSink? _sink;
    private bool _ended;
    private bool _held;
    private bool _clipboardBusy;
    private Task _clipboardWrite = Task.CompletedTask;
    private DateTimeOffset? _textSettleUntil;
    private readonly LinkedList<Waiting> _deferred = new();
    private bool _movesWait; // a pointer button or a hold is deferred: later moves mustn't pass it
    private readonly ITimer _settleTimer;

    /// <param name="env">The host: sink, clipboard, power, status, clock.</param>
    /// <param name="paster">Pastes long text through the clipboard.</param>
    /// <param name="supervisor">Knows whether the display is asleep (<see cref="CaptureSupervisor.AdmitsInput"/>).</param>
    /// <param name="toldStatus">The last <c>hostStatus</c> the device was sent.</param>
    /// <param name="noteInput">Called on the lane for every pointer, touch, scroll and key.</param>
    /// <param name="log">The session's log.</param>
    public InputLane(HostEnvironment env, ClipboardPaster paster, CaptureSupervisor supervisor, Func<HostStatus?> toldStatus, Action noteInput, ILogger log)
    {
        _env = env;
        _paster = paster;
        _supervisor = supervisor;
        _toldStatus = toldStatus;
        _noteInput = noteInput;
        _log = log;
        _secureDesktop = env.Status.Current.IsSecureDesktop ? 1 : 0;
        _queue = new SerialQueue(log);
        _settleTimer = env.Time.CreateTimer(_ => _queue.Post(FlushDeferred), null, Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan);
    }

    /// <summary>Whether a message belongs on this lane rather than the session's queue.</summary>
    public static bool Takes(IMessage message) =>
        message is PointerEvent or ScrollEvent or TouchEvent or KeyEvent or TextInput or ClipboardPayload
            or HostCommandMessage { Command: HostCommand.ReleaseAllInput };

    /// <summary>Something is still holding input back (<see cref="Hold"/>).</summary>
    public bool IsHeld => Volatile.Read(ref _holdsAsked) > 0;

    // MARK: From the receive loop

    /// <summary>A pointer move that may merge with ones still waiting (<see cref="PointerMoveCoalescer.IsCoalescable"/>).</summary>
    public void Move(PointerEvent move)
    {
        PointerEvent? earlier;
        bool merged;
        long generation;
        lock (_moveLock) merged = _moves.Enqueue(move, out earlier, out generation);
        if (merged) return;
        _queue.Post(() =>
        {
            if (earlier is not null) MoveNow(earlier);
            PointerEvent? pending;
            lock (_moveLock) pending = _moves.TakeIfGeneration(generation);
            if (pending is not null) MoveNow(pending);
        });
    }

    /// <summary>The next message for the lane. <paramref name="done"/> runs once it has been injected or dropped.</summary>
    public void Take(IMessage message, Action? done = null)
    {
        var before = TakePendingMove();
        if (!_queue.Post(() =>
            {
                if (before is not null) MoveNow(before);
                Handle(new Waiting(message, done));
            }))
        {
            done?.Invoke();
        }
    }

    /// <summary>
    /// Keeps everything that arrives after this call waiting until <c>Release</c> is called.
    /// <c>Reached</c> completes when all input that arrived before it has been dealt with, so
    /// the work in between sees the same order the device sent.
    /// </summary>
    public (Task Reached, Action Release) Hold()
    {
        var before = TakePendingMove();
        var reached = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        Interlocked.Increment(ref _holdsAsked);
        if (!_queue.Post(() =>
            {
                if (before is not null) MoveNow(before);
                Handle(new Waiting(null, () => reached.TrySetResult()));
            }))
        {
            reached.TrySetResult();
        }
        return (reached.Task, () =>
        {
            Interlocked.Decrement(ref _holdsAsked);
            _queue.Post(() =>
            {
                _held = false;
                FlushDeferred();
            });
        });
    }

    // MARK: From the session

    /// <summary>Makes the sink, for a session without a display of its own (input-only).</summary>
    public void Open() => _queue.Post(() => { _ = Sink(); });

    /// <summary>The display input lands on from here on. The sink, and whatever it holds down, survives capture restarts.</summary>
    public void SetDisplay(DisplayInfo display) => _queue.Post(() => Sink()?.SetDisplay(display));

    /// <summary>
    /// Whether Windows is showing a desktop or window input can't reach. Any thread, as soon as it is
    /// known: nothing new goes in from here on, and what was held (a glide too) is released when it begins.
    /// </summary>
    public void NoteSecureDesktop(bool isSecure)
    {
        if (Interlocked.Exchange(ref _secureDesktop, isSecure ? 1 : 0) == 0 && isSecure) _queue.Post(() => _sink?.ReleaseAll());
    }

    /// <summary>The connection is gone under a message being handled: nothing still queued is injected.</summary>
    public void Abandon() => _abandoned = true;

    /// <summary>
    /// The session is over: what already arrived is dealt with, anything still waiting is dropped, everything
    /// held is released, and a clipboard being written is finished, so it can't replace the next session's.
    /// </summary>
    public async Task EndAsync()
    {
        await _queue.RunAsync(() =>
        {
            End();
            return Task.CompletedTask;
        }).ConfigureAwait(false);
        _queue.Complete();
        await _clipboardWrite.ConfigureAwait(false); // none starts once ended
    }

    // MARK: On the lane

    private IInputSink? Sink()
    {
        if (_ended) return null;
        // It glides after an iPad flick as the Mac host does, ticking on this queue; End's
        // ReleaseAll and Dispose end the glide and its timer.
        return _sink ??= new MomentumInputSink(_env.CreateInputSink(), _env.Time, work => _queue.Post(work));
    }

    private void End()
    {
        if (_ended) return;
        _ended = true;
        DropDeferred();
        _settleTimer.Dispose();
        if (_sink is not { } sink) return;
        _sink = null;
        try
        {
            // Dispose even if releasing failed: it stops a glide's timer for good.
            try
            {
                sink.ReleaseAll();
            }
            finally
            {
                sink.Dispose();
            }
        }
        catch (Exception error)
        {
            _log.LogError("releasing input failed: {Error}", error.Message);
        }
    }

    private PointerEvent? TakePendingMove()
    {
        lock (_moveLock) return _moves.Take();
    }

    private void MoveNow(PointerEvent move)
    {
        if (_ended || _abandoned) return;
        _noteInput();
        if (_held || _movesWait) Defer(new Waiting(move, null));
        else Inject(new Waiting(move, null));
    }

    private void Handle(Waiting next)
    {
        if (_ended || _abandoned)
        {
            next.Done?.Invoke();
            return;
        }
        if (next.Message is PointerEvent or ScrollEvent or TouchEvent or KeyEvent) _noteInput();
        if (next.Message is HostCommandMessage)
        {
            // The device let go (it went to the background, say): nothing it sent before may land any more.
            CancelDeferredInput();
            Inject(next);
            FlushDeferred();
            return;
        }
        if (_held || _clipboardBusy || _deferred.Count > 0)
        {
            Defer(next);
            return;
        }
        if (next.Message is KeyEvent { IsDown: true } && _textSettleUntil is { } settleUntil)
        {
            var remaining = settleUntil - _env.Time.GetUtcNow();
            if (remaining > TimeSpan.Zero)
            {
                // Waits on the timer, so pointer moves go on meanwhile.
                Defer(next);
                _settleTimer.Change(remaining, Timeout.InfiniteTimeSpan);
                return;
            }
            _textSettleUntil = null;
        }
        Inject(next);
    }

    private void Defer(Waiting next)
    {
        if (next.Message is PointerEvent pointer)
        {
            if (!PointerMoveCoalescer.IsCoalescable(pointer.Action)) _movesWait = true;
            else if (_deferred.Last is { Value.Message: PointerEvent last } tail && last.Action == pointer.Action)
            {
                tail.Value = new Waiting(PointerMoveCoalescer.Merge(last, pointer), null);
                return;
            }
        }
        else if (next.Message is null) _movesWait = true;
        _deferred.AddLast(next);
    }

    private void DropDeferred()
    {
        foreach (var waiting in _deferred) waiting.Done?.Invoke();
        _deferred.Clear();
        _movesWait = false;
        _textSettleUntil = null;
    }

    /// <summary>Drops the input that waits, as dealt with. Holds and the device's clipboard keep their place: they aren't input.</summary>
    private void CancelDeferredInput()
    {
        _movesWait = false;
        _textSettleUntil = null;
        for (var node = _deferred.First; node is not null;)
        {
            var next = node.Next;
            if (node.Value.Message is null) _movesWait = true;
            else if (node.Value.Message is not ClipboardPayload)
            {
                _deferred.Remove(node);
                node.Value.Done?.Invoke();
            }
            node = next;
        }
    }

    /// <summary>Whatever input waited for may be over: injects what can go, in order.</summary>
    private void FlushDeferred()
    {
        if (_ended) return;
        if (_abandoned)
        {
            DropDeferred();
            return;
        }
        while (_deferred.First is { } first)
        {
            if (_held || _clipboardBusy) return; // their end flushes
            if (_textSettleUntil is { } settleUntil)
            {
                var remaining = settleUntil - _env.Time.GetUtcNow();
                if (remaining > TimeSpan.Zero)
                {
                    _settleTimer.Change(remaining, Timeout.InfiniteTimeSpan);
                    return;
                }
                _textSettleUntil = null;
            }
            _deferred.RemoveFirst();
            Inject(first.Value);
        }
        _movesWait = false;
    }

    private void Inject(Waiting next)
    {
        var done = next.Done;
        try
        {
            switch (next.Message)
            {
                case null:
                    _held = true;
                    break;
                case PointerEvent pointer:
                    if (Admits(pointer.Action == PointerAction.Up)) _sink?.Pointer(pointer);
                    break;
                case ScrollEvent scroll:
                    if (Admits(false)) _sink?.Scroll(scroll);
                    break;
                case TouchEvent touch:
                    var lifting = touch.Contacts.All(c => c.Phase is TouchPhase.Up or TouchPhase.Cancel);
                    // A blocked mixed frame may contain lifts.
                    _sink?.Touch(Admits(lifting) ? touch : new TouchEvent { Contacts = [] });
                    break;
                case KeyEvent key:
                    if (Admits(!key.IsDown, isEscape: key.KeyCode == ScanCodes.Escape && key.Modifiers == 0)) _sink?.Key(key);
                    break;
                case TextInput text:
                    Type(text);
                    break;
                case ClipboardPayload { IsEmpty: false } clipboard:
                    done = null; // once it has been written
                    WriteClipboard(clipboard, next.Done);
                    break;
                case HostCommandMessage:
                    _sink?.ReleaseAll();
                    break;
            }
        }
        catch (Exception error)
        {
            _log.LogError("handling {Kind} failed: {Error}", next.Message!.Kind, error.Message);
        }
        done?.Invoke();
    }

    private void Type(TextInput text)
    {
        if (!Admits(false) || _sink is not { } sink) return;
        // More than one key event's worth (a dictation, a paste from the iPad) is pasted:
        // Chromium and Electron apps drop keys from a fast burst of typed text. A
        // clipboard another app is holding falls back to typing, so nothing is lost.
        var pasted = ClipboardPaster.ShouldPaste(text.Text) && _paster.Paste(text.Text, sink);
        if (!pasted) sink.Text(text.Text);
        _textSettleUntil = _env.Time.GetUtcNow() + (pasted ? HostSessionCore.PasteSettleDelay : HostSessionCore.TypeTextSettleDelay);
    }

    /// <summary>A large picture takes a while to decode, and another app can be holding the clipboard: moves go on meanwhile, the rest waits.</summary>
    private void WriteClipboard(ClipboardPayload clipboard, Action? done)
    {
        _clipboardBusy = true;
        _clipboardWrite = Task.Run(() =>
        {
            try
            {
                _env.Clipboard.Apply(clipboard);
            }
            catch (Exception error)
            {
                _log.LogError("handling {Kind} failed: {Error}", MessageKind.Clipboard, error.Message);
            }
            done?.Invoke();
            _queue.Post(() =>
            {
                _clipboardBusy = false;
                FlushDeferred();
            });
        });
    }

    /// <summary>The supervisor's input-while-asleep rule (a wake it asks for happens here), then the secure desktop's.</summary>
    private bool Admits(bool isRelease, bool isEscape = false)
    {
        var admits = _supervisor.AdmitsInput(isRelease, out var wakeDisplay);
        if (wakeDisplay) _env.Power.WakeDisplay();
        if (!admits || isRelease) return admits;
        // Never send a blind click, text or password into a window the PC explicitly says is
        // unavailable, whether the device has been told yet or not. Always let releases through.
        // Escape can cancel a hidden window, but cannot reach an inaccessible desktop.
        var told = _toldStatus();
        if (Volatile.Read(ref _secureDesktop) == 0 && told?.IsSecureInputActive != true) return true;
        return isEscape && told?.CanSendEscape == true && _env.Status.Current.CanSendEscape;
    }
}
