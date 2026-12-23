import Accelerate
import AVFoundation
import Foundation
import SoundAnalysis

// Smart crossfades: the end of the playing song and the start of the next are
// listened to (beats and loudness) and the crossfade is planned from that: quiet
// tails and intros are skipped, the fade lasts a number of beats, and both songs
// meet on a beat. When both beats are steady over the overlap and the tempos are
// within 10%, the plan is a beat-matched mix: both songs play at one tempo for 2 to
// 16 bars, downbeat on downbeat, and the bass swaps halfway. Classic beat tracking (onset envelope, autocorrelation tempo,
// dynamic-programming beats); a trained model can replace `BeatTracker` later.
// Nothing here depends on the rest of the app, so it can be tested on its own.

/// Beats and loudness of a stretch of audio. Times are in the song's own seconds.
struct BeatAnalysis: Codable {
    var start: TimeInterval
    var duration: TimeInterval
    var bpm: Double
    /// How steady the beat is, 0...1: the tempo of each part of the stretch measured
    /// on its own, against the whole. Near 1 for a drum machine, low for rubato piano.
    var confidence: Double
    var beats: [TimeInterval]
    /// Loudness in dB, one value every `loudnessStep` seconds from `start`.
    var loudness: [Float]
    var loudnessStep: TimeInterval
    /// Onset strength on the same steps, for timing a part of the stretch on its own.
    var onset: [Float]
    /// Energy below 150 Hz in dB on the same steps: kick and bass, for finding drops.
    var bass: [Float]
    /// Where the last singing, rapping or speech ends (own time), if any is heard.
    var voiceEnd: TimeInterval?
}

enum BeatTracker {
    static let sampleRate = 11025.0
    private static let frame = 1024
    private static let hop = 256

    static func analyze(_ samples: [Float], start: TimeInterval) -> BeatAnalysis? {
        guard samples.count > frame * 8 else { return nil }
        let fps = sampleRate / Double(hop)
        let (onset, loudness, bass) = envelopes(samples)
        // Tracked in 80-160: at half time the beats are far apart and the tracker's
        // picks wander tens of milliseconds, too loose to line two songs up.
        let bpm = foldTempo(tempo(onset, fps: fps))
        let confidence = steadiness(onset, fps: fps, bpm: bpm)
        let beats = track(onset, fps: fps, bpm: bpm).map { start + Double($0) / fps }
        return BeatAnalysis(start: start, duration: Double(samples.count) / sampleRate, bpm: bpm,
                            confidence: confidence, beats: beats, loudness: loudness, loudnessStep: 1 / fps,
                            onset: onset, bass: bass)
    }

