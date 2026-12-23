using Microsoft.Extensions.Logging;
using Vantage.Protocol.Host;
using Vantage.Protocol.Messages;

namespace Vantage.Protocol.Input;

/// <summary>
/// The pure half of Windows input: turns wire input (<see cref="IInputSink"/>) into
/// <see cref="InputAction"/> batches for an <see cref="IInputInjector"/>. Holds the button,
/// key and modifier state (a port of the Mac's <c>KeyboardSequencer</c>), the kVK → scan code
/// table (spec §7.5), the continuous-scroll remainder, and the point → virtual-desktop pixel map
/// (spec §7.4). Testable on any OS.
/// </summary>
/// <remarks>Not thread-safe: the session calls it from its receive loop only.</remarks>
public sealed class WindowsInputTranslator : IInputSink
{
    /// <summary>Wheel units per discrete line (<c>WHEEL_DELTA</c>).</summary>
    public const int WheelDelta = 120;

    /// <summary>
    /// Trackpad points per wheel notch: <c>deltaY × 120 / 96</c> wheel units per point.
    /// Windows turns one wheel notch into ~96–100 CSS px (3 lines), so 96 points per notch matches
    /// macOS's 1:1 point-to-pixel continuous scroll rather than scrolling twice as fast.
    /// </summary>
    public const double PointsPerNotch = 96;


    private readonly IInputInjector _injector;
    private readonly ITouchInjector? _touchInjector;
    private readonly ILogger _log;
    private readonly Func<bool>? _isSearchOpen;
    /// <summary>Keys whose press was sent as something else (Win S closing Search); their repeats and release are dropped.</summary>
    private readonly HashSet<ushort> _swallowedKeys = [];
    private readonly HashSet<ushort> _heldModifiers = [];
    private readonly HashSet<ushort> _heldKeys = [];
    private readonly Dictionary<ushort, List<ushort>> _impliedForKey = [];
    private readonly HashSet<PointerButton> _heldButtons = [];
    private readonly Dictionary<PointerButton, List<ushort>> _impliedForButton = [];
    private readonly List<ushort> _impliedForTouch = [];
    private readonly RepeatSuppressor _touchDropSuppressor = new();
    private bool _hasActiveTouches;
    private KeyModifiers _touchModifiers;
    private readonly List<InputAction> _batch = [];
    private DisplayInfo? _display;
    private int _lastX;
    private int _lastY;
    private bool _lastPointerWasRelative;
    private double _moveRemainderX;
    private double _moveRemainderY;
    private double _verticalRemainder;
    private double _horizontalRemainder;

    /// <summary>Creates a translator that sends through <paramref name="injector"/>.</summary>
    /// <param name="injector">Where the batches go.</param>
    /// <param name="logger">The input log.</param>
    /// <param name="isSearchOpen">Whether Windows Search is the foreground window (null: never asked).</param>
    /// <param name="touchInjector">Optional Windows synthetic touch injector for <c>touchEvent</c>.</param>
    public WindowsInputTranslator(IInputInjector injector, ILogger logger, Func<bool>? isSearchOpen = null, ITouchInjector? touchInjector = null)
    {
        _injector = injector;
        _touchInjector = touchInjector;
        _log = logger;
        _isSearchOpen = isSearchOpen;
    }

    /// <summary>Modifier keys (kVK) held right now, left and right apart.</summary>
    public IReadOnlyCollection<ushort> HeldModifiers => _heldModifiers;

    /// <inheritdoc />
    public void SetDisplay(DisplayInfo display)
    {
        if (_display != display) CancelTouches();
        _display = display;
    }

    /// <summary>
    /// A point in the display's point space → virtual-desktop pixels:
    /// <c>px = x / pointWidth × pixelWidth + originX</c>, clamped inside the monitor. A point on the
    /// last point row or column (where the client puts edge positions) lands on the last pixel, so
    /// the taskbar and screen edges respond as they do for a real mouse.
    /// </summary>
    public static (int X, int Y) MapToPixels(DisplayInfo display, float x, float y)
    {
        static int Axis(double value, int points, int pixels, double origin)
        {
            if (points <= 0 || pixels <= 0) return (int)origin;
            int pixel = value >= points - 1 ? pixels - 1 : (int)Math.Floor(value / points * pixels);
            return (int)origin + Math.Clamp(pixel, 0, pixels - 1);
        }
        return (Axis(x, display.PointWidth, display.PixelWidth, display.OriginX),
                Axis(y, display.PointHeight, display.PixelHeight, display.OriginY));
    }

