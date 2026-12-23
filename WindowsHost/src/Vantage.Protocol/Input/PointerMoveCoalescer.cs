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
    private long _generation;

    /// <summary>Whether a coalesced move is currently waiting to be flushed.</summary>
    public bool HasPending => _pending is not null;

    /// <summary>Current flush generation (incremented whenever a new pending batch starts).</summary>
    public long Generation => _generation;

    /// <summary>True for pointer actions that can be coalesced (<c>Move</c> and <c>MoveBy</c>).</summary>
    public static bool IsCoalescable(PointerAction action) => action is PointerAction.Move or PointerAction.MoveBy;

    /// <summary>
    /// Adds a coalescable move event. Returns <c>true</c> if merged into an existing pending move
    /// (no new flush needs to be scheduled), or <c>false</c> if this started a new pending move
    /// (caller should schedule a flush; if <paramref name="flushed"/> is non-null, a previous
    /// incompatible move must be injected before the new one).
    /// </summary>
    public bool Enqueue(PointerEvent incoming, out PointerEvent? flushed) =>
        Enqueue(incoming, out flushed, out _);

    /// <summary>
    /// Adds a coalescable move event and returns its batch <paramref name="generation"/> so a
    /// queued flush only consumes the batch it was scheduled for.
    /// </summary>
    public bool Enqueue(PointerEvent incoming, out PointerEvent? flushed, out long generation)
    {
        flushed = null;
        if (_pending is null)
        {
            _pending = incoming;
            generation = ++_generation;
            return false;
        }
        if (_pending.Action == incoming.Action)
        {
            _pending = Merge(_pending, incoming);
            generation = _generation;
            return true;
        }
        // Different coalescable action (e.g. Move followed by MoveBy): flush the earlier one first.
        flushed = _pending;
        _pending = incoming;
        generation = ++_generation;
        return false;
    }

    /// <summary>Two moves of one kind as one: absolute moves keep the later position, relative ones add up.</summary>
    public static PointerEvent Merge(PointerEvent earlier, PointerEvent later) =>
        later.Action == PointerAction.MoveBy ? later with { X = earlier.X + later.X, Y = earlier.Y + later.Y } : later;

    /// <summary>Takes and clears the pending move, if any.</summary>
    public PointerEvent? Take()
    {
        var pending = _pending;
        _pending = null;
        return pending;
    }

    /// <summary>
    /// Takes and clears the pending move only when its batch generation matches
    /// <paramref name="generation"/>, so an earlier queued flush never overtakes a flushed move.
    /// </summary>
    public PointerEvent? TakeIfGeneration(long generation)
    {
        if (_pending is null || _generation != generation) return null;
        var pending = _pending;
        _pending = null;
        return pending;
    }
}