    /// Spectral flux of the log spectrum (how much new sound starts in each frame),
    /// and the loudness of each frame.
    private static func envelopes(_ x: [Float]) -> (onset: [Float], loudness: [Float], bass: [Float]) {
        let log2n = vDSP_Length(log2(Double(frame)))
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return ([], [], []) }
        defer { vDSP_destroy_fftsetup(setup) }
        let half = frame / 2
        var window = [Float](repeating: 0, count: frame)
        vDSP_hann_window(&window, vDSP_Length(frame), Int32(vDSP_HANN_NORM))
        var previous = [Float](repeating: 0, count: half)
        var onset: [Float] = []
        var loudness: [Float] = []
        var bass: [Float] = []
        let bassBins = Int(150 / (sampleRate / Double(frame)))
        var buffer = [Float](repeating: 0, count: frame)
        var real = [Float](repeating: 0, count: half)
        var imag = [Float](repeating: 0, count: half)
        var mags = [Float](repeating: 0, count: half)
        var position = 0
        while position + frame <= x.count {
            x.withUnsafeBufferPointer { src in
                vDSP_vmul(src.baseAddress! + position, 1, window, 1, &buffer, 1, vDSP_Length(frame))
            }
            var rms: Float = 0
            x.withUnsafeBufferPointer { src in vDSP_rmsqv(src.baseAddress! + position, 1, &rms, vDSP_Length(frame)) }
            loudness.append(20 * log10(rms + 1e-9))
            real.withUnsafeMutableBufferPointer { re in
                imag.withUnsafeMutableBufferPointer { im in
                    var split = DSPSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
                    buffer.withUnsafeBufferPointer { b in
                        b.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(half))
                        }
                    }
                    vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                    vDSP_zvabs(&split, 1, &mags, 1, vDSP_Length(half))
                }
            }
            mags[0] = 0  // DC and Nyquist share this slot; neither says anything about beats
            var low: Float = 0
            for k in 1...bassBins { low += mags[k] * mags[k] }
            bass.append(10 * log10(low + 1e-9))
            var flux: Float = 0
            for k in 1..<half {
                let level = log1p(100 * mags[k])
                flux += max(0, level - previous[k])
                previous[k] = level
            }
            onset.append(flux)
            position += hop
        }
        if !onset.isEmpty { onset[0] = 0 }
        // Take away the slow trend so only the hits stand out, then scale to unit spread.
        let span = 16
        var detrended = onset
        for i in onset.indices {
            let lo = max(0, i - span), hi = min(onset.count, i + span + 1)
            let mean = onset[lo..<hi].reduce(0, +) / Float(hi - lo)
            detrended[i] = max(0, onset[i] - mean)
        }
        var mean: Float = 0, sd: Float = 0
        vDSP_normalize(detrended, 1, nil, 1, &mean, &sd, vDSP_Length(detrended.count))
        if sd > 0 { detrended = detrended.map { $0 / sd } }
        return (detrended, loudness, bass)
    }

    /// Three overlapping halves of the stretch, each timed on its own. The worst
    /// disagreement with the whole (octaves and 3:2 triplet harmonics folded away) sets the score.
    private static func steadiness(_ env: [Float], fps: Double, bpm: Double) -> Double {
        let half = env.count / 2
        var worst = 0.0
        for part in 0..<3 {
            let from = part * half / 2
            let sub = Array(env[from..<min(env.count, from + half)])
            let t = tempo(sub, fps: fps)
            // Test 1:1, half-time, double-time, and 3:2 / 2:3 triplet/dotted harmonics:
            var minDiff = Double.infinity
            for factor in [0.5, 1.0, 2.0, 1.5, 2.0 / 3.0] {
                let ratio = t / (bpm * factor)
                minDiff = min(minDiff, abs(ratio - 1.0))
            }
            worst = max(worst, minDiff)
        }
        return max(0, 1 - worst * 10)
    }

    /// Strongest repetition in the onsets between 60 and 200 BPM, leaning toward
    /// 120 like listeners do.
    static func tempo(_ env: [Float], fps: Double) -> Double {
        let minLag = Int(fps * 60 / 200), maxLag = Int(fps * 60 / 60)
        guard env.count > maxLag * 2 else { return 120 }
        var energy: Float = 0
        vDSP_dotpr(env, 1, env, 1, &energy, vDSP_Length(env.count))
        guard energy > 0 else { return 120 }
        var corr = [Double](repeating: 0, count: maxLag + 2)
        for lag in minLag...(maxLag + 1) {
            var c: Float = 0
            env.withUnsafeBufferPointer { e in
                vDSP_dotpr(e.baseAddress!, 1, e.baseAddress! + lag, 1, &c, vDSP_Length(env.count - lag))
            }
            corr[lag] = Double(c / energy)
        }
        var best = minLag, bestScore = -Double.infinity
        for lag in minLag...maxLag {
            let bpm = 60 * fps / Double(lag)
            let prior = exp(-0.5 * pow(log2(bpm / 120), 2))
            let score = corr[lag] * prior
            if score > bestScore { bestScore = score; best = lag }
        }
        // Parabolic interpolation for a tempo between whole lags.
        var lag = Double(best)
        if best > minLag, best < maxLag {
            let a = corr[best - 1], b = corr[best], c = corr[best + 1]
            let d = a - 2 * b + c
            if d < 0 { lag += 0.5 * (a - c) / d }
        }
        return 60 * fps / lag
    }

    /// Beat positions (frame indices): the path through the onsets that lands on
    /// strong hits while keeping close to the tempo (Ellis, 2007).
    private static func track(_ env: [Float], fps: Double, bpm: Double) -> [Int] {
        let period = fps * 60 / bpm
        let tightness = 100.0
        var score = [Double](repeating: 0, count: env.count)
        var back = [Int](repeating: -1, count: env.count)
        let lo = Int((period / 2).rounded()), hi = Int((period * 2).rounded())
        for i in env.indices {
            var bestPrev = -1, bestVal = -Double.infinity
            if i >= lo {
                for j in max(0, i - hi)...(i - lo) {
                    let v = score[j] - tightness * pow(log(Double(i - j) / period), 2)
                    if v > bestVal { bestVal = v; bestPrev = j }
                }
            }
            score[i] = Double(env[i]) + (bestPrev >= 0 ? max(0, bestVal) : 0)
            back[i] = bestPrev >= 0 && bestVal > 0 ? bestPrev : -1
        }
        // End on the best-scoring frame within the last beat, then walk back.
        let tailStart = max(0, env.count - Int(period.rounded()))
        guard var i = (tailStart..<env.count).max(by: { score[$0] < score[$1] }) else { return [] }
        var beats: [Int] = []
        while i >= 0 {
            beats.append(i)
            i = back[i]
        }
        return beats.reversed()
    }
}

/// Half and double time are the same beat for mixing: tempos folded into 80-160.
func foldTempo(_ bpm: Double) -> Double {
    guard bpm > 0 else { return 0 }
    var b = bpm
    while b < 80 { b *= 2 }
    while b >= 160 { b /= 2 }
    return b
}

/// Finds the closest octave-equivalent speed ratio between two tempos.
/// Returns (speed, diff) if within maxDiff (default 2%), or nil.
func tempoMatch(bpmA: Double, bpmB: Double, maxDiff: Double = 0.02) -> (speed: Double, diff: Double)? {
    guard bpmA > 30, bpmB > 30 else { return nil }
    var bestSpeed = 1.0
    var bestDiff = Double.infinity
    // Test 1:1, half-time (1:2), and double-time (2:1):
    for k in [0.5, 1.0, 2.0] {
        let s = bpmA / (bpmB * k)
        let diff = abs(s - 1.0)
        if diff < bestDiff {
            bestDiff = diff
            bestSpeed = s
        }
    }
    guard bestDiff <= maxDiff else { return nil }
    return (speed: bestSpeed, diff: bestDiff)
}

/// The order to play songs in so neighbouring tempos are close, starting from the
/// playing song's tempo: always the nearest one left. Songs with no usable tempo
/// (nil) go last, in the order they were.
func smoothOrder(from bpm: Double?, tempos: [Double?]) -> [Int] {
    var left = tempos.indices.filter { tempos[$0] != nil }
    var order: [Int] = []
    var last = bpm
    while !left.isEmpty {
        // Distance in octaves, half and double time counting as the same beat.
        func gap(_ i: Int) -> Double {
            guard let last, let next = tempos[i] else { return 0 }
            let d = abs(log2(next / last))
            return abs(d - d.rounded())
        }
        let pick = left.indices.min { gap(left[$0]) < gap(left[$1]) }!
        let i = left.remove(at: pick)
        order.append(i)
        last = tempos[i]
    }
    return order + tempos.indices.filter { tempos[$0] == nil }
}