    /// <inheritdoc />
    public void Pointer(PointerEvent pointerEvent)
    {
        if (pointerEvent.Action == PointerAction.MoveBy)
        {
            _moveRemainderX += pointerEvent.X;
            _moveRemainderY += pointerEvent.Y;
            var dx = (int)Math.Truncate(_moveRemainderX);
            var dy = (int)Math.Truncate(_moveRemainderY);
            _moveRemainderX -= dx;
            _moveRemainderY -= dy;
            if (dx == 0 && dy == 0) return;
            _lastPointerWasRelative = true;
            _batch.Clear();
            _batch.Add(InputAction.MoveBy(dx, dy));
            Flush();
            return;
        }
        if (_display is null)
        {
            if (pointerEvent.Action is not (PointerAction.Down or PointerAction.Up)) return;
            _lastPointerWasRelative = true;
            _batch.Clear();
            if (pointerEvent.Action == PointerAction.Down)
            {
                var implied = PressImplied(pointerEvent.Modifiers);
                if (implied.Count > 0) _impliedForButton[pointerEvent.Button] = implied;
                _batch.Add(InputAction.MouseButtonHere(Map(pointerEvent.Button), true));
                _heldButtons.Add(pointerEvent.Button);
            }
            else
            {
                _batch.Add(InputAction.MouseButtonHere(Map(pointerEvent.Button), false));
                _heldButtons.Remove(pointerEvent.Button);
                if (_impliedForButton.Remove(pointerEvent.Button, out var release)) ReleaseImplied(release);
            }
            Flush();
            return;
        }
        (_lastX, _lastY) = MapToPixels(_display, pointerEvent.X, pointerEvent.Y);
        _lastPointerWasRelative = false;
        _batch.Clear();
        switch (pointerEvent.Action)
        {
            case PointerAction.Move:
                _batch.Add(InputAction.MoveTo(_lastX, _lastY));
                break;
            case PointerAction.Down:
                var implied = PressImplied(pointerEvent.Modifiers);
                if (implied.Count > 0) _impliedForButton[pointerEvent.Button] = implied;
                _batch.Add(InputAction.MoveTo(_lastX, _lastY));
                _batch.Add(InputAction.MouseButtonAt(Map(pointerEvent.Button), true, _lastX, _lastY));
                _heldButtons.Add(pointerEvent.Button);
                break;
            case PointerAction.Up:
                _batch.Add(InputAction.MoveTo(_lastX, _lastY));
                _batch.Add(InputAction.MouseButtonAt(Map(pointerEvent.Button), false, _lastX, _lastY));
                _heldButtons.Remove(pointerEvent.Button);
                if (_impliedForButton.Remove(pointerEvent.Button, out var release)) ReleaseImplied(release);
                break;
        }
        Flush();
    }

