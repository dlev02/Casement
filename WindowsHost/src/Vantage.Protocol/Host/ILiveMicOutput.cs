using Vantage.Protocol.Messages;

namespace Vantage.Protocol.Host;

/// <summary>
/// Single-writer virtual microphone output (Mac <c>HostLiveMic</c> / <c>VirtualMicOutput</c>).
/// One screen session holds the writer lease at a time; other sessions see <see cref="LiveMicState.Busy"/>
/// while it runs. Calls may arrive from any session's queue; implementations lock.
/// </summary>
public interface ILiveMicOutput
{
    /// <summary>
    /// Current status as seen by <paramref name="holder"/> (<see cref="LiveMicState.Active"/> for
    /// the lease holder, <see cref="LiveMicState.Busy"/> for others).
    /// </summary>
    LiveMicStatus Status(Guid holder);

    /// <summary>
    /// Acquires the writer lease for <paramref name="streamId"/> and starts audio output, or
    /// returns the reason it couldn't start.
    /// </summary>
    LiveMicStatus Start(Guid streamId, Guid holder);

    /// <summary>
    /// Writes a PCM16LE mono packet (16 kHz or 48 kHz) if <paramref name="holder"/> owns the
    /// active stream.
    /// </summary>
    void Write(LiveMicAudio audio, Guid holder);

    /// <summary>
    /// Stops the active stream held by <paramref name="holder"/> (matching <paramref name="streamId"/>
    /// when non-null) and notifies other subscribers of the refreshed status.
    /// </summary>
    void Stop(Guid? streamId, Guid holder);

    /// <summary>Unsubscribes <paramref name="holder"/> and releases its lease if it held one.</summary>
    void SessionEnded(Guid holder);

    /// <summary>Subscribes <paramref name="holder"/> to status updates.</summary>
    void Subscribe(Guid holder, Action<LiveMicStatus> onChange);

    /// <summary>Removes <paramref name="holder"/>'s status subscription.</summary>
    void Unsubscribe(Guid holder);
}
