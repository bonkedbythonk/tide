import Foundation
import os

/// Fetches and caches the analyses smart transitions plan from: the last 75 s of
/// the playing song and the first 75 s of the next, each listened to once and kept
/// on disk by video id.
enum TransitionStore {
    static let log = Logger(subsystem: "local.music-sample", category: "transitions")
    private static let clip: TimeInterval = 75

    /// A plan and what was heard of both songs to make it.
    struct Detail {
        let plan: TransitionPlan
        let tail: BeatAnalysis
        let head: BeatAnalysis
    }

    /// - Parameter audioURL: the song's audio link and when it starts answering.
    static func plan(from a: Song, length: TimeInterval, to b: Song, fallbackFade: TimeInterval,
                     audioURL: @escaping (String) async -> (URL, Date)?) async -> TransitionPlan? {
        await detail(from: a, length: length, to: b, fallbackFade: fallbackFade, audioURL: audioURL)?.plan
    }

    static func detail(from a: Song, length: TimeInterval, to b: Song, fallbackFade: TimeInterval,
                       audioURL: @escaping (String) async -> (URL, Date)?) async -> Detail? {
        async let tail = analysis(a.id, tail: true, length: length, audioURL: audioURL)
        async let head = analysis(b.id, tail: false, length: 0, audioURL: audioURL)
        async let kindA = SongKinds.kind(of: a)
        async let kindB = SongKinds.kind(of: b)
        guard let tail = await tail, let head = await head else { return nil }
        let kinds = (outgoing: await kindA, incoming: await kindB)
        if kinds != (.regular, .regular) {
            log.info("\(a.id, privacy: .public)>\(b.id, privacy: .public): kinds \(kinds.outgoing.rawValue, privacy: .public) > \(kinds.incoming.rawValue, privacy: .public)")
        }
        var plan = TransitionPlanner.plan(tail: tail, length: length, head: head, fallbackFade: fallbackFade, kinds: kinds)
        plan.fromBPM = tail.bpm
        plan.toBPM = head.bpm
        return Detail(plan: plan, tail: tail, head: head)
    }

    /// A song's tempo as its intro has it (kept for planning its mix later). Nil when
    /// it has no steady beat or can't be listened to.
    static func tempo(of id: String, audioURL: (String) async -> (URL, Date)?) async -> Double? {
        guard let head = await analysis(id, tail: false, length: 0, audioURL: audioURL), head.isSteady else { return nil }
        return head.bpm
    }

    private static func analysis(_ id: String, tail: Bool, length: TimeInterval,
                                 audioURL: (String) async -> (URL, Date)?) async -> BeatAnalysis? {
        let name = "beats75c-\(id)-\(tail ? "tail" : "head")"
        if let cached = DiskCache.load(BeatAnalysis.self, name) { return cached }
        guard AudioClip.ffmpeg != nil, let (url, availableAt) = await audioURL(id) else { return nil }
        let wait = availableAt.timeIntervalSinceNow
        if wait > 0 { try? await Task.sleep(for: .seconds(wait + 0.2)) }
        let start = tail ? max(0, length - clip) : 0
        guard let samples = await AudioClip.decode(url, from: start, seconds: clip),
              var result = BeatTracker.analyze(samples, start: start) else { return nil }
        // Only the outgoing song's voice matters: the mix waits for it to finish.
        if tail { result.voiceEnd = VoiceDetector.lastVoice(samples, sampleRate: BeatTracker.sampleRate, start: start) }
        if tail { log.info("\(id, privacy: .public): voice ends at \(result.voiceEnd ?? -1, format: .fixed(precision: 1))") }
        DiskCache.save(result, name)
        return result
    }
}
