using System.Text.Json.Serialization;

namespace Vantage.Protocol.Messages;

// The Apps rail, Fill Windows and text focus (Swift Messages/AppMessages.swift). This host knows
// the types so both sides stay in step, but doesn't offer any of it: it never advertises
// HostCapabilities.Apps, WindowFill or TextFocus, so a device never sends AppCommand or
// WindowOptions here, and the host never sends AppList, AppIcon or TextFocus.

/// <summary>What an <see cref="AppCommand"/> asks for (a string, so a newer action still decodes).</summary>
public static class AppActions
{
    public const string Subscribe = "subscribe";
    public const string Unsubscribe = "unsubscribe";
    public const string Activate = "activate";
    public const string Open = "open";
    public const string Hide = "hide";
    public const string Quit = "quit";
    public const string Icons = "icons";
}

/// <summary>Device → host (67): the Apps rail's requests. Gated on <c>HostCapabilities.apps</c>.</summary>
public sealed record AppCommand : IMessage
{
    MessageKind IMessage.Kind => MessageKind.AppCommand;
    /// <summary>An <see cref="AppActions"/> value.</summary>
    [JsonPropertyName("action")] public required string Action { get; init; }
    [JsonPropertyName("pid")] public int? Pid { get; init; }
    [JsonPropertyName("bundleID")] public string? BundleID { get; init; }
    [JsonPropertyName("iconIDs")] public IReadOnlyList<string>? IconIDs { get; init; }
    [JsonPropertyName("pixels")] public int? Pixels { get; init; }
}

/// <summary>One running app as the rail shows it.</summary>
public sealed record RunningApp
{
    [JsonPropertyName("pid")] public required int Pid { get; init; }
    [JsonPropertyName("bundleID")] public string? BundleID { get; init; }
    [JsonPropertyName("name")] public required string Name { get; init; }
    [JsonPropertyName("isFront")] public required bool IsFront { get; init; }
    [JsonPropertyName("isHidden")] public required bool IsHidden { get; init; }
    [JsonPropertyName("iconID")] public required string IconID { get; init; }
}

/// <summary>Host → device (76): every ordinary running app, front first, then most recently used.</summary>
public sealed record AppList : IMessage
{
    MessageKind IMessage.Kind => MessageKind.AppList;
    [JsonPropertyName("apps")] public required IReadOnlyList<RunningApp> Apps { get; init; }
}

/// <summary>Host → device (77): one app icon as a PNG of about 120 pixels.</summary>
public sealed record AppIcon : IMessage
{
    MessageKind IMessage.Kind => MessageKind.AppIcon;
    [JsonPropertyName("iconID")] public required string IconID { get; init; }
    [JsonPropertyName("png")] public required byte[] Png { get; init; }
}

/// <summary>
/// Device → host (68): omitted switches retain their values. Missing or empty focusedAppBundleID stops tracking. Gated on
/// <c>HostCapabilities.windowFill</c>, <c>textFocus</c>, <c>cursorVisibility</c>, <c>windowButtons</c>, <c>promptFocus</c> or <c>appMode</c>.
/// </summary>
public sealed record WindowOptions : IMessage
{
    MessageKind IMessage.Kind => MessageKind.WindowOptions;
    [JsonPropertyName("fillWindows")] public bool? FillWindows { get; init; }
    [JsonPropertyName("reportTextFocus")] public bool? ReportTextFocus { get; init; }
    /// <summary>Draw the pointer into the picture (<c>cursorVisibility</c>; the Mac host only).</summary>
    [JsonPropertyName("showsCursor")] public bool? ShowsCursor { get; init; }
    /// <summary>Send <see cref="WindowButtonsSnapshot"/> (<c>windowButtons</c>; the Mac host only).</summary>
    [JsonPropertyName("reportWindowButtons")] public bool? ReportWindowButtons { get; init; }
    [JsonPropertyName("ignoreStageManager")] public bool? IgnoreStageManager { get; init; }
    [JsonPropertyName("focusedAppBundleID")] public string? FocusedAppBundleID { get; init; }
    [JsonPropertyName("reportPromptFocus")] public bool? ReportPromptFocus { get; init; }
}

/// <summary>Host → device (78): the front app's focus moved into or out of a text field.</summary>
public sealed record TextFocus : IMessage
{
    MessageKind IMessage.Kind => MessageKind.TextFocus;
    [JsonPropertyName("isTextField")] public required bool IsTextField { get; init; }
}

