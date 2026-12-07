//  Now-playing row height.
//
//  A track playing on another Spotify device puts a pill above the title. When a take-over
//  lands, the pill goes; if the row's height followed, the whole panel would shrink in one
//  jump, with no animation possible (panel heights only animate through MenuBarShell's
//  timer). So the row's text column is pinned to the cover's height, and the pill, a title
//  and an artist must fit in it. Measured here, since nothing else shows it short of a
//  take-over by hand.

import AppKit
import SwiftUI
import Testing
@testable import Milo

@MainActor
private func height(of view: some View) -> CGFloat {
    NSHostingView(rootView: view).fittingSize.height
}

@MainActor
private func rowHeight(_ elsewhere: NowPlayingInfo.Elsewhere?, store: MiloStore) -> CGFloat {
    let info = NowPlayingInfo(id: nil, title: "Will I See You Again?", artist: "Thee Sacred Souls",
                              artworkURL: nil, badgeArtworkURL: nil, isPlaying: false,
                              elsewhere: elsewhere)
    return height(of: NowPlayingRow(store: store, info: info))
}

@MainActor
@Suite("Now-playing row height")
struct NowPlayingRowLayoutTests {

    @Test("The device pill coming or going does not change the row's height")
    func thePillDoesNotChangeTheHeight() {
        let store = MiloStore()
        let bare = rowHeight(nil, store: store)
        let paused = rowHeight(.init(deviceName: "Mac mini de Léo", deviceType: "computer"), store: store)
        let playing = rowHeight(.init(deviceName: "Mac mini de Léo", deviceType: "computer", isPlaying: true),
                                store: store)

        #expect(bare > 0)
        #expect(paused == bare)
        #expect(playing == bare)
    }

    @Test("The pill, a title and an artist fit beside the cover, so the pinned column clips nothing")
    func theThreeLinesFit() {
        let pill = height(of: DevicePill(elsewhere: .init(deviceName: "iPhone", deviceType: "smartphone"),
                                         width: 200))
        let line = height(of: Text("Ag").font(.system(size: NowPlayingMetrics.textSize, weight: .semibold)))

        #expect(pill > 0 && line > 0)
        // VStack spacing 2 between the three.
        #expect(pill + 2 + line + 2 + line <= NowPlayingMetrics.artworkSize, "pill \(pill), line \(line)")
    }
}