/// Where the next song comes in, in both songs' own time.
/// What kind of track a song is, as far as mixing goes.
enum SongKind: String, Codable, Sendable {
    /// Drums and a beat: mixed by its beat.
    case regular
    /// No drums: a piano or acoustic cover, orchestral, a cappella, ambient. It plays
    /// to its end and the next song starts after it, with no overlap.
    case unplugged
    /// A slowed, reverb, nightcore or sped-up edit: its stretched sound misleads the
    /// beat tracking, so it's never beat-matched.
    case altered
}

struct TransitionPlan: Codable {
    /// The playing song's time at which the next one starts.
    var outAt: TimeInterval
    /// Where in the next song playback begins (past a quiet intro, on a beat).
    var inAt: TimeInterval
    var fade: TimeInterval
    /// Both songs had a beat steady enough to line up.
    var onBeat: Bool
    /// Beat-matched: the current song plays at 1 / `speed` during the overlap so its
    /// beats land on the next one's, and the bass swaps halfway. `fade` and `beat`
    /// are in the current song's own time.
    var matched = false
    var speed = 1.0
    /// The next song's speed during a beat-matched mix (1 unless the tempos are more
    /// than 2% apart); it eases back to 1 once the mix is over.
    var incomingSpeed = 1.0
    /// The current song's beat length (s), for timing the bass swap and the ease back.
    var beat: TimeInterval = 0
    /// Where the sections were found (each song's own time), when they were.
    var outro: TimeInterval?
    var drop: TimeInterval?
    /// Seconds from `outAt` when the drop lands and bass swaps. Nil for default half-way.
    var swapDelay: TimeInterval?
    /// The outgoing song still has its low end over the mix, so the next one comes in
    /// without bass and the two swap. False when it has already dropped its bass: the
    /// next song's bass then rises with its volume instead of landing all at once.
    var swapsBass = true
    /// Seconds (own time) the outgoing song keeps sounding after `fade`, fading out
    /// with its own closing ring-out under the next song, which is fully up by then.
    var ringOut: TimeInterval = 0
    /// The outgoing song thins out (a stripped-down outro) where the mix runs, so the
    /// new song can come up full underneath it. A song that stays full to its end
    /// gets a shorter mix with the new song kept down until the swap: two full
    /// arrangements layered for long crowd each other even on the beat.
    var layered = false
    /// Both songs' tempos, for showing what the mix will do.
    var fromBPM: Double?
    var toBPM: Double?

    enum Style: Equatable {
        case overlap
        case smoothCrossfade
        case cut
    }

    var style: Style {
        if fade <= 0.05 { return .cut }
        return matched ? .overlap : .smoothCrossfade
    }

    /// An Overlap keeps both songs at full volume to the middle of the mix (the bass
    /// swap), then fades the outgoing one out over the rest: a hard cut at the end was
    /// heard as the song suddenly dropping.
    static let overlapFadeStart = 0.5
    /// The incoming song eases up over this share of the mix, not at full volume at once.
    static let overlapFadeIn = 0.25

    /// The low-pass filter's cutoff (Hz) when fully closed, the far end of the sweep: the
    /// incoming song opens from it, the outgoing one ends in it. Open is out of hearing.
    static let filterClosedHz = 1200.0
    static let filterOpenHz = 40000.0
    /// How closed a blend between tempos that clash sweeps (1 is fully).
    static let blendFilter = 0.6

    /// The cutoff for a filter amount, 0 open to 1 closed, moving evenly in pitch.
    static func cutoff(_ amount: Double) -> Double {
        filterOpenHz * pow(filterClosedHz / filterOpenHz, min(1, max(0, amount)))
    }

    /// Where one song's controls sit at a moment of the mix.
    struct Mix: Equatable {
        /// 0...1 of the listener's volume.
        var volume: Double
        /// 1 is the low end as mastered, 0 cut.
        var bass: Double
        /// The low-pass filter: 0 open, 1 closed (see `cutoff`).
        var filter: Double
    }

    /// The controls `t` seconds into the mix (the outgoing song's own time), for the
    /// preview and the drawing. Mirrors what `Player.startPrepared` ramps.
    func mix(at t: Double, outgoing: Bool) -> Mix {
        var m = Mix(volume: 1, bass: 1, filter: 0)
        guard style != .cut else { return Mix(volume: (outgoing ? t < fade : t >= 0) ? 1 : 0, bass: 1, filter: 0) }
        func unit(_ x: Double) -> Double { min(1, max(0, x)) }
        let swap = swapDelay ?? fade / 2
        let length = matched ? min(0.8, max(0.25, beat * speed)) : max(0.5, min(1.5, beat * 2))
        let swapped = smoothstep(unit((t - max(0, swap - length * 0.2)) / length))
        let after = unit((t - swap) / max(0.5, fade - swap))
        if outgoing {
            let total = max(fade + ringOut, 0.3)
            switch style {
            case .smoothCrossfade: m.volume = cos(smoothstep(unit(t / total)) * .pi / 2)
            case .overlap:
                let start = fade * Self.overlapFadeStart
                m.volume = cos(smoothstep(unit((t - start) / max(0.05, fade - start))) * .pi / 2)
            case .cut: break
            }
            if onBeat, swapsBass { m.bass = 1 - swapped }
            if onBeat { m.filter = (matched ? 1 : Self.blendFilter) * after }
        } else {
            switch style {
            case .cut: m.volume = t < 0 ? 0 : 1
            case .overlap: m.volume = t < 0 ? 0 : sin(smoothstep(unit(t / max(0.05, fade * Self.overlapFadeIn))) * .pi / 2)
            case .smoothCrossfade: m.volume = sin(smoothstep(unit(t / fade)) * .pi / 2)
            }
            if onBeat, swapsBass { m.bass = swapped }
            if style == .overlap { m.filter = 1 - unit(t / max(0.5, swap)) }
        }
        return m
    }