    /// <summary>
    /// The wire's signs are the Mac host's (<c>InputInjector.postScroll</c>): it posts line deltas
    /// as they come and continuous deltas negated, so the same event scrolls the same way on either
    /// host. A positive <c>MOUSEEVENTF_WHEEL</c> reveals what's above, as a positive Mac wheel does;
    /// a positive <c>MOUSEEVENTF_HWHEEL</c> scrolls right, the opposite of a Mac's. So lines go as
    /// WHEEL = +deltaY, HWHEEL = −deltaX, and continuous deltas as WHEEL = −deltaY, HWHEEL = +deltaX.
    /// Continuous deltas once took the line signs here, which turned trackpad scrolling around from
    /// every client (a Mac's trackpad and an iPad's alike).
    /// </summary>
    public void Scroll(ScrollEvent scrollEvent)
    {
        if (scrollEvent.Phase == ScrollPhase.Began)
        {
            _verticalRemainder = 0;
            _horizontalRemainder = 0;
        }
        int vertical, horizontal;
        if (scrollEvent.IsContinuous)
        {
            _verticalRemainder += -scrollEvent.DeltaY * WheelDelta / PointsPerNotch;
            _horizontalRemainder += scrollEvent.DeltaX * WheelDelta / PointsPerNotch;
            vertical = (int)Math.Truncate(_verticalRemainder);
            horizontal = (int)Math.Truncate(_horizontalRemainder);
            _verticalRemainder -= vertical;
            _horizontalRemainder -= horizontal;
        }
        else
        {
            vertical = (int)Math.Round(scrollEvent.DeltaY * (double)WheelDelta);
            horizontal = (int)Math.Round(-scrollEvent.DeltaX * (double)WheelDelta);
        }
        if (vertical == 0 && horizontal == 0) return;
        _batch.Clear();
        var implied = PressImplied(scrollEvent.Modifiers);
        if (vertical != 0) _batch.Add(InputAction.VerticalWheel(vertical));
        if (horizontal != 0) _batch.Add(InputAction.HorizontalWheelBy(horizontal));
        ReleaseImplied(implied);
        Flush();
    }

    /// <inheritdoc />
    public void Key(KeyEvent keyEvent)
    {
        var code = keyEvent.KeyCode;
        if (ScanCodes.For(code) is not { } scan)
        {
            if (code != ScanCodes.Function) _log.LogInformation("dropping key 0x{KeyCode:X2}: no Windows key", code);
            return;
        }
        if (_swallowedKeys.Contains(code))
        {
            if (!keyEvent.IsDown) _swallowedKeys.Remove(code);
            return;
        }
        _batch.Clear();
        if (keyEvent.IsDown && !keyEvent.IsRepeat && IsSearchChord(keyEvent) && _isSearchOpen?.Invoke() == true)
        {
            // Win S opens Search but, unlike Win Tab and Task View, doesn't close it again, so the
            // Search button's second tap would do nothing. Escape closes it and puts focus back.
            // The Win key isn't pressed: Win down and up with nothing between opens Start.
            _swallowedKeys.Add(code);
            var escape = ScanCodes.For(ScanCodes.Escape)!.Value;
            _batch.Add(InputAction.KeyScan(escape.Code, escape.Extended, true));
            _batch.Add(InputAction.KeyScan(escape.Code, escape.Extended, false));
            Flush();
            return;
        }
        if (ScanCodes.IsModifier(code))
        {
            _impliedForTouch.Remove(code); // an explicit modifier event takes ownership
            if (keyEvent.IsDown) _heldModifiers.Add(code); else _heldModifiers.Remove(code);
            _batch.Add(InputAction.KeyScan(scan.Code, scan.Extended, keyEvent.IsDown));
            Flush();
            return;
        }
        if (keyEvent.IsDown && !keyEvent.IsRepeat && !_heldKeys.Contains(code))
        {
            var implied = PressImplied(keyEvent.Modifiers);
            if (implied.Count > 0) _impliedForKey[code] = implied;
        }
        _batch.Add(InputAction.KeyScan(scan.Code, scan.Extended, keyEvent.IsDown));
        if (keyEvent.IsDown)
        {
            _heldKeys.Add(code);
        }
        else
        {
            _heldKeys.Remove(code);
            if (_impliedForKey.Remove(code, out var release)) ReleaseImplied(release);
        }
        Flush();
    }

    /// <summary>S with Win and no other modifier, carried by the event or held.</summary>
    private bool IsSearchChord(KeyEvent keyEvent)
    {
        if (keyEvent.KeyCode != ScanCodes.LetterS) return false;
        var win = keyEvent.Modifiers.HasFlag(KeyModifiers.Command)
            || _heldModifiers.Contains(ScanCodes.LeftCommand) || _heldModifiers.Contains(ScanCodes.RightCommand);
        var others = (keyEvent.Modifiers & (KeyModifiers.Control | KeyModifiers.Option | KeyModifiers.Shift)) != 0
            || _heldModifiers.Any(key => key is not (ScanCodes.LeftCommand or ScanCodes.RightCommand));
        return win && !others;
    }