[JsonConverter(typeof(StrictStringEnumConverter<WindowButtonKind>))]
public enum WindowButtonKind
{
    [JsonStringEnumMemberName("close")] Close,
    [JsonStringEnumMemberName("minimize")] Minimize,
    [JsonStringEnumMemberName("zoom")] Zoom,
}

public sealed record WindowButton
{
    [JsonPropertyName("kind")] public required WindowButtonKind Kind { get; init; }
    [JsonPropertyName("x")] public required double X { get; init; }
    [JsonPropertyName("y")] public required double Y { get; init; }
    [JsonPropertyName("width")] public required double Width { get; init; }
    [JsonPropertyName("height")] public required double Height { get; init; }
    [JsonPropertyName("enabled")] public required bool Enabled { get; init; }
    [JsonPropertyName("isFullScreen")] public bool? IsFullScreen { get; init; }
}

public sealed record WindowButtonCluster
{
    [JsonPropertyName("token")] public required string Token { get; init; }
    [JsonPropertyName("buttons")] public required IReadOnlyList<WindowButton> Buttons { get; init; }
}

/// <summary>Host → device (87): front-to-back visible traffic-light clusters on the captured display.</summary>
public sealed record WindowButtonsSnapshot : IMessage
{
    MessageKind IMessage.Kind => MessageKind.WindowButtons;
    [JsonPropertyName("displayID")] public required uint DisplayID { get; init; }
    [JsonPropertyName("revision")] public required ulong Revision { get; init; }
    [JsonPropertyName("windows")] public required IReadOnlyList<WindowButtonCluster> Windows { get; init; }
}

/// <summary>Device → host (88): asks the host to perform <c>AXPress</c> on a window button.</summary>
public sealed record WindowButtonAction : IMessage
{
    MessageKind IMessage.Kind => MessageKind.WindowButtonAction;
    [JsonPropertyName("token")] public required string Token { get; init; }
    [JsonPropertyName("revision")] public required ulong Revision { get; init; }
    [JsonPropertyName("displayID")] public required uint DisplayID { get; init; }
    [JsonPropertyName("button")] public required WindowButtonKind Button { get; init; }
}

/// <summary>Opaque per-session identity and clipped, normalized top-left display coordinates.</summary>
public sealed record PromptTarget
{
    [JsonPropertyName("id")] public required string Id { get; init; }
    [JsonPropertyName("x")] public required double X { get; init; }
    [JsonPropertyName("y")] public required double Y { get; init; }
    [JsonPropertyName("width")] public required double Width { get; init; }
    [JsonPropertyName("height")] public required double Height { get; init; }
    [JsonPropertyName("acceptsPassword")] public required bool AcceptsPassword { get; init; }
}

/// <summary>Host → device (91), front to back. An empty list clears the loupe.</summary>
public sealed record PromptFocusSnapshot : IMessage
{
    MessageKind IMessage.Kind => MessageKind.PromptFocus;
    [JsonPropertyName("displayID")] public required uint DisplayID { get; init; }
    [JsonPropertyName("revision")] public required ulong Revision { get; init; }
    [JsonPropertyName("prompts")] public required IReadOnlyList<PromptTarget> Prompts { get; init; }
}

public static class AppFocusStates
{
    public const string Ready = "ready";
    public const string Launching = "launching";
    public const string NoWindow = "noWindow";
    public const string NotInstalled = "notInstalled";
}

/// <summary>Host → device (92). The ready rect is normalized to the display. Menu bar height is in points.</summary>
public sealed record AppFocusSnapshot : IMessage
{
    MessageKind IMessage.Kind => MessageKind.AppFocus;
    [JsonPropertyName("displayID")] public required uint DisplayID { get; init; }
    [JsonPropertyName("bundleID")] public required string BundleID { get; init; }
    [JsonPropertyName("state")] public required string State { get; init; }
    [JsonPropertyName("x")] public double? X { get; init; }
    [JsonPropertyName("y")] public double? Y { get; init; }
    [JsonPropertyName("width")] public double? Width { get; init; }
    [JsonPropertyName("height")] public double? Height { get; init; }
    [JsonPropertyName("menuBarHeight")] public double? MenuBarHeight { get; init; }
}