    /// "124 > 126 BPM · 16 bars"
    var summary: String {
        var parts: [String] = []
        if let fromBPM, let toBPM { parts.append("\(Int(fromBPM.rounded())) > \(Int(toBPM.rounded())) BPM") }
        if matched, beat > 0 {
            parts.append("\(max(1, Int((fade / beat / 4).rounded()))) bars")
        } else {
            parts.append(onBeat ? "Filter blend" : "Crossfade")
        }
        return parts.joined(separator: " · ")
    }
}

extension BeatAnalysis {
    /// A track is steady if it has a clear, regular beat grid (Trance, Synthwave, Dance, Pop, Phonk).
    /// Tracks without regular beats (rubato piano covers, classical, acoustic solos) return false.
    var isSteady: Bool {
        if confidence >= 0.70 { return true }
        guard beats.count >= 20 else { return false }
        if let fit = TransitionPlanner.fit(beats), fit.jitter < 0.08 {
            return true
        }
        return false
    }

    /// Index (0...3) of the first downbeat in `beats` (Beat 1 of a 4-beat bar).
    /// Synthwave, phonk, dance and pop songs have a heavy kick and chord transient
    /// on beat 1. We test all 4 phase offsets and pick the one with maximum combined
    /// sub-150Hz bass energy and onset flux. Beats the tracker carries on into silence
    /// before or after the music don't count: their -90 dB bass would sink their phase.
    var downbeatOffset: Int {
        guard beats.count >= 8, loudnessStep > 0 else { return 0 }
        let fps = 1 / loudnessStep
        let first = TransitionPlanner.firstLoud(self) ?? -.infinity
        let last = TransitionPlanner.lastLoud(self) ?? .infinity
        var bestOffset = 0
        var bestScore = -Double.infinity
        for offset in 0..<4 {
            var sum = 0.0
            var count = 0
            var i = offset
            while i < beats.count {
                let frameIndex = Int(((beats[i] - start) * fps).rounded())
                if frameIndex >= 0 && frameIndex < bass.count, beats[i] >= first, beats[i] <= last {
                    let b = Double(bass[frameIndex])
                    let o = frameIndex < onset.count ? Double(onset[frameIndex]) : 0
                    sum += b + 2.0 * o
                    count += 1
                }
                i += 4
            }
            let avg = count > 0 ? sum / Double(count) : -Double.infinity
            if avg > bestScore {
                bestScore = avg
                bestOffset = offset
            }
        }
        return bestOffset
    }

    /// Snaps a beat index to the closest downbeat at or before `index`.
    func snapDownbeat(atOrBefore index: Int) -> Int {
        guard !beats.isEmpty else { return 0 }
        let off = downbeatOffset
        let idx = min(beats.count - 1, max(0, index))
        let rem = ((idx - off) % 4 + 4) % 4
        return max(0, idx - rem)
    }

    /// Snaps a beat index to the closest downbeat at or after `index`.
    func snapDownbeat(atOrAfter index: Int) -> Int {
        guard !beats.isEmpty else { return 0 }
        let off = downbeatOffset
        let idx = min(beats.count - 1, max(0, index))
        let rem = ((off - idx) % 4 + 4) % 4
        return min(beats.count - 1, idx + rem)
    }

    /// Index of the first downbeat at or after `time`.
    func firstDownbeat(atOrAfter time: TimeInterval) -> Int? {
        guard let i = beats.firstIndex(where: { $0 >= time - 0.02 }) else { return nil }
        return snapDownbeat(atOrAfter: i)
    }

    /// Sub-150Hz bass energy in dB at the given beat index.
    func bassEnergyAt(beat index: Int) -> Float {
        guard beats.indices.contains(index), loudnessStep > 0 else { return -100 }
        let fps = 1 / loudnessStep
        let frameIndex = Int(((beats[index] - start) * fps).rounded())
        guard frameIndex >= 0 && frameIndex < bass.count else { return -100 }
        return bass[frameIndex]
    }
}

enum TransitionPlanner {
    /// - Parameters:
    ///   - tail: the last stretch of the playing song; `length` is its full length.
    ///   - head: the first stretch of the next song.
    ///   - fallbackFade: the fade used when the beat isn't steady enough to count in.
    ///   - kinds: what kind of track each song is (unknown counts as regular).
    static func plan(tail: BeatAnalysis, length: TimeInterval, head: BeatAnalysis,
                     fallbackFade: TimeInterval,
                     kinds: (outgoing: SongKind, incoming: SongKind) = (.regular, .regular)) -> TransitionPlan {
        var plan = basePlan(tail: tail, length: length, head: head, kinds: kinds)
        if plan.matched, plan.swapsBass {
            // A new song whose bass only comes in later (a drop after a thin intro):
            // the swap waits for it, or the low end drops out between the two.
            if let entry = bassEntry(head, from: plan.inAt) {
                let rate = plan.matched ? plan.incomingSpeed * plan.speed : 1
                var at = (entry - plan.inAt) / rate
                if plan.matched, plan.beat > 0 { at = (at / plan.beat).rounded() * plan.beat }
                if at > (plan.swapDelay ?? plan.fade / 2) { plan.swapDelay = min(at, max(0, plan.fade - 0.5)) }
            }
        }
        return plan
    }

