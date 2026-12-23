import Foundation
import Testing
@testable import MusicSample

/// The player, playing silent files on this Mac through mpv, with made-up links.
@MainActor @Suite(.serialized) struct PlaybackTests {
    /// Hands out links: a real file, a dead one, or an error, and counts the asks.
    actor Links {
        enum Answer { case works, dead, fails(StreamResolver.Failure) }
        private var answers: [String: [Answer]]
        private(set) var asked: [String] = []
        let file: URL

        init(_ answers: [String: [Answer]], file: URL) { (self.answers, self.file) = (answers, file) }

        /// The next answer for a song; the last one repeats. Songs not listed work.
        func next(_ id: String) throws -> StreamResolver.Streams {
            asked.append(id)
            var left = answers[id] ?? [.works]
            let answer = left.count > 1 ? left.removeFirst() : left[0]
            answers[id] = left
            switch answer {
            case .works: return .init(audio: file, video: nil, resolvedAt: .now, availableAt: .distantPast)
            case .dead: return .init(audio: URL(fileURLWithPath: "/nonexistent/\(id).wav"), video: nil,
                                     resolvedAt: .now, availableAt: .distantPast)
            case .fails(let error): throw error
            }
        }
    }

    /// A silent WAV of `seconds`, at the rate songs have: the EQ bands do not fit in less.
    private static func silence(_ seconds: Int) throws -> URL {
        let rate = 48000, bytes = rate * seconds * 2
        var wav = Data()
        func add<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        wav += Data("RIFF".utf8); add(UInt32(36 + bytes)); wav += Data("WAVEfmt ".utf8)
        add(UInt32(16)); add(UInt16(1)); add(UInt16(1)); add(UInt32(rate)); add(UInt32(rate * 2)); add(UInt16(2)); add(UInt16(16))
        wav += Data("data".utf8); add(UInt32(bytes)); wav += Data(count: bytes)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tide-\(UUID().uuidString).wav")
        try wav.write(to: url)
        return url
    }

    private let songs = ["a", "b", "c", "d", "e"].map {
        Song(id: $0, title: "Song \($0)", artist: "Artist", album: "", duration: 60)
    }

    private func setUp(_ answers: [String: [Links.Answer]], seconds: Int = 60) throws -> (Player, Links) {
        MpvEngine.audioOutput = "null"
        let links = Links(answers, file: try Self.silence(seconds))
        let player = Player(resolver: StreamResolver { id, _, _, _ in try await links.next(id) }, isLive: false)
        player.shuffle = false
        player.repeatMode = .off
        player.autoplay = false
        player.transitions = .off
        return (player, links)
    }

    private func wait(_ seconds: Double = 8, until done: () -> Bool) async {
        for _ in 0..<Int(seconds * 20) where !done() { try? await Task.sleep(for: .milliseconds(50)) }
    }

    @Test func deadLinkIsReplacedOnce() async throws {
        let (player, links) = try setUp(["a": [.dead, .works]])
        player.play(songs[0], in: songs)
        await wait { player.position > 0.3 }
        #expect(player.current?.id == "a" && player.isPlaying && player.position > 0.3)
        #expect(player.lastError == nil)
        #expect(await links.asked.filter { $0 == "a" }.count == 2)
    }

    @Test func songThatNeverPlaysIsSkipped() async throws {
        let (player, _) = try setUp(["a": [.fails(.ytdlp("Video unavailable"))]])
        var notices: [String] = []
        player.notice = { notices.append($0) }
        player.play(songs[0], in: songs)
        await wait { player.current?.id == "b" && player.position > 0.3 }
        #expect(player.current?.id == "b" && player.isPlaying && player.position > 0.3)
        #expect(notices == ["Skipped Song a: it wouldn't play"])
    }

    @Test func threeFailuresStopAtTheFirst() async throws {
        let (player, _) = try setUp(["a": [.dead], "b": [.dead], "c": [.dead]])
        player.play(songs[0], in: songs)
        await wait { player.lastError != nil }
        #expect(player.lastError != nil && !player.isPlaying && !player.isLoading)
        #expect(player.current?.id == "a")
    }

