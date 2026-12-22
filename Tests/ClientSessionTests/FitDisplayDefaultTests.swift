import Foundation
import Testing
@testable import VantageClientLogic

@Suite struct FitDisplayDefaultTests {
    /// Every computer fits its display until the person turns it off. Earlier builds saved `false` on every Edit Computer save, so a stored
    /// `false` only counts once `fitDisplayChosen` says the person chose it, and an entry saved
    /// before the flag existed (or by an older build on another device) decodes as unchosen.
    @Test @MainActor func fitDisplayDefaultsOn() throws {
        #expect(SavedDevice.fitsDisplay(saved: nil, chosen: nil, platform: .windows))
        #expect(SavedDevice.fitsDisplay(saved: false, chosen: nil, platform: .windows), "an old build's false wasn't a choice")
        #expect(!SavedDevice.fitsDisplay(saved: false, chosen: true, platform: .windows), "turned off stays off")
        #expect(SavedDevice.fitsDisplay(saved: nil, chosen: nil, platform: .macOS))
        #expect(SavedDevice.fitsDisplay(saved: false, chosen: nil, platform: .macOS))
        #expect(!SavedDevice.fitsDisplay(saved: false, chosen: true, platform: .macOS))

        let older = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"Desk PC","host":"desk.tail1234.ts.net","port":47820,"os":"Windows","connectionCount":1,"naturalScroll":true,"useVirtualDisplay":false}"#
        var device = try JSONDecoder().decode(SavedDevice.self, from: Data(older.utf8))
        #expect(device.fitDisplayChosen == nil && device.fitsDisplay(on: device.platform))
        device.useVirtualDisplay = false
        device.fitDisplayChosen = true
        let roundTrip = try JSONDecoder().decode(SavedDevice.self, from: JSONEncoder().encode(device))
        #expect(roundTrip.fitDisplayChosen == true && !roundTrip.fitsDisplay(on: .windows), "the choice survives a sync round trip")
    }

    /// Sound is on until the person turns it off, whatever builds without `playMacAudioChosen` saved.
    @Test @MainActor func soundDefaultsOnUntilTurnedOff() throws {
        let older = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"Studio Mac","host":"studio.tail1234.ts.net","port":47820,"os":"macOS","connectionCount":1,"naturalScroll":true,"playMacAudio":false}"#
        var device = try JSONDecoder().decode(SavedDevice.self, from: Data(older.utf8))
        #expect(device.playMacAudioChosen == nil && device.playsAudio)
        device.playMacAudioChosen = true
        let roundTrip = try JSONDecoder().decode(SavedDevice.self, from: JSONEncoder().encode(device))
        #expect(!roundTrip.playsAudio, "turned off stays off through a sync")
        device.playMacAudio = true
        #expect(device.playsAudio)
    }

    /// Everyone moves to Direct Touch once; Trackpad chosen afterwards stays, and a launch that
    /// pins the mode is neither changed nor counted.
    @Test @MainActor func directTouchMigratesOnce() throws {
        let suite = "touch-migration-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = ScreenSessionModel.touchModeKey
        defaults.set("trackpad", forKey: key)

        TouchModeMigration.run(in: defaults, launchArguments: [key: "trackpad"])
        #expect(defaults.string(forKey: key) == "trackpad" && !defaults.bool(forKey: TouchModeMigration.migratedKey))

        TouchModeMigration.run(in: defaults, launchArguments: [:])
        #expect(defaults.string(forKey: key) == "direct")

        defaults.set("trackpad", forKey: key)
        TouchModeMigration.run(in: defaults, launchArguments: [:])
        #expect(defaults.string(forKey: key) == "trackpad")
    }
}
