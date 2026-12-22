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
internal sealed class RoutedTouchInjector(ITouchInjector local, Func<int, int, bool> needsHelper, Func<bool> helperTakesTouch,
                                          RoutedTouchInjector.SendFingers sendToHelper,
                                          RoutedTouchInjector.SendActions clickThroughHelper) : ITouchInjector
{
    internal delegate bool SendFingers(ReadOnlySpan<TouchPoint> contacts);
    internal delegate void SendActions(ReadOnlySpan<InputAction> actions);

    private enum Route { None, Local, Helper, Tap }

    /// <summary>How far a finger may stray and how long it may stay and still be a tap.</summary>
    private const int TapSlopPixels = 24;
    private const long TapMilliseconds = 500;

    private readonly Lock _lock = new();
    private Route _route;
    private TouchPoint _tap;
    private long _tapStarted;
    private bool _isTap;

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
                _route = !needsHelper(landing.X, landing.Y) ? Route.Local : helperTakesTouch() ? Route.Helper : Route.Tap;
                _tap = landing;
                _tapStarted = Environment.TickCount64;
                _isTap = true;
            }

            bool isDown;
            switch (_route)
            {
                case Route.Helper:
                    var stillDown = AnyDown(contacts);
                    isDown = sendToHelper(contacts) && stillDown;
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
            if (_route == Route.Helper) sendToHelper([]);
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
                _isTap = false;
        }
        if (isDown || !_isTap || contacts.IsEmpty || Environment.TickCount64 - _tapStarted > TapMilliseconds) return;
        clickThroughHelper([
            InputAction.MoveTo(_tap.X, _tap.Y),
            InputAction.MouseButtonAt(MouseButton.Left, true, _tap.X, _tap.Y),
            InputAction.MouseButtonAt(MouseButton.Left, false, _tap.X, _tap.Y),
        ]);
    }
}
