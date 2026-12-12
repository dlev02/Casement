namespace Vantage.Protocol.Host;

/// <summary>
/// Lock, secure-desktop and display-power state (spec §8). The core turns it into
/// <c>HostStatus</c> messages and adds <c>isScreenUnavailable</c> itself from the capture watchdog.
/// </summary>
/// <remarks>
/// Windows: <c>WTSRegisterSessionNotification</c> (lock, unlock and session switches; initial state
/// from <c>WTSQuerySessionInformation(WTSSessionInfoEx)</c>), a poll for desktop and window
/// restrictions, and
/// <c>RegisterPowerSettingNotification(GUID_CONSOLE_DISPLAY_STATE)</c> (0 = off).
/// </remarks>
public interface IHostStatusSource
{
    /// <summary>The state right now. Cheap; called on every status change and at stream start.</summary>
    HostConditions Current { get; }

    /// <summary>
    /// Calls <paramref name="onChanged"/> (any thread) after any field of <see cref="Current"/>
    /// changes. Started with a session's first stream, disposed when the session ends.
    /// </summary>
    IDisposable Watch(Action onChanged);
}

/// <summary>Host conditions the client should hear about.</summary>
/// <param name="IsScreenLocked">The session is locked (Windows lock screen).</param>
/// <param name="IsSecureDesktop">
/// The session is unlocked but the desktop is inaccessible or its foreground window
/// explicitly excludes capture. Sent as <c>HostStatus.isSecureInputActive</c>.
/// </param>
/// <param name="IsDisplayAsleep">The console display is off. Sent as <c>HostStatus.isDisplayAsleep</c>.</param>
/// <param name="Message">
/// User-facing text for the banner, or null: e.g. "The PC is locked", "A Windows security prompt
/// is open on the PC".
/// </param>
/// <param name="BlockedAdminApp">
/// The administrator app the last click or key press was dropped by (its title), until a press
/// reaches an ordinary window. Sent as <c>HostStatus.blockedAdminApp</c>.
/// </param>
/// <param name="ControlsSecureDesktop">
/// The secure desktop (lock screen, administrator prompts) is shown and controlled through the
/// SYSTEM helper, so neither it nor the lock screen blocks input. Sent as
/// <c>HostStatus.controlsSecureDesktop</c> (true only; false is left out).
/// </param>
/// <param name="DesktopRevision">Local only. A session reattach can invalidate capture without a visible status change.</param>
/// <param name="CanSendEscape">The foreground window excludes capture but accepts an ordinary Escape on this desktop.</param>
public sealed record HostConditions(bool IsScreenLocked, bool IsSecureDesktop, bool IsDisplayAsleep, string? Message,
                                    string? BlockedAdminApp = null, bool ControlsSecureDesktop = false, int DesktopRevision = 0,
                                    bool CanSendEscape = false);
