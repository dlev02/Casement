using System.Text.Json.Serialization;

namespace Vantage.Protocol.Messages;

// The Mac issues a fresh, opaque handle per window in each picker. The PC understands these
// messages for interop but refuses the session before signing in, without displacing a screen.
public sealed record SharedWindow
{
    [JsonPropertyName("id")] public required Guid Id { get; init; }
    [JsonPropertyName("app")] public required string App { get; init; }
    [JsonPropertyName("title")] public required string Title { get; init; }
    [JsonPropertyName("iconID")] public required string IconID { get; init; }
}

public sealed record LaunchableApp
{
    [JsonPropertyName("id")] public required Guid Id { get; init; }
    [JsonPropertyName("name")] public required string Name { get; init; }
    [JsonPropertyName("iconID")] public required string IconID { get; init; }
}

public sealed record WindowList : IMessage
{
    MessageKind IMessage.Kind => MessageKind.WindowList;
    [JsonPropertyName("windows")] public required IReadOnlyList<SharedWindow> Windows { get; init; }
    [JsonPropertyName("icons")] public required IReadOnlyDictionary<string, byte[]> Icons { get; init; }
    [JsonPropertyName("apps")] public IReadOnlyList<LaunchableApp>? Apps { get; init; }
}

public sealed record WindowRequest : IMessage
{
    MessageKind IMessage.Kind => MessageKind.WindowRequest;
    [JsonPropertyName("id")] public Guid? Id { get; init; }
    [JsonPropertyName("resize")] public Viewport? Resize { get; init; }
    [JsonPropertyName("quality")] public required QualityPreset Quality { get; init; }
    [JsonPropertyName("targetFPS")] public required int TargetFPS { get; init; }
    [JsonPropertyName("preferredCodec")] public VideoCodec? PreferredCodec { get; init; }
    [JsonPropertyName("bringForward")] public bool? BringForward { get; init; }
    [JsonPropertyName("launchAppID")] public Guid? LaunchAppID { get; init; }
    [JsonPropertyName("iconIDs")] public IReadOnlyList<string>? IconIDs { get; init; }
}
