using System.Runtime.InteropServices;
using Microsoft.Extensions.Logging;
using Windows.Win32;
using Windows.Win32.Devices.Display;
using Windows.Win32.Foundation;
using Windows.Win32.Graphics.Gdi;

namespace Vantage.Host.Windows.Capture.VirtualDisplay;

/// <summary>What the virtual display fitter needs from Windows' display configuration.</summary>
public interface IVirtualDisplayTopology
{
    /// <summary>Capture the layout before adding the first virtual monitor.</summary>
    IDisplayLayout? Snapshot() => null;

    /// <summary>The <c>\\.\DISPLAYn</c> name of the active monitor at <paramref name="target"/>, or null while Windows hasn't turned it on.</summary>
    string? FindSource(VirtualDisplayTarget target);

    /// <summary>
    /// Shows the monitor at <paramref name="gdiName"/> at <paramref name="spec"/>'s mode and scale and
    /// makes it the main display (the taskbar and new windows go to it). Nothing is saved: when the
    /// monitor goes, Windows puts back the arrangement it keeps for the displays left.
    /// </summary>
    bool Show(string gdiName, VirtualDisplayTarget target, VirtualDisplaySpec spec, IDisplayLayout? layout);
}

public interface IDisplayLayout
{
    bool ShowOnly(VirtualDisplayTarget target);
    bool Restore(bool afterRemoval);
    bool AccessDenied { get; }
}

/// <summary>
/// <see cref="IVirtualDisplayTopology"/> through DisplayConfig: <c>QueryDisplayConfig</c> finds the
/// target's source; <c>ChangeDisplaySettingsEx(CDS_FULLSCREEN)</c> sets the mode (never written to
/// the registry); <c>SetDisplayConfig</c> without <c>SDC_SAVE_TO_DATABASE</c> moves every source so
/// the virtual one is at 0, 0 (main), the Mac host's "origins moved, <c>.forSession</c>"; and
/// <see cref="DisplayScales"/> sets the scale.
/// </summary>
public sealed unsafe class VirtualDisplayTopology(ILogger log) : IVirtualDisplayTopology
{
    /// <inheritdoc />
    public string? FindSource(VirtualDisplayTarget target)
    {
        if (Query() is not { } config) return null;
        foreach (var path in config.Paths)
        {
            if (!Matches(path.targetInfo.adapterId, path.targetInfo.id, target)) continue;
            var name = new DISPLAYCONFIG_SOURCE_DEVICE_NAME();
            name.header.type = DISPLAYCONFIG_DEVICE_INFO_TYPE.DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME;
            name.header.size = (uint)sizeof(DISPLAYCONFIG_SOURCE_DEVICE_NAME);
            name.header.adapterId = path.sourceInfo.adapterId;
            name.header.id = path.sourceInfo.id;
            if (PInvoke.DisplayConfigGetDeviceInfo(&name.header) != 0) return null;
            var text = name.viewGdiDeviceName.AsReadOnlySpan();
            var end = text.IndexOf('\0');
            return new string(end >= 0 ? text[..end] : text);
        }
        return null;
    }

    /// <inheritdoc />
    public bool Show(string gdiName, VirtualDisplayTarget target, VirtualDisplaySpec spec, IDisplayLayout? layout)
    {
        if (!SetMode(gdiName, spec)) return false;
        // Exclusive activation puts the sole source at the origin. Making it primary
        // in an extended desktop first would force every application to lay out twice.
        if (layout is null)
        {
            if (!MakeMain(target)) return false;
        }
        else if (!layout.ShowOnly(target))
        {
            log.LogWarning("couldn't confirm virtual-only mode; falling back to the extended desktop");
            if (!MakeMain(target)) return false;
        }
        gdiName = FindSource(target) ?? gdiName;
        if (DisplayScales.Read(gdiName) is { } now && now.Percent != Math.Min(spec.ScalePercent, now.MaximumPercent)
            && !DisplayScales.SetPercent(gdiName, now, spec.ScalePercent))
            log.LogWarning("{Display} refused {Percent}%; leaving {Current}%", gdiName, spec.ScalePercent, now.Percent);
        return true;
    }

