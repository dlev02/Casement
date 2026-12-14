using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace Vantage.Host.Windows.Interop;

/// <summary>
/// High-resolution waitable timer (<c>CREATE_WAITABLE_TIMER_HIGH_RESOLUTION</c>, Windows 10 1803+)
/// so polling and capture pacing loops achieve sub-millisecond wakeups without Windows' coarse
/// 15.6 ms <c>Thread.Sleep</c> stalls and without raising global <c>timeBeginPeriod</c> power draw.
/// Falls back cleanly to a standard waitable timer or <see cref="WaitHandle.WaitOne(TimeSpan)"/>
/// if unavailable. Not thread-safe: owned by one pacing thread.
/// </summary>
internal sealed class HighResTimer : IDisposable
{
    private const uint CreateWaitableTimerHighResolution = 0x00000002;
    private const uint TimerAllAccess = 0x001F0003;
    private const uint WaitObject0 = 0x00000000;
    private const uint Infinite = 0xFFFFFFFF;

    private readonly SafeWaitHandle? _handle;

    public HighResTimer()
    {
        var handle = CreateWaitableTimerExW(0, null, CreateWaitableTimerHighResolution, TimerAllAccess);
        if (handle.IsInvalid)
        {
            handle.Dispose();
            handle = CreateWaitableTimerExW(0, null, 0, TimerAllAccess);
        }
        if (handle.IsInvalid)
        {
            handle.Dispose();
            _handle = null;
        }
        else
        {
            _handle = handle;
        }
    }

    /// <summary>
    /// Waits for <paramref name="duration"/> or until <paramref name="cancelHandle"/> is signaled.
    /// Returns <c>true</c> if the wait completed normally, or <c>false</c> if cancelled.
    /// </summary>
    public bool Wait(TimeSpan duration, WaitHandle? cancelHandle = null)
    {
        if (duration <= TimeSpan.Zero)
            return cancelHandle is null || !cancelHandle.WaitOne(0);

        if (_handle is null || _handle.IsInvalid || _handle.IsClosed)
        {
            if (cancelHandle is not null) return !cancelHandle.WaitOne(duration);
            Thread.Sleep(duration);
            return true;
        }

        // Negative dueTime is relative, in 100-nanosecond intervals (identical to TimeSpan.Ticks).
        var dueTime = -Math.Max(1L, duration.Ticks);
        if (!SetWaitableTimer(_handle, ref dueTime, 0, 0, 0, false))
        {
            if (cancelHandle is not null) return !cancelHandle.WaitOne(duration);
            Thread.Sleep(duration);
            return true;
        }

        if (cancelHandle is null)
        {
            var timerRef = false;
            try
            {
                _handle.DangerousAddRef(ref timerRef);
                WaitForSingleObject(_handle.DangerousGetHandle(), Infinite);
                return true;
            }
            finally
            {
                if (timerRef) _handle.DangerousRelease();
            }
        }

        var cancelSafe = cancelHandle.SafeWaitHandle;
        var h1Ref = false;
        var h2Ref = false;
        try
        {
            _handle.DangerousAddRef(ref h1Ref);
            cancelSafe.DangerousAddRef(ref h2Ref);
            unsafe
            {
                var handles = stackalloc nint[2];
                handles[0] = _handle.DangerousGetHandle();
                handles[1] = cancelSafe.DangerousGetHandle();
                var result = WaitForMultipleObjects(2, handles, false, Infinite);
                return result == WaitObject0;
            }
        }
        finally
        {
            if (h2Ref) cancelSafe.DangerousRelease();
            if (h1Ref) _handle.DangerousRelease();
        }
    }

    public void Dispose() => _handle?.Dispose();

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SafeWaitHandle CreateWaitableTimerExW(nint securityAttributes, string? timerName, uint flags, uint desiredAccess);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetWaitableTimer(SafeWaitHandle timer, ref long dueTime, int period, nint completionRoutine, nint arg,
                                                [MarshalAs(UnmanagedType.Bool)] bool resume);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint WaitForSingleObject(nint handle, uint milliseconds);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern unsafe uint WaitForMultipleObjects(uint count, nint* handles, [MarshalAs(UnmanagedType.Bool)] bool waitAll, uint milliseconds);
}
