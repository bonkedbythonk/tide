import Foundation
import Observation

/// Plays just the mix between two songs, on engines of its own, so the queue and
/// the playing song stay where they are. It follows `TransitionPlan.mix(at:)`.
@MainActor @Observable final class TransitionPreview {
    static let shared = TransitionPreview()

    enum State: Equatable { case idle, loading, playing }
    private(set) var state = State.idle
    /// The pair being played.
    private(set) var pair = ""
    /// Where it is, in seconds since the mix began (the outgoing song's own time).
    private(set) var time = 0.0
    /// Why the last preview couldn't play, for the panel to show.
    private(set) var problem: String?

    @ObservationIgnored private lazy var engines = [MpvEngine(), MpvEngine()]
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var resume: Player?

    /// Seconds of each song heard alone, before and after the mix.
    private static let lead = 4.0

    func play(_ plan: TransitionPlan, from: Song, to: Song, player: Player) {
        stop()
        problem = nil
        if player.isPlaying {
            player.toggle()
            resume = player
        }
        pair = from.id + to.id
        TransitionStore.log.info("preview: start \(from.title) > \(to.title)")
        state = .loading
        time = -Self.lead
        task = Task { [weak self] in
            await self?.run(plan, from: from, to: to, player: player)
            if !Task.isCancelled { self?.stop() }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        if state != .idle {
            engines.forEach { $0.stop(); $0.resetTransition() }
        }
        state = .idle
        TransitionStore.log.info("preview: stop, resume \(self.resume != nil), playing \(self.resume?.isPlaying ?? false)")
        if let resume, !resume.isPlaying { resume.toggle() }
        resume = nil
    }

    private func run(_ plan: TransitionPlan, from: Song, to: Song, player: Player) async {
        guard let a = try? await player.resolver.resolve(from.id, video: false),
              let b = try? await player.resolver.resolve(to.id, video: false) else {
            TransitionStore.log.error("preview: resolve failed")
            problem = "Couldn't get the songs"
            return
        }
        let wait = max(a.availableAt, b.availableAt).timeIntervalSinceNow + 0.2
        try? await Task.sleep(for: .seconds(max(0, wait)))
        if Task.isCancelled { return }

        let old = engines[0], new = engines[1]
        let rate = plan.matched ? 1 / plan.speed : 1
        var loaded = [false, false]
        for (i, (engine, stream, start)) in [(old, a, plan.outAt - Self.lead), (new, b, plan.inAt)].enumerated() {
            engine.onFileLoaded = { loaded[i] = true }
            engine.onError = { TransitionStore.log.error("preview: mpv \($0, privacy: .public)") }
            engine.preset = player.eq.filter
            _ = engine.trySet("ao-volume", "0")
            engine.set("volume", String(format: "%.1f", player.volume * player.volume * 100))
            engine.set("speed", String(format: "%.4f", i == 0 ? rate : plan.matched ? plan.incomingSpeed : 1))
            engine.load(audio: stream.audio, video: nil, start: max(0, start), paused: true,
                        gainDb: player.matchLoudness ? stream.gainDb : 0)
        }
        for _ in 0..<400 where !(loaded[0] && loaded[1]) {
            try? await Task.sleep(for: .milliseconds(50))
            if Task.isCancelled { return }
        }
        guard loaded[0], loaded[1] else {
            TransitionStore.log.error("preview: load failed \(loaded)")
            problem = "The songs didn't load"
            return
        }

        old.set("pause", "no")
        TransitionStore.log.info("preview: playing")
        state = .playing
        var started = false
        let end = plan.fade + max(plan.ringOut, 0.3) + Self.lead
        // A clock takes over where the old song's own position stops, at its end.
        var last = (time: -Self.lead, at: Date())
        while time < end, !Task.isCancelled {
            if let position = old.double("time-pos") {
                last = (position - plan.outAt, Date())
                time = last.time
            } else {
                time = last.time + Date().timeIntervalSince(last.at) * rate
            }
            // Early by what mpv takes to start, as in real playback.
            if !started, time >= -player.startLead * rate {
                new.set("pause", "no")
                started = true
            }
            apply(plan.mix(at: time, outgoing: true), to: old)
            apply(plan.mix(at: time, outgoing: false), to: new)
            // Finer around the new song's start, so it lands on the beat.
            try? await Task.sleep(for: .milliseconds(!started && time > -0.3 ? 3 : 30))
        }
    }

    private func apply(_ mix: TransitionPlan.Mix, to engine: MpvEngine) {
        _ = engine.trySet("ao-volume", String(format: "%.1f", mix.volume * 100))
        engine.setBass(-24 * (1 - mix.bass))
        engine.setFilter(mix.filter)
    }
}
