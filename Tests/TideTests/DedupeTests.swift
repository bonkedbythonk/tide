import Foundation
import Testing
@testable import MusicSample

struct DedupeTests {
    private func song(_ id: String, _ title: String, _ artist: String, _ duration: TimeInterval) -> Song {
        Song(id: id, title: title, artist: artist, album: "", duration: duration)
    }

    @Test func sameArtistAndLengthIsOneUpload() {
        let video = song("a", "【REVIVƎR】| Solo Leveling S2 EP 9 OST (Piano & Orchestra)", "PianoPrinceOfAnime", 223)
        let track = song("b", "REVIVƎR (PIANO VERSION) - Solo Leveling S2 - Emotional", "PianoPrinceOfAnime", 223)
        #expect(Player.sameUpload(of: video, as: track))
    }

    @Test func differentLengthOrArtistIsNot() {
        let a = song("a", "One", "Artist", 223)
        #expect(!Player.sameUpload(of: a, as: song("b", "Two", "Artist", 230)))
        #expect(!Player.sameUpload(of: a, as: song("c", "One", "Other", 223)))
        #expect(!Player.sameUpload(of: song("d", "X", "Artist", 0), as: song("e", "Y", "Artist", 0)))
    }
}
