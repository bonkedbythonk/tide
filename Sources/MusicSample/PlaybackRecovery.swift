import Foundation
import os

/// Where Tide keeps its files. The dev build (Tide Dev) has a folder of its own, so
/// trying a change never touches the queue, caches or sign-in of the Tide you listen with.
enum AppFiles {
    static let folder = Bundle.main.bundleIdentifier == "local.music-sample.dev" ? "MusicApp-dev" : "MusicApp"
}

/// What to do when a song won't play: ask for a fresh link once, then move on to the
/// next song, and stop once three songs in a row have failed.
struct PlaybackRecovery {
    enum Step { case retry, skip, stop }

    private var retried = false
    private var failedSongs = 0
    /// The first song that failed, to come back to when nothing after it plays either.
    private(set) var first: (index: Int, id: String)?

    mutating func failed(index: Int, id: String) -> Step {
        if first == nil { first = (index, id) }
        guard retried else {
            retried = true
            return .retry
        }
        retried = false
        failedSongs += 1
        return failedSongs >= 3 ? .stop : .skip
    }
}

/// Playback failures, one line each, so "it stopped last night" can be looked up.
/// In the cache folder, which signing out empties.
enum PlaybackLog {
    static let url = DiskCache.directory.appendingPathComponent("playback.log")
    private static let log = Logger(subsystem: "local.music-sample", category: "playback")
    private static let queue = DispatchQueue(label: "playback log", qos: .utility)

    static func write(_ line: String) {
        log.error("\(line, privacy: .public)")
        let entry = Data("\(Date().formatted(.iso8601)) \(line)\n".utf8)
        queue.async {
            var data = (try? Data(contentsOf: url)) ?? Data()
            if data.count > 200_000 { data = data.suffix(100_000) }
            try? (data + entry).write(to: url, options: .atomic)
        }
    }
}

/// Whether Homebrew has a newer yt-dlp (or deno, which it needs): an old one is the
/// usual reason songs stop playing.
@MainActor @Observable final class ToolUpdates {
    private(set) var outdated: [String] = []
    var command: String { "brew upgrade " + outdated.joined(separator: " ") }

    func check() async {
        outdated = await Task.detached(priority: .utility) { Self.ask() }.value
    }

    nonisolated private static func ask() -> [String] {
        let brew = URL(fileURLWithPath: "/opt/homebrew/bin/brew")
        guard FileManager.default.isExecutableFile(atPath: brew.path) else { return [] }
        let process = Process()
        process.executableURL = brew
        process.arguments = ["outdated", "--quiet", "yt-dlp", "deno"]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return [] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return parse(String(decoding: data, as: UTF8.self))
    }

    nonisolated static func parse(_ output: String) -> [String] {
        let lines = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        return ["yt-dlp", "deno"].filter(lines.contains)
    }
}