    /// <inheritdoc />
    public void Text(string text)
    {
        _batch.Clear();
        for (var i = 0; i < text.Length; i++)
        {
            var unit = text[i];
            if (unit == '\r' || unit == '\n')
            {
                if (unit == '\r' && i + 1 < text.Length && text[i + 1] == '\n') i++;
                AddTap(ScanCodes.Return);
            }
            else if (unit == '\t')
            {
                AddTap(ScanCodes.Tab);
            }
            else
            {
                _batch.Add(InputAction.UnicodeUnit(unit, true));
                _batch.Add(InputAction.UnicodeUnit(unit, false));
            }
        }
        Flush();

        void AddTap(ushort macKey)
        {
            var scan = ScanCodes.For(macKey)!.Value;
            _batch.Add(InputAction.KeyScan(scan.Code, scan.Extended, true));
            _batch.Add(InputAction.KeyScan(scan.Code, scan.Extended, false));
        }
    }

    /// <inheritdoc />
    public void Touch(TouchEvent touchEvent)
    {
        if (_display is null)
        {
            LogTouchDrop("missingDisplay");
            return;
        }
        if (_touchInjector is null)
        {
            LogTouchDrop("absentInjector");
            return;
        }
        if (!_touchInjector.IsAvailable)
        {
            LogTouchDrop("deviceUnavailable");
            CancelTouches();
            return;
        }
        if (touchEvent.Contacts.Count == 0)
        {
            // Intentional empty-snapshot cancellation (not an error).
            CancelTouches();
            return;
        }
        if (touchEvent.Contacts.Count > TouchEvent.MaxContacts)
        {
            LogTouchDrop("tooManyContacts");
            CancelTouches();
            return;
        }
        if (_touchDropSuppressor.TryRecover(out var previousDrop, out var suppressedDrops))
        {
            _log.LogInformation("touch input accepted again (was {Reason}, suppressed {Count})", previousDrop, suppressedDrops);
        }
        var hasActive = false;
        Span<TouchPoint> points = stackalloc TouchPoint[touchEvent.Contacts.Count];
        for (var i = 0; i < points.Length; i++)
        {
            var contact = touchEvent.Contacts[i];
            var (px, py) = MapToPixels(_display, contact.X, contact.Y);
            points[i] = new TouchPoint(contact.Id, contact.Phase, px, py);
            if (contact.Phase is TouchPhase.Down or TouchPhase.Move) hasActive = true;
        }
        if (hasActive && touchEvent.Modifiers != _touchModifiers)
        {
            _batch.Clear();
            _touchModifiers = touchEvent.Modifiers;
            var wanted = ModifierKeys(_touchModifiers);
            var stale = _impliedForTouch.Where(k => !wanted.Contains(k)).ToList();
            ReleaseImplied(stale);
            foreach (var key in stale) _impliedForTouch.Remove(key);
            _impliedForTouch.AddRange(PressImplied(touchEvent.Modifiers));
            Flush();
        }
        _hasActiveTouches = _touchInjector.SendTouch(points);
        if (!_hasActiveTouches) ReleaseTouchModifiers();
    }

    private void LogTouchDrop(string reason)
    {
        if (!_touchDropSuppressor.ShouldLog(reason, Environment.TickCount64, out var suppressed)) return;
        if (suppressed > 0)
            _log.LogWarning("touch event dropped ({Reason}, suppressed {Count})", reason, suppressed);
        else
            _log.LogWarning("touch event dropped ({Reason})", reason);
    }

    private void CancelTouches()
    {
        if (_hasActiveTouches) _touchInjector?.CancelAll();
        _hasActiveTouches = false;
        ReleaseTouchModifiers();
    }

    private void ReleaseTouchModifiers()
    {
        _touchModifiers = 0;
        if (_impliedForTouch.Count == 0) return;
        _batch.Clear();
        ReleaseImplied(_impliedForTouch);
        _impliedForTouch.Clear();
        Flush();
    }