    @Test func botCheckStopsWithoutAskingAgain() async throws {
        let (player, links) = try setUp(["a": [.fails(.ytdlp("Sign in to confirm you're not a bot"))]])
        player.play(songs[0], in: songs)
        await wait { player.lastError != nil }
        #expect(player.current?.id == "a" && !player.isPlaying)
        #expect(await links.asked == ["a"])
    }

    @Test func playAfterAnErrorGetsANewLink() async throws {
        let (player, _) = try setUp(["a": [.dead, .dead, .works]])
        player.play(songs[0], in: [songs[0]])
        await wait { player.lastError != nil }
        #expect(player.lastError != nil)
        player.toggle()
        await wait { player.position > 0.3 }
        #expect(player.isPlaying && player.lastError == nil && player.position > 0.3)
    }

    @Test func musicCarriesOnWhenTheInternetIsBack() async throws {
        let (player, _) = try setUp(["a": [.dead, .works]])
        player.networkChanged(online: false)
        player.play(songs[0], in: songs)
        await wait { player.lastError != nil }
        #expect(!player.isPlaying && player.current?.id == "a")
        player.networkChanged(online: true)
        await wait { player.position > 0.3 }
        #expect(player.isPlaying && player.current?.id == "a" && player.position > 0.3)
    }

    @Test func songCutShortIsNotTakenForItsEnd() async throws {
        let (player, links) = try setUp([:], seconds: 2)
        player.play(songs[0], in: songs)
        await wait { player.position > 0.3 }
        // What YouTube said the song's length is, against a file that stops at 2 s.
        player.duration = 60
        for _ in 0..<100 where await links.asked.filter({ $0 == "a" }).count < 2 { try await Task.sleep(for: .milliseconds(50)) }
        // The same song again with a new link, not the next one.
        #expect(await links.asked.filter { $0 == "a" }.count == 2)
    }

    @Test func finishedSongGoesToTheNext() async throws {
        let (player, _) = try setUp([:], seconds: 2)
        player.play(songs[0], in: songs)
        await wait { player.current?.id == "b" }
        #expect(player.current?.id == "b" && player.isPlaying && player.lastError == nil)
    }

    @Test func playWorksAgainAfterTheQueueEnds() async throws {
        let (player, _) = try setUp([:], seconds: 2)
        player.play(songs[0], in: [songs[0]])
        await wait { player.position > 0.3 }
        await wait { !player.isPlaying }
        #expect(!player.isPlaying && player.position == 0)
        player.toggle()
        await wait { player.position > 0.3 }
        #expect(player.isPlaying && player.position > 0.3)
    }

    @Test func pauseFadesThenStops() async throws {
        let (player, _) = try setUp([:])
        player.play(songs[0], in: [songs[0]])
        await wait { player.position > 0.3 }
        player.toggle()
        #expect(!player.isPlaying)
        try await Task.sleep(for: .milliseconds(500))
        let stopped = player.position
        try await Task.sleep(for: .milliseconds(700))
        #expect(player.position == stopped && !player.isPlaying)
        // Play again before the fade is over: it must not pause after all.
        player.toggle()
        player.toggle()
        player.toggle()
        await wait { player.position > stopped + 1 }
        #expect(player.isPlaying && player.position > stopped + 1)
    }

    @Test func previousFadesBackToTheStart() async throws {
        let (player, _) = try setUp([:])
        player.play(songs[0], in: [songs[0]])
        await wait { player.position > 0.3 }
        player.seek(20)
        await wait { player.position > 20.3 }
        player.previous()
        await wait { player.position < 5 }
        #expect(player.current?.id == "a" && player.isPlaying && player.position < 5)
    }

    @Test func previousTwiceGoesToTheSongBefore() async throws {
        let (player, _) = try setUp([:])
        player.play(songs[1], in: songs)
        await wait { player.position > 0.3 }
        player.seek(20)
        await wait { player.position > 20.3 }
        player.previous()
        player.previous()
        await wait { player.current?.id == "a" && player.position > 0.3 }
        #expect(player.current?.id == "a" && player.isPlaying && player.position < 5)
    }

