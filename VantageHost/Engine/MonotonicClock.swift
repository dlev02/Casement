import Darwin
import Foundation

/// Host monotonic clock in nanoseconds, shared by capture timestamps and stats.
nonisolated enum MonotonicClock {
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    static func nanos() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    /// Converts raw `mach_absolute_time()` ticks (such as ScreenCaptureKit's
    /// `SCStreamFrameInfo.displayTime`) into nanoseconds on the same clock basis as `nanos()`.
    static func nanos(fromMachTicks ticks: UInt64) -> UInt64 {
        nanos(fromMachTicks: ticks, numer: timebase.numer, denom: timebase.denom)
    }

    /// Overflow-safe conversion of raw Mach ticks to nanoseconds for an explicit `numer / denom`
    /// timebase ratio (e.g. `125 / 3` on Apple Silicon, `1 / 1` on Intel).
    static func nanos(fromMachTicks ticks: UInt64, numer: UInt32, denom: UInt32) -> UInt64 {
        guard denom != 0 else { return ticks }
        if numer == denom { return ticks }
        let product = ticks.multipliedFullWidth(by: UInt64(numer))
        let divisor = UInt64(denom)
        guard product.high < divisor else { return .max }
        return divisor.dividingFullWidth(product).quotient
    }
}