    /// <inheritdoc />
    public void ReleaseAll()
    {
        CancelTouches();
        _batch.Clear();
        foreach (var button in _heldButtons.OrderBy(b => b))
            _batch.Add(_display is null || _lastPointerWasRelative
                ? InputAction.MouseButtonHere(Map(button), false)
                : InputAction.MouseButtonAt(Map(button), false, _lastX, _lastY));
        _heldButtons.Clear();
        _impliedForButton.Clear();
        _moveRemainderX = 0;
        _moveRemainderY = 0;
        foreach (var key in _heldKeys.OrderBy(k => k))
        {
            if (ScanCodes.For(key) is { } scan) _batch.Add(InputAction.KeyScan(scan.Code, scan.Extended, false));
        }
        _heldKeys.Clear();
        _impliedForKey.Clear();
        _swallowedKeys.Clear();
        foreach (var modifier in _heldModifiers.OrderBy(k => k))
        {
            var scan = ScanCodes.For(modifier)!.Value;
            _batch.Add(InputAction.KeyScan(scan.Code, scan.Extended, false));
        }
        _heldModifiers.Clear();
        Flush();
    }

    /// <summary>Releases everything still held.</summary>
    public void Dispose() => ReleaseAll();

    /// <summary>
    /// The left-hand keys for a chord's modifiers, in the order a hand presses them (Ctrl, Alt,
    /// Shift, Win). Caps Lock and Fn are never pressed implicitly.
    /// </summary>
    public static List<ushort> ModifierKeys(KeyModifiers modifiers)
    {
        var keys = new List<ushort>(4);
        if (modifiers.HasFlag(KeyModifiers.Control)) keys.Add(ScanCodes.LeftControl);
        if (modifiers.HasFlag(KeyModifiers.Option)) keys.Add(ScanCodes.LeftOption);
        if (modifiers.HasFlag(KeyModifiers.Shift)) keys.Add(ScanCodes.LeftShift);
        if (modifiers.HasFlag(KeyModifiers.Command)) keys.Add(ScanCodes.LeftCommand);
        return keys;
    }

    private List<ushort> PressImplied(KeyModifiers modifiers)
    {
        var implied = ModifierKeys(modifiers).Where(key => !IsSideHeld(key)).ToList();
        foreach (var key in implied)
        {
            _heldModifiers.Add(key);
            var scan = ScanCodes.For(key)!.Value;
            _batch.Add(InputAction.KeyScan(scan.Code, scan.Extended, true));
        }
        return implied;
    }

    private void ReleaseImplied(List<ushort> implied)
    {
        for (var i = implied.Count - 1; i >= 0; i--)
        {
            var key = implied[i];
            if (!_heldModifiers.Remove(key)) continue;
            var scan = ScanCodes.For(key)!.Value;
            _batch.Add(InputAction.KeyScan(scan.Code, scan.Extended, false));
        }
    }

    /// <summary>Either side of this modifier is already down.</summary>
    private bool IsSideHeld(ushort key) => key switch
    {
        ScanCodes.LeftControl => _heldModifiers.Contains(ScanCodes.LeftControl) || _heldModifiers.Contains(ScanCodes.RightControl),
        ScanCodes.LeftOption => _heldModifiers.Contains(ScanCodes.LeftOption) || _heldModifiers.Contains(ScanCodes.RightOption),
        ScanCodes.LeftShift => _heldModifiers.Contains(ScanCodes.LeftShift) || _heldModifiers.Contains(ScanCodes.RightShift),
        ScanCodes.LeftCommand => _heldModifiers.Contains(ScanCodes.LeftCommand) || _heldModifiers.Contains(ScanCodes.RightCommand),
        _ => _heldModifiers.Contains(key),
    };

    private static MouseButton Map(PointerButton button) => button switch
    {
        PointerButton.Right => MouseButton.Right,
        PointerButton.Middle => MouseButton.Middle,
        PointerButton.Back => MouseButton.Back,
        PointerButton.Forward => MouseButton.Forward,
        _ => MouseButton.Left,
    };

    private void Flush()
    {
        if (_batch.Count == 0) return;
        _injector.Send(System.Runtime.InteropServices.CollectionsMarshal.AsSpan(_batch));
        _batch.Clear();
    }
}
