import Testing
import Foundation
import AppKit
@testable import Milo

/// What the now-playing row reads of a track playing on another Spotify device: the remote
/// only while Spotify is the chosen source, and the icon its device line draws.
struct TakeOverRowTests {

    private func spotify(source: String = "spotify", remote: String) throws -> MiloAudioState {
        try MiloAudioState.decode(Data("""
        {"source":"\(source)","switching":false,"service":"running","service_error":null,"availability":{},
         "session":null,"controls":["take_over"],"resume":null,
         "details":{"kind":"spotify","remote":\(remote)},
         "multiroom_enabled":false,"equalizer_effects_enabled":true}
        """.utf8))
    }

    private let remote = """
    {"device_name":"iPhone","device_type":"smartphone","title":"So What","artist":"Miles Davis",
     "album":null,"artwork":null,"paused":false}
    """

    @Test("The remote is read while Spotify is the chosen source, and only then")
    func theRemoteBelongsToSpotify() throws {
        #expect(try spotify(remote: remote).spotifyRemote?.deviceName == "iPhone")
        #expect(try spotify(remote: "null").spotifyRemote == nil)
        #expect(try spotify(source: "radio", remote: remote).spotifyRemote == nil)
    }

    @Test("Each kind of device has its own icon, and anything else is a speaker",
          arguments: [
            ("computer", "laptopcomputer"), ("chromebook", "laptopcomputer"),
            ("smartphone", "iphone"), ("tablet", "ipad"),
            ("tv", "tv"), ("stb", "tv"), ("cast_video", "tv"),
            ("game_console", "gamecontroller"), ("automobile", "car"), ("car_thing", "car"),
            ("smartwatch", "applewatch"),
            ("speaker", "hifispeaker"), ("avr", "hifispeaker"), ("cast_audio", "hifispeaker"),
            ("unknown", "hifispeaker"), ("hologram", "hifispeaker"),
          ])
    func eachDeviceHasItsIcon(type: String, symbol: String) {
        let elsewhere = NowPlayingInfo.Elsewhere(deviceName: "x", deviceType: type)
        #expect(elsewhere.symbolName == symbol)
    }

    @Test("Every icon the device line can draw exists on this macOS")
    func everySymbolExists() {
        let types = ["computer", "smartphone", "tablet", "tv", "game_console", "automobile",
                     "smartwatch", "speaker"]
        for type in types {
            let name = NowPlayingInfo.Elsewhere(deviceName: "x", deviceType: type).symbolName
            #expect(NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil, "\(name)")
        }
    }

    @Test("Every localization names the take-over")
    func everyLocalizationHasTheTakeOver() throws {
        let languages = Bundle.main.localizations.filter { $0 != "Base" }
        #expect(languages.count >= 8)
        for language in languages {
            let path = try #require(Bundle.main.path(forResource: language, ofType: "lproj"))
            let bundle = try #require(Bundle(path: path))
            let takeOver = NSLocalizedString("player.takeOver", bundle: bundle, comment: "")
            #expect(takeOver.contains("Milō"), "\(language): \(takeOver)")
        }
    }
}
