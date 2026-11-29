using System.Text.Json.Serialization;

namespace Vantage.Protocol.Messages;

// Agents on the computer (Swift Messages/AgentMessages.swift). This host knows the types so both
// sides stay in step, but doesn't offer agents: it never advertises HostCapabilities.Agents, so a
// device never sends AgentControl here, and the host never sends AgentState.

/// <summary>What an <see cref="AgentControl"/> asks for (a string, so a newer action still decodes).</summary>
public static class AgentControlActions
{
    public const string Pause = "pause";
    public const string Resume = "resume";
    public const string Approve = "approve";
    public const string Deny = "deny";
    public const string Stop = "stop";
}

/// <summary>An agent's state for the banner (a string, so a later state still decodes).</summary>
public static class AgentRunStates
{
    public const string Idle = "idle";
    public const string Working = "working";
    public const string Waiting = "waiting";
    public const string Paused = "paused";
    public const string PausedForYou = "pausedForYou";
    public const string Blocked = "blocked";
}

/// <summary>Device → host (69): pause, resume, stop, or answer an approval. Gated on <c>HostCapabilities.agents</c>.</summary>
public sealed record AgentControl : IMessage
{
    MessageKind IMessage.Kind => MessageKind.AgentControl;
    /// <summary>An <see cref="AgentControlActions"/> value.</summary>
    [JsonPropertyName("action")] public required string Action { get; init; }
    [JsonPropertyName("agentID")] public string? AgentID { get; init; }
    [JsonPropertyName("approvalID")] public string? ApprovalID { get; init; }
    [JsonPropertyName("remember")] public bool? Remember { get; init; }
}

/// <summary>Where an agent's last action landed, in display points from that display's top left.</summary>
public sealed record AgentPoint
{
    [JsonPropertyName("displayID")] public required uint DisplayID { get; init; }
    [JsonPropertyName("x")] public required double X { get; init; }
    [JsonPropertyName("y")] public required double Y { get; init; }
}

/// <summary>One agent as the device's banner shows it.</summary>
public sealed record AgentSummary
{
    [JsonPropertyName("id")] public required string Id { get; init; }
    [JsonPropertyName("name")] public required string Name { get; init; }
    [JsonPropertyName("kind")] public required string Kind { get; init; }
    [JsonPropertyName("color")] public required int Color { get; init; }
    /// <summary>An <see cref="AgentRunStates"/> value.</summary>
    [JsonPropertyName("state")] public required string State { get; init; }
    [JsonPropertyName("activity")] public string? Activity { get; init; }
    [JsonPropertyName("point")] public AgentPoint? Point { get; init; }
    [JsonPropertyName("displayID")] public uint? DisplayID { get; init; }
    [JsonPropertyName("unreadReports")] public int? UnreadReports { get; init; }
}

/// <summary>Something an agent wants to do that the person has to allow first.</summary>
public sealed record AgentApproval
{
    [JsonPropertyName("id")] public required string Id { get; init; }
    [JsonPropertyName("agentID")] public required string AgentID { get; init; }
    [JsonPropertyName("title")] public required string Title { get; init; }
    [JsonPropertyName("detail")] public string? Detail { get; init; }
    [JsonPropertyName("bundleID")] public string? BundleID { get; init; }
    [JsonPropertyName("canRemember")] public required bool CanRemember { get; init; }
    [JsonPropertyName("expiresIn")] public required int ExpiresIn { get; init; }
}

/// <summary>Host → device (79): every agent and approval. Only to a client that said <c>features.agents</c> (never from this host).</summary>
public sealed record AgentState : IMessage
{
    MessageKind IMessage.Kind => MessageKind.AgentState;
    [JsonPropertyName("agents")] public required IReadOnlyList<AgentSummary> Agents { get; init; }
    [JsonPropertyName("approvals")] public required IReadOnlyList<AgentApproval> Approvals { get; init; }
    [JsonPropertyName("isPaused")] public required bool IsPaused { get; init; }
    [JsonPropertyName("revision")] public required uint Revision { get; init; }
}
