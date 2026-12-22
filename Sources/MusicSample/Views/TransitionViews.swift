import SwiftUI

/// The button between two songs; opens how one mixes into the next in the side panel.
struct TransitionButton: View {
    @Environment(Router.self) private var router
    let from: Song
    let to: Song
    /// The rows' artwork width: the line runs down its middle.
    let artwork: CGFloat

    var body: some View {
        let open = (router.showNowPlaying || router.panelVisible) && router.transition?.from.id == from.id && router.transition?.to.id == to.id
        Button {
            router.transition = (from, to)
            // Now Playing has its own panel beside the cover; elsewhere it's the inspector.
            if !router.showNowPlaying { router.panelVisible = true }
        } label: {
            Label("Auto", systemImage: "sparkles")
                .font(.caption)
                .foregroundStyle(open ? Color.black : Color.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
                .background(open ? Color.white : Color.primary.opacity(0.09), in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .help("How \(from.title) mixes into \(to.title)")
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Joins the two songs, reaching into the rows' own padding.
        .background(alignment: .leading) {
            Capsule().fill(Color.primary.opacity(0.12))
                .frame(width: 1)
                .padding(.vertical, -4)
                .padding(.leading, artwork / 2)
        }
    }
}

/// How Auto mixes one pair: both songs around the overlap with what moves drawn over
/// them. Read-only; the lines are a sketch of what the player does.
struct TransitionPanel: View {
    @Environment(Player.self) private var player
    @Environment(Router.self) private var router
    let from: Song
    let to: Song
    @State private var detail: TransitionStore.Detail?
    @State private var failed = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Transition").font(.headline)
                    Spacer()
                    Button { router.transition = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain)
                        .help("Back to Up Next")
                }
                song(from, bpm: detail?.tail.bpm)
                if let detail {
                    mix(detail)
                } else {
                    Group {
                        if failed {
                            Text("Couldn't listen to these songs")
                        } else {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Listening to both songs…")
                            }
                        }
                    }
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 180)
                }
                song(to, bpm: detail?.head.bpm)
                if let plan = detail?.plan { settings(plan) }
            }
            .font(.callout)
            .padding(14)
            // The title bar's room, taken by hand: the scroll view's own inset draws the
            // content lower than where clicks land.
            .padding(.top, 28)
        }
        .ignoresSafeArea(.container, edges: .top)
        .onDisappear { TransitionPreview.shared.stop() }
        .task {
            detail = await player.transitionDetail(from: from, to: to)
            failed = detail == nil
            // Resolve both now, so Hear it doesn't wait on the network.
            _ = try? await player.resolver.resolve(from.id, video: false)
            _ = try? await player.resolver.resolve(to.id, video: false)
        }
    }

    private func song(_ song: Song, bpm: Double?) -> some View {
        HStack(spacing: 8) {
            Artwork(hue: song.hue, url: song.artwork, side: 28, radius: 4, symbol: nil)
            Text("\(song.title) • \(song.artist)").lineLimit(1)
            Spacer()
            if let bpm { Text("\(Int(bpm.rounded())) BPM").monospacedDigit().foregroundStyle(.secondary) }
        }
    }

    private func mix(_ detail: TransitionStore.Detail) -> some View {
        let plan = detail.plan
        let preview = TransitionPreview.shared
        let state = preview.pair == from.id + to.id ? preview.state : .idle
        let playhead = state == .playing ? preview.time : nil
        return VStack(spacing: 6) {
            Deck(analysis: detail.tail, zero: plan.outAt, plan: plan, outgoing: true, playhead: playhead)
            Deck(analysis: detail.head, zero: plan.inAt, plan: plan, outgoing: false, playhead: playhead)
            HStack {
                Button {
                    if state == .idle { preview.play(plan, from: from, to: to, player: player) } else { preview.stop() }
                } label: {
                    Label(state == .idle ? "Hear it" : "Stop", systemImage: state == .idle ? "play.fill" : "stop.fill")
                }
                .controlSize(.small)
                if state == .loading {
                    ProgressView().controlSize(.small)
                    Text("Loading").foregroundStyle(.secondary)
                }
                if let problem = preview.problem, preview.pair == from.id + to.id, state == .idle { Text(problem).foregroundStyle(.orange) }
                Spacer()
                if plan.matched, plan.beat > 0 {
                    Text("\(max(1, Int((plan.fade / plan.beat / 4).rounded()))) bars")
                } else {
                    Text(plan.fade > 0 ? "\(Int(plan.fade.rounded())) s" : "No overlap")
                }
            }
            .foregroundStyle(.secondary)
        }
        .padding(8)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder private func settings(_ plan: TransitionPlan) -> some View {
        if player.prefersVideo, to.hasVideo {
            Text("Video is on, so normal playback skips this mix.").foregroundStyle(.orange)
        }
        if plan.fade > 0 {
            let volumeName = switch plan.style {
            case .overlap: "Overlap"
            case .smoothCrossfade, .cut: "Smooth crossfade"
            }
            let filterName = switch plan.style {
            case .overlap: "Low pass filter in low pass out"
            case .smoothCrossfade: plan.onBeat ? "Low pass filter out" : "None"
            case .cut: "None"
            }
            row("Volume", .blue, volumeName)
            row("EQ", .yellow, !plan.onBeat || !plan.swapsBass ? "None"
                : (plan.swapDelay ?? plan.fade / 2) > 0.6 * plan.fade ? "Late bass swap" : "Center bass swap")
            row("Filter", .pink, plan.onBeat ? filterName : "None")
        }
    }

    private func row(_ name: String, _ color: Color, _ value: String) -> some View {
        HStack(spacing: 8) {
            Capsule().fill(color).frame(width: 3, height: 14)
            Text(name)
            Spacer()
            Text(value).foregroundStyle(.secondary)
        }
        .padding(10)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// One song's loudness around the mix. `zero` is the song's own time at which the
/// mix starts, so two of these line up. Over it: volume, bass and filter.
private struct Deck: View {
    let analysis: BeatAnalysis
    let zero: TimeInterval
    let plan: TransitionPlan
    let outgoing: Bool
    /// Where the preview is, in seconds since the mix began.
    let playhead: Double?

    var body: some View {
        Canvas { context, size in
            let lead = 4.0, span = plan.fade + 2 * lead
            func x(_ t: Double) -> Double { size.width * (t + lead) / span }
            context.fill(Path(CGRect(x: x(0), y: 0, width: x(plan.fade) - x(0), height: size.height)),
                         with: .color(.primary.opacity(0.08)))
            if plan.beat > 0 {
                for t in stride(from: 0, through: plan.fade, by: plan.beat * 4) {
                    context.fill(Path(CGRect(x: x(t), y: 0, width: 1, height: size.height)), with: .color(.primary.opacity(0.15)))
                }
            }
            for i in 0..<Int(size.width / 3) {
                let t = span * Double(i * 3) / size.width - lead
                // The next song is silent before it starts, the last one after it ends.
                if outgoing ? t > plan.fade : t < 0 { continue }
                let k = Int((zero + t - analysis.start) / analysis.loudnessStep)
                guard analysis.loudness.indices.contains(k) else { continue }
                // -48 dB and under is silence; 0 dB fills the height.
                let level = max(0.04, min(1, Double(analysis.loudness[k] + 48) / 48))
                let height = size.height * level * level
                context.fill(Path(CGRect(x: Double(i) * 3, y: (size.height - height) / 2, width: 2, height: height)),
                             with: .color(.orange.opacity(0.8)))
            }
            guard plan.fade > 0 else { return }
            func line(_ color: Color, _ value: (TransitionPlan.Mix) -> Double) {
                var path = Path()
                for i in 0...100 {
                    let t = plan.fade * Double(i) / 100
                    let y = 3 + (size.height - 6) * (1 - value(plan.mix(at: t, outgoing: outgoing)))
                    let point = CGPoint(x: x(t), y: y)
                    if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
                context.stroke(path, with: .color(color), lineWidth: 2)
            }
            line(.blue) { $0.volume }
            if plan.onBeat, plan.swapsBass { line(.yellow) { $0.bass } }
            // Filter midline (0.5) is neutral; above it is low-pass.
            if plan.onBeat { line(.pink) { 0.5 + $0.filter * 0.375 } }
            if let playhead, playhead >= -lead, playhead <= plan.fade + lead {
                context.fill(Path(CGRect(x: x(playhead) - 1, y: 0, width: 2, height: size.height)), with: .color(.primary))
            }
        }
        .frame(height: 70)
    }
}