    private static func basePlan(tail: BeatAnalysis, length: TimeInterval, head: BeatAnalysis,
                                 kinds: (outgoing: SongKind, incoming: SongKind)) -> TransitionPlan {
        let unplugged = kinds.outgoing == .unplugged || kinds.incoming == .unplugged
        let altered = kinds.outgoing == .altered || kinds.incoming == .altered
        // Where the outgoing song's sound really ends: silence after it (often many
        // seconds on YouTube uploads) is skipped, decay down to -48 dB is kept.
        let endA = min(length, (lastLoud(tail) ?? length) + 0.3)
        // The next song starts on its first sound, not on the silence before it.
        let startB = max(0, (firstLoud(head) ?? 0) - 0.05)
        // Mixes are over by the time the outgoing song drops away on its own (its last
        // words and chords ring out under the new song), or the level falls into a hole.
        let mixEnd = min(endA, (bodyEnd(tail) ?? endA) + 0.5)
        if !unplugged, !altered, var mix = matchedPlan(tail: tail, head: head, endA: mixEnd, startB: startB) {
            mix.swapsBass = bassCarries(tail, from: mix.outAt, to: mix.outAt + mix.fade)
            mix.ringOut = max(0, endA - mix.outAt - mix.fade)
            return mix
        }

        let rawLastA = tail.beats.lastIndex(where: { $0 <= mixEnd }) ?? max(0, tail.beats.count - 1)
        let lastBeatA = tail.snapDownbeat(atOrBefore: rawLastA)
        let finalDownbeatA = !tail.beats.isEmpty ? tail.beats[lastBeatA] : (mixEnd - 0.5)

        if tail.isSteady && head.isSteady && !unplugged {
            // Both steady, tempos too far apart to match without audible stretching:
            // a short blend over the end of the outgoing song, 3.5-4.5 s, starting on a
            // downbeat (beats that can't line up clash, so they overlap as briefly as
            // possible). The bass swaps halfway so the two kicks are never both at full weight.
            let beatPeriod = 60.0 / tail.bpm
            let lengthBeats = min(4.5, max(3.5, 8 * beatPeriod)) / beatPeriod
            let rawStart = tail.beats.lastIndex(where: { $0 <= finalDownbeatA - lengthBeats * beatPeriod })
                ?? max(0, lastBeatA - Int(lengthBeats))
            let startIndex = tail.snapDownbeat(atOrBefore: rawStart)
            var outAt = max(tail.start + 1, tail.beats.isEmpty ? mixEnd - 12 : tail.beats[startIndex])
            // Never fade a voice out mid-line: wait for the singing to stop (on the
            // next downbeat), keeping at least 3 s for the blend.
            if let voice = tail.voiceEnd, voice > outAt {
                let after = tail.beats.firstIndex(where: { $0 >= voice }).map { tail.beats[tail.snapDownbeat(atOrAfter: $0)] } ?? voice
                outAt = max(outAt, min(after, mixEnd - 3))
                // Back onto a downbeat at or before, so the next song still comes in on the one.
                if let i = tail.beats.lastIndex(where: { $0 <= outAt + 0.02 }) {
                    outAt = max(tail.start + 1, tail.beats[tail.snapDownbeat(atOrBefore: i)])
                }
            }
            // The next song's first downbeat lands on the outgoing song's downbeat, so the
            // blend opens on the one even though the tempos then drift apart.
            // Both on their beat lines over the first 16 beats, not on single tracked beats.
            var inAt = startB
            if let first = head.firstDownbeat(atOrAfter: startB), head.beats[first] - startB < 3 {
                inAt = head.beats[first]
                if first + 16 < head.beats.count, let line = fit(Array(head.beats[first...(first + 16)])) {
                    inAt = max(0, refine(head, first: line.first, period: line.period, count: 16).first)
                }
            }
            if let i = tail.beats.firstIndex(where: { abs($0 - outAt) < 0.02 }), i + 16 < tail.beats.count,
               let line = fit(Array(tail.beats[i...(i + 16)])) {
                outAt = refine(tail, first: line.first, period: line.period, count: 16).first
            }
            let fade = max(0, mixEnd - outAt)
            return TransitionPlan(outAt: outAt, inAt: inAt, fade: fade, onBeat: true,
                                  matched: false, beat: beatPeriod, swapDelay: fade / 2,
                                  swapsBass: bassCarries(tail, from: outAt, to: outAt + fade),
                                  ringOut: max(0, endA - mixEnd))
        } else {
            // Piano covers, rubato, acoustic solos, soundtracks (no steady drum beat):
            // the piece plays untouched to the end of its sound (closing chords and room
            // reverb decay fully) and the next starts at full volume on its first sound,
            // with no overlap and no dead air.
            let outAt = max(tail.start + 1, endA)
            return TransitionPlan(outAt: outAt, inAt: startB, fade: 0, onBeat: false,
                                  matched: false)
        }
    }

    /// Largest tempo gap a beat-matched mix bends across, as far as Spotify's Auto
    /// was seen to go. Up to 2% the outgoing song bends alone; past that both songs
    /// bend half the way, so neither moves more than about 5%.
    static let maxTempoGap = 0.10