    private bool SetMode(string gdiName, VirtualDisplaySpec spec)
    {
        var current = new DEVMODEW { dmSize = (ushort)sizeof(DEVMODEW) };
        fixed (char* name = gdiName)
        {
            if (PInvoke.EnumDisplaySettingsEx(name, ENUM_DISPLAY_SETTINGS_MODE.ENUM_CURRENT_SETTINGS, &current, 0)
                && current.dmPelsWidth == spec.Width && current.dmPelsHeight == spec.Height && current.dmDisplayFrequency == spec.RefreshRate)
                return true;
            var mode = new DEVMODEW
            {
                dmSize = (ushort)sizeof(DEVMODEW),
                dmPelsWidth = (uint)spec.Width,
                dmPelsHeight = (uint)spec.Height,
                dmBitsPerPel = 32,
                dmDisplayFrequency = (uint)spec.RefreshRate,
                dmFields = DEVMODE_FIELD_FLAGS.DM_PELSWIDTH | DEVMODE_FIELD_FLAGS.DM_PELSHEIGHT | DEVMODE_FIELD_FLAGS.DM_BITSPERPEL
                           | DEVMODE_FIELD_FLAGS.DM_DISPLAYFREQUENCY,
            };
            var result = PInvoke.ChangeDisplaySettingsEx(name, &mode, HWND.Null, CDS_TYPE.CDS_FULLSCREEN, null);
            if (result == DISP_CHANGE.DISP_CHANGE_SUCCESSFUL) return true;
            log.LogError("{Display} refused {Spec} ({Result})", gdiName, spec, result);
            return false;
        }
    }

    private bool MakeMain(VirtualDisplayTarget target)
    {
        if (Query() is not { } config) return false;
        var paths = config.Paths;
        var modes = config.Modes;
        int? sourceMode = null;
        foreach (var path in paths)
        {
            if (!Matches(path.targetInfo.adapterId, path.targetInfo.id, target)) continue;
            var index = path.sourceInfo.Anonymous.modeInfoIdx;
            if (index < modes.Length && modes[index].infoType == DISPLAYCONFIG_MODE_INFO_TYPE.DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE) sourceMode = (int)index;
            break;
        }
        if (sourceMode is not { } main)
        {
            log.LogError("the virtual display has no source mode to move");
            return false;
        }
        var origin = modes[main].Anonymous.sourceMode.position;
        if (origin.x == 0 && origin.y == 0) return true;
        for (var i = 0; i < modes.Length; i++)
        {
            if (modes[i].infoType != DISPLAYCONFIG_MODE_INFO_TYPE.DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE) continue;
            modes[i].Anonymous.sourceMode.position.x -= origin.x;
            modes[i].Anonymous.sourceMode.position.y -= origin.y;
        }
        int error;
        fixed (DISPLAYCONFIG_PATH_INFO* pathArray = paths)
        fixed (DISPLAYCONFIG_MODE_INFO* modeArray = modes)
        {
            error = SetDisplayConfig((uint)paths.Length, pathArray, (uint)modes.Length, modeArray,
                                     SdcApply | SdcUseSuppliedDisplayConfig | SdcAllowChanges);
        }
        if (error == 0) return true;
        log.LogError("Windows wouldn't make the virtual display the main one ({Error})", error);
        return false;
    }

    public IDisplayLayout? Snapshot()
    {
        if (Query() is not { } config || config.Paths.Length == 0) return null;
        // Refuse exclusive mode if Windows cannot replay the current paths and modes exactly.
        fixed (DISPLAYCONFIG_PATH_INFO* paths = config.Paths)
        fixed (DISPLAYCONFIG_MODE_INFO* modes = config.Modes)
        {
            if (SetDisplayConfig((uint)config.Paths.Length, paths, (uint)config.Modes.Length, modes,
                                 SdcValidate | SdcUseSuppliedDisplayConfig) != 0) return null;
        }
        return new Layout(config.Paths, config.Modes, log);
    }

    // Keep the pre-Add arrays intact across rotations. Never write the session layout to the database.
    private sealed class Layout(DISPLAYCONFIG_PATH_INFO[] paths, DISPLAYCONFIG_MODE_INFO[] modes, ILogger log) : IDisplayLayout
    {
        public bool ShowOnly(VirtualDisplayTarget target)
        {
            if (Query() is not { } current) return false;
            foreach (var candidate in current.Paths)
            {
                if (!Matches(candidate.targetInfo.adapterId, candidate.targetInfo.id, target)) continue;
                var path = candidate;
                var source = path.sourceInfo.Anonymous.modeInfoIdx;
                var sink = path.targetInfo.Anonymous.modeInfoIdx;
                if (source >= current.Modes.Length || sink >= current.Modes.Length) return false;
                DISPLAYCONFIG_MODE_INFO[] pair = [current.Modes[source], current.Modes[sink]];
                pair[0].Anonymous.sourceMode.position = default;
                path.sourceInfo.Anonymous.modeInfoIdx = 0;
                path.targetInfo.Anonymous.modeInfoIdx = 1;
                if (Apply([path], pair) != 0) return false;
                return Query() is { Paths.Length: 1 } after &&
                    Matches(after.Paths[0].targetInfo.adapterId, after.Paths[0].targetInfo.id, target);
            }
            return false;
        }

