using Vantage.Protocol.Messages;

namespace Vantage.Protocol.Input;

/// <summary>
/// Coalesces consecutive queued pointer move events (<see cref="PointerAction.Move"/> and
/// <see cref="PointerAction.MoveBy"/>) before injection: absolute moves keep the latest position
/// and relative moves sum their deltas. Never merges across clicks or different actions.
/// </summary>
public sealed class PointerMoveCoalescer
{
    private PointerEvent? _pending;

    /// <summary>Whether a coalesced move is currently waiting to be flushed.</summary>
    public bool HasPending => _pending is not null;

    /// <summary>True for pointer actions that can be coalesced (<c>Move</c> and <c>MoveBy</c>).</summary>
    public static bool IsCoalescable(PointerAction action) => action is PointerAction.Move or PointerAction.MoveBy;

    /// <summary>
    /// Adds a coalescable move event. Returns <c>true</c> if merged into an existing pending move
    /// (no new flush needs to be scheduled), or <c>false</c> if this started a new pending move
    /// (caller should schedule a flush; if <paramref name="flushed"/> is non-null, a previous
    /// incompatible move must be injected before the new one).
    /// </summary>
    public bool Enqueue(PointerEvent incoming, out PointerEvent? flushed)
    {
        flushed = null;
        if (_pending is null)
        {
            _pending = incoming;
            return false;
        }
        if (_pending.Action == incoming.Action)
        {
            _pending = incoming.Action == PointerAction.MoveBy
                ? incoming with { X = _pending.X + incoming.X, Y = _pending.Y + incoming.Y }
                : incoming;
            return true;
        }
        // Different coalescable action (e.g. Move followed by MoveBy): flush the earlier one first.
        flushed = _pending;
        _pending = incoming;
        return false;
    }

    /// <summary>Takes and clears the pending move, if any.</summary>
    public PointerEvent? Take()
    {
        var pending = _pending;
        _pending = null;
        return pending;
    }
}