    /// A beat-matched mix, or nil when the beats aren't steady enough over the
    /// overlap or the tempos are too far apart. 2, 4, 8 or 16 bars of the next song's
    /// intro under the outgoing song's outro, downbeat on downbeat.
    private static func matchedPlan(tail: BeatAnalysis, head: BeatAnalysis,
                                    endA: TimeInterval, startB: TimeInterval) -> TransitionPlan? {
        guard tail.isSteady && head.isSteady, tail.bpm > 30, head.bpm > 30,
              abs(tail.bpm / head.bpm - 1) <= maxTempoGap + 0.01 else { return nil }
        guard let rawLast = tail.beats.lastIndex(where: { $0 <= endA }) else { return nil }
        let last = tail.snapDownbeat(atOrBefore: rawLast)
        // The next song starts on its first downbeat, which lands on one of the
        // outgoing song's downbeats: beats and bars line up from the first hit.
        guard let first = head.firstDownbeat(atOrAfter: startB), head.beats[first] - startB < 3 else { return nil }

        // The next song's drop, in beats from its first downbeat: where its bass comes in
        // (whole bars), else where it gets clearly fuller.
        let bassIn = bassEntry(head, from: head.beats[first])
            .flatMap { t in head.beats.firstIndex(where: { $0 >= t - 0.05 }) }
            .map { (($0 - first + 2) / 4) * 4 }
        let drop = bassIn.flatMap { $0 >= 8 ? $0 : nil } ?? dropAt(head, first: first).map { $0 - first }
        let outro = outroStart(tail, last: last)

        let layered = thinsOut(tail, last: last)

        // 16, 8, 4 or 2 bars, the longest that fits, the bass swapping in the middle.
        let candidates = [64, 32, 16, 8].map { (startA: last - $0, count: $0, swapBeats: $0 / 2) }

        for cand in candidates {
            guard cand.startA >= 0, cand.startA + cand.count < tail.beats.count,
                  first + cand.count < head.beats.count else { continue }

            let a = Array(tail.beats[cand.startA...(cand.startA + cand.count)])
            let b = Array(head.beats[first...(first + cand.count)])

            guard let fitA = fit(a), fitA.jitter < 0.06,
                  let fitB = fit(b), fitB.jitter < 0.06 else { continue }
            guard onHits(tail, a), onHits(head, b) else { continue }
            // Both songs' downbeats where their beat lines put them, not where the
            // tracker happened to place a single beat, then nudged onto the hits.
            let gridA = refine(tail, first: fitA.first, period: fitA.period, count: cand.count)
            let gridB = refine(head, first: fitB.first, period: fitB.period, count: cand.count)
            // Only when both songs are clearly on their beat: busy hats and off-beat bass
            // can leave the onsets nearly as strong half or a quarter beat away, and a
            // mix on the wrong phase sounds worse than a plain blend.
            guard onBeat(tail, first: gridA.first, period: gridA.period, count: cand.count),
                  onBeat(head, first: gridB.first, period: gridB.period, count: cand.count) else { continue }
            // The tempo ratio from the beat lengths over this very stretch: the overall
            // BPM is too coarse, and 0.3% off drifts 90 ms over 64 beats.
            let ratio = gridB.period / gridA.period
            guard abs(ratio - 1) <= maxTempoGap else { continue }
            let rateA = abs(ratio - 1) <= 0.02 ? 1 / ratio : 1 / ratio.squareRoot()
            let rateB = rateA * ratio

            let outAt = gridA.first
            let inAt = max(0, gridB.first)
            let fade = Double(cand.count) * gridA.period
            guard fade >= 3 && fade <= 35 else { continue }

            var plan = TransitionPlan(outAt: outAt, inAt: inAt, fade: fade, onBeat: true,
                                      matched: true, speed: 1 / rateA, incomingSpeed: rateB, beat: gridA.period,
                                      outro: outro.map { tail.beats[$0] },
                                      drop: drop.map { head.beats[first + $0] },
                                      swapDelay: Double(cand.swapBeats) * gridA.period)
            plan.layered = layered
            return plan
        }
        return nil
    }

    /// Bar-sized steps (4 beats) through a stretch, compared against the next on loudness and bass.
    private static func energy(_ a: BeatAnalysis, _ from: TimeInterval, _ to: TimeInterval) -> Float {
        let fps = 1 / a.loudnessStep
        let lo = max(0, Int((from - a.start) * fps)), hi = min(a.loudness.count, Int((to - a.start) * fps))
        guard hi > lo else { return -120 }
        var sum: Float = 0
        for i in lo..<hi { sum += (a.loudness[i] + a.bass[i]) / 2 }
        return sum / Float(hi - lo)
    }

    /// The outgoing song's outro: the latest point, counted back in 2-bar steps from its
    /// last downbeat, where the music gets clearly lighter (4 dB) for the bars after.
    static func outroStart(_ a: BeatAnalysis, last: Int) -> Int? {
        var k = last - 16
        while k >= 16 {
            let before = energy(a, a.beats[k - 16], a.beats[k])
            let after = energy(a, a.beats[k], a.beats[min(last, k + 16)])
            if before - after > 4 { return k }
            k -= 8
        }
        return nil
    }

    /// The next song's drop: the first point, in 2-bar steps from its first downbeat, where the
    /// music gets clearly fuller (4 dB) than the bars before.
    static func dropAt(_ a: BeatAnalysis, first: Int) -> Int? {
        var k = first + 16
        while k + 16 < a.beats.count {
            let before = energy(a, a.beats[k - 16], a.beats[k])
            let after = energy(a, a.beats[k], a.beats[k + 16])
            if after - before > 4 { return k }
            k += 8
        }
        return nil
    }

    /// The beat length from a straight line through the beat times, how far the
    /// beats wander from that line (s, root mean square), and where the line puts the
    /// first beat: steadier than the first tracked beat, which is often tens of ms off.
    static func fit(_ beats: [TimeInterval]) -> (period: TimeInterval, jitter: TimeInterval, first: TimeInterval)? {
        let n = Double(beats.count)
        guard beats.count >= 8 else { return nil }
        let meanI = (n - 1) / 2
        let meanT = beats.reduce(0, +) / n
        var num = 0.0, den = 0.0
        for (i, t) in beats.enumerated() {
            num += (Double(i) - meanI) * (t - meanT)
            den += pow(Double(i) - meanI, 2)
        }
        let period = num / den
        guard period > 0 else { return nil }
        let rms = sqrt(beats.enumerated().map { i, t in pow(t - (meanT + (Double(i) - meanI) * period), 2) }.reduce(0, +) / n)
        return (period, rms, meanT - meanI * period)
    }

