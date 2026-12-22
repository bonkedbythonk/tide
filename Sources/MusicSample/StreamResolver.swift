import Foundation

/// Turns a videoId into playable stream URLs with yt-dlp. Results are kept for
/// a few hours (YouTube's links stay valid for about six), and upcoming tracks
/// are resolved ahead of time so pressing play or skipping doesn't wait on yt-dlp.
actor StreamResolver {
    struct Streams {
        let audio: URL
        let video: URL?
        let resolvedAt: Date
        /// YouTube's links answer 403 until a few seconds after they're issued
        /// (yt-dlp: "Sleeping 6.00 seconds as required by the site").
        let availableAt: Date
        /// How far YouTube Music turns this track down (dB, 0 or negative).
        var gainDb: Double = 0
    }

    enum Failure: LocalizedError {
        case missingTool
        case ytdlp(String)
        case timedOut
        case busy

        var errorDescription: String? {
            switch self {
            case .missingTool: "yt-dlp not found. Install it with: brew install yt-dlp"
            case .ytdlp(let message): message
            case .timedOut: "YouTube took too long to answer"
            case .busy: "Waiting before asking YouTube for more songs"
            }
        }

        /// Another try, or another song, would fail the same way.
        var isFinal: Bool {
            switch self {
            case .missingTool: true
            case .ytdlp(let message): Self.isBotCheck(message)
            case .timedOut, .busy: false
            }
        }

        static func isBotCheck(_ message: String) -> Bool {
            message.contains("not a bot") || message.contains("Error 429") || message.contains("Too Many Requests")
        }
    }

    typealias Fetch = @Sendable (_ videoId: String, _ video: Bool, _ maxHeight: Int, _ aac: Bool) async throws -> Streams
    /// Gets fresh links; tests put their own in.
    private let fetch: Fetch

    init(fetch: @escaping Fetch = StreamResolver.fetchFromYouTube) { self.fetch = fetch }

    static let fetchFromYouTube: Fetch = { videoId, video, maxHeight, aac in
        async let gain = loudnessGain(videoId)
        var streams = try await run(videoId, video: video, maxHeight: maxHeight, client: nil, aac: aac)
        streams.gainDb = await gain
        return streams
    }

    private var cache: [String: Streams] = [:]
    private var inFlight: [String: Task<Streams, Error>] = [:]

    /// Your sign-in for yt-dlp (see YTClient.writeCookieFile); nil when signed out.
    nonisolated(unsafe) static var cookieFile: URL?

    private static let searchPath = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]

    private static let executable: URL? = searchPath
        .map { URL(fileURLWithPath: $0).appendingPathComponent("yt-dlp") }
        .first { FileManager.default.isExecutableFile(atPath: $0.path) }

    /// `aac`: formats AVPlayer on Apple TV plays: m4a audio instead of mpv's usual Opus,
    /// and H.264 video instead of VP9 or AV1.
    func resolve(_ videoId: String, video: Bool, maxHeight: Int = 1080, aac: Bool = false) async throws -> Streams {
        let key = videoId + (video ? "#v\(maxHeight)" : "#a") + (aac ? "tv" : "")
        if let hit = cache[key], hit.resolvedAt.timeIntervalSinceNow > -4 * 3600 { return hit }
        if let running = inFlight[key] { return try await running.value }
        recentRequests.append(.now)
        let task = Task { [fetch] in try await fetch(videoId, video, maxHeight, aac) }
        inFlight[key] = task
        defer { inFlight[key] = nil }
        do {
            let streams = try await task.value
            cache[key] = streams
            return streams
        } catch {
            noteFailure(error)
            throw error
        }
    }

    /// Drops a song's links after one of them failed, so the next try gets new ones.
    func forget(_ videoId: String) {
        for key in cache.keys where key.hasPrefix(videoId + "#") { cache[key] = nil }
    }

    /// A song's audio for listening to its tempo: waits its turn in the background
    /// budget, and gives up while YouTube is asking "are you a bot".
    func resolveInBackground(_ videoId: String) async throws -> Streams {
        if let hit = cache[videoId + "#a"], hit.resolvedAt.timeIntervalSinceNow > -4 * 3600 { return hit }
        while !backgroundAllowed {
            if Date() < backOffUntil { throw Failure.busy }
            try await Task.sleep(for: .seconds(Self.backgroundSpacing))
        }
        return try await resolve(videoId, video: false)
    }

    private var prefetchQueue: [(id: String, video: Bool, maxHeight: Int)] = []
    private var prefetchesRunning = 0

    // Staying under YouTube's radar: it starts asking "are you a bot" when one place
    // sends too many requests. Background resolving keeps to a budget and backs off;
    // songs you actually play are never held back.
    private var recentRequests: [Date] = []
    private var backOffUntil = Date.distantPast
    private static let backgroundPerMinute = 8
    private static let backgroundSpacing: TimeInterval = 2
    private static let backOff: TimeInterval = 15 * 60

    private var backgroundAllowed: Bool {
        recentRequests.removeAll { $0.timeIntervalSinceNow < -60 }
        return Date() > backOffUntil && recentRequests.count < Self.backgroundPerMinute
    }

    private func noteFailure(_ error: Error) {
        if Failure.isBotCheck(error.localizedDescription) {
            backOffUntil = Date().addingTimeInterval(Self.backOff)
            prefetchQueue.removeAll()
        }
    }

    /// Resolves songs in the background, one at a time: YouTube starts asking "are
    /// you a bot" when too many requests come from one place. Newer requests go first.
    func prefetch(_ videoIds: [String], video: Bool, maxHeight: Int) {
        let fresh = videoIds.filter { id in
            let key = id + (video ? "#v\(maxHeight)" : "#a")
            let cached = cache[key].map { $0.resolvedAt.timeIntervalSinceNow > -4 * 3600 } ?? false
            return !cached && inFlight[key] == nil && !prefetchQueue.contains { $0.id == id && $0.video == video }
        }
        prefetchQueue.insert(contentsOf: fresh.map { ($0, video, maxHeight) }, at: 0)
        if prefetchQueue.count > 6 { prefetchQueue.removeLast(prefetchQueue.count - 6) }
        pumpPrefetch()
    }

    /// Resolves the songs next in the queue now, one after another, outside the
    /// background budget. Still holds off while YouTube is asking "are you a bot".
    func prepare(_ videoIds: [String], video: Bool, maxHeight: Int) async {
        for id in videoIds where Date() > backOffUntil {
            _ = try? await resolve(id, video: video, maxHeight: maxHeight)
        }
    }

    private func pumpPrefetch() {
        while prefetchesRunning < 1, !prefetchQueue.isEmpty, backgroundAllowed {
            let next = prefetchQueue.removeFirst()
            prefetchesRunning += 1
            Task {
                _ = try? await resolve(next.id, video: next.video, maxHeight: next.maxHeight)
                try? await Task.sleep(for: .seconds(Self.backgroundSpacing))
                prefetchFinished()
            }
        }
    }

    private func prefetchFinished() {
        prefetchesRunning -= 1
        pumpPrefetch()
    }

    /// YouTube Music plays loud masters quieter: it measures each track (LKFS) and
    /// turns it down to a target of -14, never up. The iOS client's player response
    /// carries both numbers. Any failure means 0, i.e. play as mastered.
    private static func loudnessGain(_ videoId: String) async -> Double {
        if let cached = DiskCache.load(Double.self, "gain-" + videoId) { return cached }
        let gain = await fetchLoudnessGain(videoId)
        if let gain { DiskCache.save(gain, "gain-" + videoId) }
        return gain ?? 0
    }

    private static func fetchLoudnessGain(_ videoId: String) async -> Double? {
        var request = URLRequest(url: URL(string: "https://music.youtube.com/youtubei/v1/player?prettyPrint=false")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "videoId": videoId,
            "context": ["client": ["clientName": "IOS", "clientVersion": "20.10.4", "hl": "en"]],
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let audio = (json["playerConfig"] as? [String: Any])?["audioConfig"] as? [String: Any],
              let track = (audio["trackAbsoluteLoudnessLkfs"] ?? audio["perceptualLoudnessDb"]) as? Double
        else { return nil }
        let target = audio["loudnessTargetLkfs"] as? Double ?? -14
        return min(0, target - track)
    }

    private static func run(_ videoId: String, video: Bool, maxHeight: Int, client: String?, aac: Bool = false) async throws -> Streams {
        let format = video
            ? (aac ? "bv*[vcodec^=avc1][height<=\(maxHeight)]+ba[ext=m4a]/b[ext=mp4]"
                   : "bv*[height<=\(maxHeight)]+ba/b[height<=\(maxHeight)]/b")
            : aac ? "ba[ext=m4a]" : "ba/b"
        let page = video ? "https://www.youtube.com/watch?v=" : "https://music.youtube.com/watch?v="
        if let warm = try await YTDLPWorker.shared.resolve(url: page + videoId, format: format, client: client, cookies: cookieFile?.path),
           let first = warm.urls.first {
            let availableAt = Date(timeIntervalSince1970: warm.availableAt)
            // Separate video and audio streams come back as two URLs: video, then audio.
            return warm.urls.count >= 2
                ? Streams(audio: warm.urls[1], video: first, resolvedAt: .now, availableAt: availableAt)
                : Streams(audio: first, video: video ? first : nil, resolvedAt: .now, availableAt: availableAt)
        }
        guard let executable else { throw Failure.missingTool }
        let process = Process()
        process.executableURL = executable
        process.arguments = (client.map { ["--extractor-args", "youtube:player_client=\($0)"] } ?? [])
            + (cookieFile.map { ["--cookies", $0.path] } ?? []) + [
            "--no-warnings", "--no-playlist", "-f", format,
            "--print", "%(requested_formats.0.available_at,available_at|0)s",
            "--print", "%(requested_formats.0.url,url)s",
            "--print", "%(requested_formats.1.url|)s",
            page + videoId,
        ]
        // Apps launched from Finder get a bare PATH; yt-dlp needs deno from Homebrew
        // for YouTube's JavaScript challenge.
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = searchPath.joined(separator: ":")
        process.environment = env
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err

        return try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { p in
                if p.terminationReason == .uncaughtSignal { return continuation.resume(throwing: Failure.timedOut) }
                let stdout = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                let stderr = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                let lines = stdout.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                guard p.terminationStatus == 0, lines.count >= 2, let first = URL(string: lines[1]) else {
                    let line = stderr.split(separator: "\n").last.map(String.init) ?? "yt-dlp exited with \(p.terminationStatus)"
                    continuation.resume(throwing: Failure.ytdlp(line))
                    return
                }
                let availableAt = Date(timeIntervalSince1970: Double(lines[0]) ?? 0)
                // Separate video and audio streams come back as two URLs: video, then audio.
                let second = lines.count > 2 ? URL(string: lines[2]) : nil
                let streams = second.map { Streams(audio: $0, video: first, resolvedAt: .now, availableAt: availableAt) }
                    ?? Streams(audio: first, video: video ? first : nil, resolvedAt: .now, availableAt: availableAt)
                continuation.resume(returning: streams)
            }
            do {
                try process.run()
                DispatchQueue.global().asyncAfter(deadline: .now() + 30) {
                    if process.isRunning { process.terminate() }
                }
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}
