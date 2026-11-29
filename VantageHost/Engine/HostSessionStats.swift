import Foundation
import VantageCore

/// One screen session as the menu shows it while it's open: what streams, how the device reaches
/// this Mac, and the measured rates (`HostSession.liveStats`, sampled once a second by
/// `HostController.followSessionStats` only while the menu is open).
nonisolated struct HostSessionStats: Sendable, Equatable {
    var display: DisplayInfo
    var codec: VideoCodec
    var quality: QualityPreset
    var reach: PeerReach
    /// Frames sent a second since the last sample; nil until there are two samples.
    var framesPerSecond: Double?
    /// Video kilobits sent a second since the last sample; nil until there are two samples.
    var kilobitsPerSecond: Double?
    /// The adaptive controller's bitrate ceiling right now.
    var targetKbps: Int
}