    /// A beat line moved onto the music: small shifts (up to 60 ms) and tempo changes
    /// (up to 0.6%) are tried, and the one whose beats sit on the strongest onsets
    /// wins. The tracked beats come in 23 ms steps and wander; a line fitted to all
    /// the hits of a stretch lands within a few milliseconds.
    static func refine(_ a: BeatAnalysis, first: TimeInterval, period: TimeInterval,
                       count: Int) -> (first: TimeInterval, period: TimeInterval) {
        guard a.loudnessStep > 0, count > 0, a.onset.count > 2 else { return (first, period) }
        let fps = 1 / a.loudnessStep
        func onset(at t: TimeInterval) -> Double {
            let x = (t - a.start) * fps
            let i = Int(x.rounded(.down))
            guard i >= 0, i + 1 < a.onset.count else { return 0 }
            let f = x - Double(i)
            return Double(a.onset[i]) * (1 - f) + Double(a.onset[i + 1]) * f
        }
        // Tempo changes pivot on the middle of the stretch, so they don't drag the start.
        let middle = Double(count) / 2
        var best = (first: first, period: period), bestScore = -Double.infinity
        var steady = best, steadyScore = -Double.infinity
        for dp in stride(from: -0.006, through: 0.006, by: 0.0005) {
            let p = period * (1 + dp)
            let pivot = first + middle * period - middle * p
            for shift in stride(from: -0.06, through: 0.06, by: 0.002) {
                let f = pivot + shift
                var score = 0.0
                for k in 0...count { score += onset(at: f + Double(k) * p) }
                // Ties go to the smallest change.
                score -= (abs(shift) + abs(dp) * 10) * 1e-3
                if score > bestScore { bestScore = score; best = (f, p) }
                if dp == 0, score > steadyScore { steadyScore = score; steady = (f, p) }
            }
        }
        // A tempo pushed to the edge of the search fits the hits no better than chance
        // (a thin intro): keep the tracked tempo, only shifted.
        return abs(best.period / period - 1) > 0.0055 ? steady : best
    }

    /// Whether a beat line sits clearly on the beat: its onsets beat the same line
    /// shifted half a beat by 10% and a quarter beat by at least 5% less.
    static func onBeat(_ a: BeatAnalysis, first: TimeInterval, period: TimeInterval, count: Int) -> Bool {
        guard a.loudnessStep > 0, count > 0, a.onset.count > 2 else { return false }
        let fps = 1 / a.loudnessStep
        func onset(at t: TimeInterval) -> Double {
            let x = (t - a.start) * fps
            let i = Int(x.rounded(.down))
            guard i >= 0, i + 1 < a.onset.count else { return 0 }
            let f = x - Double(i)
            return Double(a.onset[i]) * (1 - f) + Double(a.onset[i + 1]) * f
        }
        func score(_ shift: Double) -> Double { (0...count).reduce(0) { $0 + onset(at: first + shift + Double($1) * period) } }
        let on = score(0)
        guard on > 0 else { return false }
        let quarter = max(score(period / 4), score(-period / 4))
        return on >= 1.1 * score(period / 2) && on >= 0.95 * quarter
    }

    /// Most beats (35% or more) sit on a real hit. Even when drums thin out in an outro,
    /// the tracked beat tempo remains valid.
    static func onHits(_ a: BeatAnalysis, _ beats: [TimeInterval]) -> Bool {
        let fps = 1 / a.loudnessStep
        let hits = beats.filter { t in
            let i = Int(((t - a.start) * fps).rounded())
            let lo = max(0, i - 1), hi = min(a.onset.count - 1, i + 1)
            // A beat outside the onsets has no hit to sit on.
            return lo <= hi && (lo...hi).contains { a.onset[$0] > 0.20 }
        }
        return Double(hits.count) >= Double(beats.count) * 0.35
    }

    private static func threshold(_ a: BeatAnalysis) -> Float? {
        guard !a.loudness.isEmpty else { return nil }
        let sorted = a.loudness.sorted()
        let loud = sorted[Int(Double(sorted.count - 1) * 0.8)]
        // True silence is below -48 dBFS, or 38 dB below loud passages.
        // This ensures vocal outros, quiet acoustic instruments, and decay tails are never treated as silence.
        return min(-48.0, loud - 38.0)
    }

    /// Whether the song's last 32 beats before `last` are clearly lighter (3 dB, typical
    /// level) than the 16 s before them: a stripped-down outro rather than full to the end.
    static func thinsOut(_ a: BeatAnalysis, last: Int) -> Bool {
        guard a.loudnessStep > 0, last >= 32 else { return false }
        func median(_ lo: TimeInterval, _ hi: TimeInterval) -> Float? {
            let i = max(0, Int((lo - a.start) / a.loudnessStep)), j = min(a.loudness.count, Int((hi - a.start) / a.loudnessStep))
            guard j - i > 10 else { return nil }
            let v = a.loudness[i..<j].sorted()
            return v[v.count / 2]
        }
        let from = a.beats[last - 32]
        guard let before = median(from - 16, from), let outro = median(from, a.beats[last]) else { return false }
        return before - outro >= 3
    }