    @Test func pausingDuringPreviousStillRewinds() async throws {
        let (player, _) = try setUp([:])
        player.play(songs[0], in: [songs[0]])
        await wait { player.position > 0.3 }
        player.seek(20)
        await wait { player.position > 20.3 }
        player.previous()
        player.toggle()
        try await Task.sleep(for: .milliseconds(600))
        #expect(!player.isPlaying && player.position < 2)
    }

    @Test func skippingFadesIntoTheNextSong() async throws {
        let (player, _) = try setUp([:])
        player.play(songs[0], in: songs)
        await wait { player.position > 0.3 }
        player.next()
        player.next()
        await wait { player.current?.id == "c" && !player.isLoading && player.position > 0.6 }
        #expect(player.current?.id == "c" && player.isPlaying && player.position > 0.6)
    }

    @Test func queueKeepsItsOrder() async throws {
        let (player, _) = try setUp([:])
        player.transitions = .auto
        player.play(songs[0], in: songs)
        await wait { player.position > 0.3 }
        #expect(player.queue.map(\.id) == ["a", "b", "c", "d", "e"])
        player.playNext([songs[4]])
        #expect(player.upNext.map(\.id) == ["e", "b", "c", "d", "e"])
        player.moveUpNext(from: [1], to: 4)
        #expect(player.upNext.map(\.id) == ["e", "c", "d", "b", "e"])
        player.removeUpNext(at: [0])
        #expect(player.upNext.map(\.id) == ["c", "d", "b", "e"])
    }

    @Test func turningShuffleOffRestoresTheOrder() async throws {
        let (player, _) = try setUp([:])
        player.play(songs[1], in: songs)
        player.shuffle = true
        #expect(player.current?.id == "b" && Set(player.upNext.map(\.id)) == ["c", "d", "e"])
        player.shuffle = false
        #expect(player.queue.map(\.id) == ["a", "b", "c", "d", "e"])
    }
}

struct ResolverTests {
    private func resolver(_ count: Counter) -> StreamResolver {
        StreamResolver { _, _, _, _ in
            await count.add()
            return .init(audio: URL(fileURLWithPath: "/x"), video: nil, resolvedAt: .now, availableAt: .distantPast)
        }
    }

    actor Counter {
        private(set) var value = 0
        func add() { value += 1 }
    }

    @Test func linksAreKeptUntilForgotten() async throws {
        let count = Counter(), r = resolver(count)
        _ = try await r.resolve("a", video: false)
        _ = try await r.resolve("a", video: false)
        #expect(await count.value == 1)
        await r.forget("a")
        _ = try await r.resolve("a", video: false)
        #expect(await count.value == 2)
    }

    @Test func tempoLookupsStayInTheBudget() async throws {
        let count = Counter(), r = resolver(count)
        let work = Task { for i in 0..<20 { _ = try await r.resolveInBackground("s\(i)") } }
        try await Task.sleep(for: .seconds(1))
        #expect(await count.value == 8)
        work.cancel()
    }
}

struct TransitionModeTests {
    private func mode(_ values: [String: Any]) -> TransitionMode {
        let name = "tide-tests-\(UUID().uuidString)", d = UserDefaults(suiteName: name)!
        defer { d.removePersistentDomain(forName: name) }
        values.forEach { d.set($1, forKey: $0) }
        return .saved(in: d)
    }

    @Test func oldSwitchesBecomeOneChoice() {
        #expect(mode([:]) == .gapless)
        #expect(mode(["smartTransitions": true, "crossfade": 4.0]) == .auto)
        #expect(mode(["crossfade": 4.0]) == .crossfade)
        #expect(mode(["gapless": false]) == .off)
        #expect(mode(["smartTransitions": true, "transitions": "Off"]) == .off)
    }

    @Test func outdatedToolsAreReadFromHomebrew() {
        #expect(ToolStore.parse("deno\nyt-dlp\n") == ["yt-dlp", "deno"])
        #expect(ToolStore.parse("") == [])
    }
}
