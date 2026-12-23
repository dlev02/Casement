using Vantage.Protocol.Messages;
using Vantage.Protocol.Wire;

namespace Vantage.Protocol.Transport;

/// <summary>
/// The video lane of a connection, as the session's video pipeline sees it: <c>videoConfig</c> and
/// <c>videoFrame</c> go here, and a droppable P-frame is refused while the lane is backed up.
/// <see cref="FramedConnection"/> is the real one; tests substitute a recorder.
/// </summary>
public interface IVideoLane
{
    /// <summary>
    /// Enough is queued that starting another encode would only add delay. Frames already being
    /// encoded still fit: a P-frame is refused only past a higher limit.
    /// </summary>
    bool IsVideoBacklogged { get; }

    /// <summary>
    /// Checks whether the lane is backed up and, if so, arms drain notification so the pipeline
    /// wakes once space returns. Returns true when backed up.
    /// </summary>
    bool TryMarkBacklogged() => IsVideoBacklogged;

    /// <summary>Queues a video-lane message; false when a <paramref name="droppable"/> one was refused (force an IDR once the lane drains).</summary>
    bool PostVideo(IMessage message, bool droppable);

    /// <summary>
    /// Queues a <see cref="VideoFrame"/> whose bytes are already laid out in <paramref name="preFramed"/>
    /// (with 33-byte header headroom filled in). Ownership of <paramref name="preFramed"/> transfers
    /// here (returned to the pool whether accepted or refused).
    /// </summary>
    bool PostVideoFrame(VideoFrame frame, PooledBuffer? preFramed, bool droppable)
    {
        if (preFramed is not null)
        {
            frame = frame with { Data = frame.Data.ToArray() };
            preFramed.Dispose();
        }
        return PostVideo(frame, droppable);
    }
}