        public bool AccessDenied { get; private set; }

        public bool Restore(bool afterRemoval)
        {
            var waitForMonitor = afterRemoval && !AccessDenied;
            AccessDenied = false;
            if (Restored()) return true;
            // DisplayPort link training can outlast Remove. Give automatic recovery
            // a chance before asking Windows to reconcile the saved timings.
            if (waitForMonitor)
            {
                for (var i = 0; i < 6; i++)
                {
                    Thread.Sleep(50);
                    if (Restored()) return true;
                }
            }
            var result = Apply(paths, modes, allowChanges: afterRemoval);
            AccessDenied = result == (int)WIN32_ERROR.ERROR_ACCESS_DENIED;
            if (AccessDenied) return false;
            if (Restored()) return true;
            if (afterRemoval) log.LogDebug("monitor layout still pending after removal ({Error})", result);
            else log.LogDebug("monitor layout pending virtual display removal ({Error})", result);
            return false;
        }

        private static bool SameRefresh(DISPLAYCONFIG_RATIONAL a, DISPLAYCONFIG_RATIONAL b) =>
            a.Denominator == 0 || b.Denominator == 0 || a.Numerator == 0 || b.Numerator == 0 ||
            Math.Abs((double)a.Numerator / a.Denominator - (double)b.Numerator / b.Denominator) < 0.5;

        private bool Restored()
        {
            if (Query() is not { } now || now.Paths.Length != paths.Length) return false;
            foreach (var saved in paths)
            {
                var index = saved.sourceInfo.Anonymous.modeInfoIdx;
                if (index >= modes.Length) return false;
                var expected = modes[index].Anonymous.sourceMode;
                if (!now.Paths.Any(path => path.targetInfo.id == saved.targetInfo.id &&
                    path.targetInfo.adapterId.Equals(saved.targetInfo.adapterId) &&
                    path.targetInfo.rotation == saved.targetInfo.rotation &&
                    SameRefresh(path.targetInfo.refreshRate, saved.targetInfo.refreshRate) &&
                    path.sourceInfo.Anonymous.modeInfoIdx < now.Modes.Length &&
                    now.Modes[path.sourceInfo.Anonymous.modeInfoIdx].Anonymous.sourceMode is var actual &&
                    actual.width == expected.width && actual.height == expected.height && actual.position.Equals(expected.position))) return false;
            }
            return true;
        }

        private static int Apply(DISPLAYCONFIG_PATH_INFO[] selected, DISPLAYCONFIG_MODE_INFO[] selectedModes, bool allowChanges = false)
        {
            fixed (DISPLAYCONFIG_PATH_INFO* p = selected)
            fixed (DISPLAYCONFIG_MODE_INFO* m = selectedModes)
                return SetDisplayConfig((uint)selected.Length, p, (uint)selectedModes.Length, m,
                                        SdcApply | SdcUseSuppliedDisplayConfig | (allowChanges ? SdcAllowChanges : 0));
        }
    }

    private static bool Matches(LUID adapter, uint id, VirtualDisplayTarget target) =>
        id == target.TargetId && VirtualDisplayProtocol.Luid(adapter.LowPart, adapter.HighPart) == target.AdapterLuid;

    private static (DISPLAYCONFIG_PATH_INFO[] Paths, DISPLAYCONFIG_MODE_INFO[] Modes)? Query()
    {
        for (var attempt = 0; attempt < 3; attempt++)
        {
            if (PInvoke.GetDisplayConfigBufferSizes(QUERY_DISPLAY_CONFIG_FLAGS.QDC_ONLY_ACTIVE_PATHS, out var pathCount, out var modeCount) != WIN32_ERROR.NO_ERROR) return null;
            var paths = new DISPLAYCONFIG_PATH_INFO[pathCount];
            var modes = new DISPLAYCONFIG_MODE_INFO[modeCount];
            var error = PInvoke.QueryDisplayConfig(QUERY_DISPLAY_CONFIG_FLAGS.QDC_ONLY_ACTIVE_PATHS, ref pathCount, paths, ref modeCount, modes);
            if (error == WIN32_ERROR.ERROR_INSUFFICIENT_BUFFER) continue;
            if (error != WIN32_ERROR.NO_ERROR) return null;
            return (paths[..(int)pathCount], modes[..(int)modeCount]);
        }
        return null;
    }

    private const uint SdcValidate = 0x40, SdcApply = 0x80, SdcUseSuppliedDisplayConfig = 0x20, SdcAllowChanges = 0x400;

    [DllImport("user32.dll")]
    private static extern int SetDisplayConfig(uint pathCount, DISPLAYCONFIG_PATH_INFO* paths, uint modeCount, DISPLAYCONFIG_MODE_INFO* modes, uint flags);
}
