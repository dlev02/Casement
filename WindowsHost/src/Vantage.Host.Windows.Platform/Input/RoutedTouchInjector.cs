using Microsoft.Extensions.Logging;
using Vantage.Protocol.Host;
using Vantage.Protocol.Input;
using Vantage.Protocol.Messages;

namespace Vantage.Host.Windows.Input;

/// <summary>
/// Sends fingers where they can land. Windows drops a user process's touches on an administrator
/// app and on the secure desktop without saying so, as it does clicks, so a gesture that starts
/// there goes through Casement Host Service's helper, and every other one through this process.
/// The first finger decides, and the rest of the gesture follows it until every finger is up.
/// </summary>
/// <remarks>
/// A helper installed before it could take fingers gets a tap as a click, and nothing else: turning
/// Control administrator prompts and apps off and on updates it.
/// </remarks>
/// <param name="local">This process's own touch device (owned).</param>
/// <param name="needsHelper">Whether a finger landing at a pixel needs the helper.</param>
/// <param name="helperTakesTouch">Whether the helper can inject fingers.</param>
/// <param name="sendToHelper">Has the helper inject fingers (none: cancel).</param>
/// <param name="clickThroughHelper">Has the helper inject mouse events.</param>
/// <param name="logger">Optional input logger for route and failure diagnostics.</param>
/// <param name="helperConnected">Optional check distinguishing unavailable vs incompatible helper.</param>
internal sealed class RoutedTouchInjector(ITouchInjector local, Func<int, int, bool> needsHelper, Func<bool> helperTakesTouch,
                                          RoutedTouchInjector.SendFingers sendToHelper,
                                          RoutedTouchInjector.SendActions clickThroughHelper,
                                          ILogger? logger = null,
                                          Func<bool>? helperConnected = null) : ITouchInjector
{
    internal delegate bool SendFingers(ReadOnlySpan<TouchPoint> contacts);
    internal delegate void SendActions(ReadOnlySpan<InputAction> actions);

    private enum Route { None, Local, Helper, Tap }

    /// <summary>How far a finger may stray and how long it may stay and still be a tap.</summary>
    private const int TapSlopPixels = 24;
    private const long TapMilliseconds = 500;

    private readonly Lock _lock = new();
    private readonly RepeatSuppressor _helperFailureSuppressor = new();
    private readonly RepeatSuppressor _tapFallbackSuppressor = new();
    private Route _route;
    private Route _lastLoggedRoute;
    private bool _helperHasContacts;
    private TouchPoint _tap;
    private long _tapStarted;
    private bool _isTap;
    private bool _loggedUnsupportedGesture;

    /// <inheritdoc />
    public bool IsAvailable => local.IsAvailable;

    /// <inheritdoc />
    public bool SendTouch(ReadOnlySpan<TouchPoint> contacts)
    {
        lock (_lock)
        {
            if (_route == Route.None)
            {
                TouchPoint? first = null;
                foreach (var contact in contacts)
                {
                    if (contact.Phase != TouchPhase.Down) continue;
                    first = contact;
                    break;
                }
                if (first is not { } landing) return local.SendTouch(contacts);
                var requiresHelper = needsHelper(landing.X, landing.Y);
                var nextRoute = !requiresHelper ? Route.Local : helperTakesTouch() ? Route.Helper : Route.Tap;
                _route = nextRoute;
                _tap = landing;
                _tapStarted = Environment.TickCount64;
                _isTap = true;
                _loggedUnsupportedGesture = false;
                if (nextRoute != _lastLoggedRoute)
                {
                    var isInitial = _lastLoggedRoute == Route.None;
                    _lastLoggedRoute = nextRoute;
                    var reason = !requiresHelper ? "ordinaryWindow"
                        : nextRoute == Route.Helper ? "helperTouch"
                        : helperConnected is null ? "helperUnavailableOrIncompatible"
                        : helperConnected() ? "helperIncompatible"
                        : "helperUnavailable";
                    logger?.LogInformation("touch route ({State}): {Route} ({Reason})",
                                           isInitial ? "initial" : "change", nextRoute, reason);
                }
            }

            bool isDown;
            switch (_route)
            {
                case Route.Helper:
                    var stillDown = AnyDown(contacts);
                    var sentToHelper = sendToHelper(contacts);
                    if (!sentToHelper)
                    {
                        if (_helperFailureSuppressor.ShouldLog("helperSendFailed", Environment.TickCount64, out var suppressed))
                        {
                            if (suppressed > 0)
                                logger?.LogWarning("helper touch send failed (suppressed {Count})", suppressed);
                            else
                                logger?.LogWarning("helper touch send failed");
                        }
                    }
                    else if (_helperFailureSuppressor.TryRecover(out _, out var recovered))
                    {
                        logger?.LogInformation("helper touch send recovered (suppressed {Count})", recovered);
                    }
                    // Retain helper ownership if an earlier Down reached the helper and it is still
                    // connected, so later lifts or CancelAll still route to the helper instead of local.
                    if (sentToHelper) _helperHasContacts = stillDown;
                    else if (!helperTakesTouch()) _helperHasContacts = false;
                    isDown = _helperHasContacts;
                    break;
                case Route.Tap:
                    isDown = AnyDown(contacts);
                    FollowTap(contacts, isDown);
                    break;
                default:
                    isDown = local.SendTouch(contacts);
                    break;
            }
            if (!isDown) _route = Route.None;
            return isDown;
        }
    }

    /// <inheritdoc />
    public void CancelAll()
    {
        lock (_lock)
        {
            if (_route == Route.Helper)
            {
                if (!sendToHelper([]))
                    logger?.LogWarning("helper touch cancel failed");
                _helperHasContacts = false;
            }
            _route = Route.None;
            local.CancelAll();
        }
    }

    /// <inheritdoc />
    public void Dispose()
    {
        CancelAll();
        local.Dispose();
    }

    /// <summary>Whether a finger stays down after this snapshot, which lists every one.</summary>
    private static bool AnyDown(ReadOnlySpan<TouchPoint> contacts)
    {
        foreach (var contact in contacts)
            if (contact.Phase is TouchPhase.Down or TouchPhase.Move) return true;
        return false;
    }

    private void FollowTap(ReadOnlySpan<TouchPoint> contacts, bool isDown)
    {
        foreach (var contact in contacts)
        {
            if (contact.Id != _tap.Id || contact.Phase == TouchPhase.Cancel
                || Math.Abs(contact.X - _tap.X) > TapSlopPixels || Math.Abs(contact.Y - _tap.Y) > TapSlopPixels)
            {
                _isTap = false;
                if (!_loggedUnsupportedGesture)
                {
                    _loggedUnsupportedGesture = true;
                    var reason = contact.Id != _tap.Id ? "multiTouch" : contact.Phase == TouchPhase.Cancel ? "cancelled" : "drag";
                    if (_tapFallbackSuppressor.ShouldLog(reason, Environment.TickCount64, out var suppressed))
                    {
                        if (suppressed > 0)
                            logger?.LogInformation("old-helper tap fallback ignored {Reason} (suppressed {Count})", reason, suppressed);
                        else
                            logger?.LogInformation("old-helper tap fallback ignored {Reason}", reason);
                    }
                }
            }
        }
        if (isDown || !_isTap || contacts.IsEmpty || Environment.TickCount64 - _tapStarted > TapMilliseconds) return;
        clickThroughHelper([
            InputAction.MoveTo(_tap.X, _tap.Y),
            InputAction.MouseButtonAt(MouseButton.Left, true, _tap.X, _tap.Y),
            InputAction.MouseButtonAt(MouseButton.Left, false, _tap.X, _tap.Y),
        ]);
    }
}