    /// Whether the song keeps its low end from `from` to `to`: the typical (median) bass
    /// there within 15 dB of the 16 s before. A breakdown or outro without kick and bass
    /// falls far below.
    static func bassCarries(_ a: BeatAnalysis, from: TimeInterval, to: TimeInterval) -> Bool {
        guard a.loudnessStep > 0 else { return true }
        func median(_ lo: TimeInterval, _ hi: TimeInterval) -> Float? {
            let i = max(0, Int((lo - a.start) / a.loudnessStep)), j = min(a.bass.count, Int((hi - a.start) / a.loudnessStep))
            guard j - i > 10 else { return nil }
            let v = a.bass[i..<j].sorted()
            return v[v.count / 2]
        }
        guard let before = median(from - 16, from), let during = median(from, to) else { return true }
        return during > before - 15
    }

    /// Where the song's bass comes in, from `from` on: the first half second within
    /// 10 dB of its usual (80th percentile) low end.
    static func bassEntry(_ a: BeatAnalysis, from: TimeInterval) -> TimeInterval? {
        guard a.loudnessStep > 0, a.bass.count > 10 else { return nil }
        let sorted = a.bass.sorted()
        let floor = sorted[Int(Double(sorted.count - 1) * 0.8)] - 10
        let span = max(1, Int(0.5 / a.loudnessStep))
        var i = max(0, Int((from - a.start) / a.loudnessStep))
        while i + span <= a.bass.count {
            var power: Float = 0
            for k in i..<(i + span) { power += pow(10, a.bass[k] / 10) }
            if 10 * log10(power / Float(span)) > floor { return a.start + Double(i) * a.loudnessStep }
            i += span / 2
        }
        return nil
    }

    /// Where the song's body ends: the last moment, over half-second stretches, within
    /// 12 dB of its loud passages. After it come only the closing ring-out and fade.
    static func bodyEnd(_ a: BeatAnalysis) -> TimeInterval? {
        guard a.loudnessStep > 0, a.loudness.count > 10 else { return nil }
        let sorted = a.loudness.sorted()
        let floor = sorted[Int(Double(sorted.count - 1) * 0.8)] - 12
        let span = max(1, Int(0.5 / a.loudnessStep))
        var i = a.loudness.count - span
        while i >= 0 {
            // Average power of the stretch, so the gaps between hits don't count as quiet.
            var power: Float = 0
            for k in i..<(i + span) { power += pow(10, a.loudness[k] / 10) }
            if 10 * log10(power / Float(span)) > floor { return a.start + Double(i + span) * a.loudnessStep }
            i -= span / 2
        }
        return nil
    }

    static func lastLoud(_ a: BeatAnalysis) -> TimeInterval? {
        guard let floor = threshold(a), let i = a.loudness.lastIndex(where: { $0 > floor }) else { return nil }
        return a.start + Double(i) * a.loudnessStep
    }

    static func firstLoud(_ a: BeatAnalysis) -> TimeInterval? {
        guard let floor = threshold(a), let i = a.loudness.firstIndex(where: { $0 > floor }) else { return nil }
        return a.start + Double(i) * a.loudnessStep
    }
}

/// Decodes part of a stream to mono samples with ffmpeg (YouTube's Opus audio
/// isn't something AVFoundation reads). Nil when ffmpeg isn't installed.
enum AudioClip {
    static var ffmpeg: URL? {
        guard Tool.homebrew != nil else { return nil }
        return ["/opt/homebrew/bin", "/usr/local/bin"].map { URL(fileURLWithPath: $0).appendingPathComponent("ffmpeg") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    static func decode(_ url: URL, from start: TimeInterval, seconds: TimeInterval) async -> [Float]? {
        guard let ffmpeg else { return nil }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = ffmpeg
                process.qualityOfService = .utility
                process.arguments = ["-nostdin", "-loglevel", "error", "-ss", String(format: "%.2f", max(0, start)),
                                     "-t", String(format: "%.2f", seconds), "-i", url.absoluteString,
                                     "-ac", "1", "-ar", String(Int(BeatTracker.sampleRate)), "-f", "f32le", "-"]
                let out = Pipe()
                process.standardOutput = out
                process.standardError = FileHandle.nullDevice
                do { try process.run() } catch { return continuation.resume(returning: nil) }
                // A stalled download shouldn't hold the analysis forever.
                let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + 45, execute: deadline)
                let data = out.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                deadline.cancel()
                guard process.terminationStatus == 0, data.count >= 4 else { return continuation.resume(returning: nil) }
                let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
                continuation.resume(returning: samples)
            }
        }
    }
}

/// Hears where voices are, with the sound classifier built into macOS (on device,
/// a fraction of a second for a 75 s clip).
enum VoiceDetector {
    private final class Collector: NSObject, SNResultsObserving {
        var last: TimeInterval?
        func request(_ request: SNRequest, didProduce result: SNResult) {
            guard let r = result as? SNClassificationResult else { return }
            let voice = ["singing", "rapping", "speech", "choir_singing"]
                .compactMap { r.classification(forIdentifier: $0)?.confidence }.max() ?? 0
            if voice >= 0.15 { last = r.timeRange.end.seconds }
        }
    }

    /// End of the last 1.5 s window with a voice in it, in the clip's own time.
    static func lastVoice(_ samples: [Float], sampleRate: Double, start: TimeInterval) -> TimeInterval? {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let request = try? SNClassifySoundRequest(classifierIdentifier: .version1) else { return nil }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        request.windowDuration = CMTime(seconds: 1.5, preferredTimescale: 1000)
        request.overlapFactor = 0
        let analyzer = SNAudioStreamAnalyzer(format: format)
        let collector = Collector()
        guard (try? analyzer.add(request, withObserver: collector)) != nil else { return nil }
        analyzer.analyze(buffer, atAudioFramePosition: 0)
        analyzer.completeAnalysis()
        return collector.last.map { start + $0 }
    }
}
