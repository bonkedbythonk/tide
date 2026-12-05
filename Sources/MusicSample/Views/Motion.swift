import AppKit
import SwiftUI

/// What is moving, so the curve and the Reduce Motion fallback live in one place.
enum TideMotion {
    /// A page replacing another.
    case page
    /// Something new coming onto the screen: a section, a row, a cover.
    case arrive
    /// A cover travelling from one place to another.
    case morph
}

enum Motion {
    /// Read live: the setting can change while Tide runs.
    static var reduce: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// What every animation becomes under Reduce Motion: a short fade, not a snap.
    static let reducedFade = Animation.easeInOut(duration: 0.2)
}

extension Animation {
    static func tide(_ kind: TideMotion) -> Animation {
        guard !Motion.reduce else { return Motion.reducedFade }
        switch kind {
        case .page: return .smooth(duration: 0.32)
        case .arrive: return .spring(response: 0.42, dampingFraction: 0.8)
        case .morph: return .spring(response: 0.42, dampingFraction: 0.86)
        }
    }
}

extension AnyTransition {
    /// A page coming in from `edge`. Leaving is a fade.
    static func tidePage(from edge: Edge) -> AnyTransition {
        guard !Motion.reduce else { return .opacity }
        let d: CGFloat = 24
        let offset = switch edge {
        case .top: CGSize(width: 0, height: -d)
        case .bottom: CGSize(width: 0, height: d)
        case .leading: CGSize(width: -d, height: 0)
        case .trailing: CGSize(width: d, height: 0)
        }
        return .asymmetric(insertion: .offset(offset).combined(with: .opacity), removal: .opacity)
    }
}

// MARK: - Arriving once

extension EnvironmentValues {
    /// When the page this view sits on arrived. Reveals only play for views that
    /// appear soon after, so rows built later by scrolling, or a data refresh,
    /// don't rise again.
    @Entry var tideArrival: Date = .distantPast
}

private func isArriving(since arrival: Date, within window: Double = 1.2) -> Bool {
    !Motion.reduce && Date.now.timeIntervalSince(arrival) < window
}

private struct ArrivalScope: ViewModifier {
    @State private var arrivedAt = Date.now
    func body(content: Content) -> some View { content.environment(\.tideArrival, arrivedAt) }
}

private struct Rise: ViewModifier {
    let order: Int
    let distance: CGFloat
    @Environment(\.tideArrival) private var arrival
    @State private var shown: Bool?

    func body(content: Content) -> some View {
        let visible = shown ?? !isArriving(since: arrival)
        content
            .opacity(visible ? 1 : 0)
            .offset(y: visible ? 0 : distance)
            .onAppear {
                guard shown == nil else { return }
                guard isArriving(since: arrival) else { shown = true; return }
                shown = false
                // Capped, so a long list is fully in within 0.7 s.
                withAnimation(.tide(.arrive).delay(Double(min(order, 10)) * 0.07)) { shown = true }
            }
    }
}

extension View {
    /// Starts a new arrival for everything inside. Put it inside the `.id` that
    /// remounts a page, so each page change is an arrival and nothing else is.
    func tideArrivalScope() -> some View { modifier(ArrivalScope()) }

    /// Rises into place as its page arrives, `order` steps of 70 ms after it.
    func tideRise(order: Int, distance: CGFloat = 12) -> some View {
        modifier(Rise(order: order, distance: distance))
    }
}

/// Children rising one after another as their page arrives.
struct Cascade<Content: View>: View {
    var start = 0
    @ViewBuilder let content: Content

    var body: some View {
        Group(subviews: content) { subviews in
            ForEach(Array(subviews.enumerated()), id: \.element.id) { index, subview in
                subview.tideRise(order: start + index, distance: 20)
            }
        }
    }
}

// MARK: - The cover growing out of the player bar

extension EnvironmentValues {
    /// Now Playing is on its way out, so its cover shrinks back to where it came from.
    @Entry var nowPlayingLeaving = false
    /// The video's place is flying: the cover stands in for the AppKit video view,
    /// which doesn't follow SwiftUI's move and scale.
    @Entry var videoHeld = false
}

/// Now Playing fades, and tells its cover when it is leaving.
struct NowPlayingTransition: Transition {
    func body(content: Content, phase: TransitionPhase) -> some View {
        content
            .opacity(phase.isIdentity ? 1 : 0)
            .environment(\.nowPlayingLeaving, phase == .didDisappear)
    }
}

/// Now Playing's cover starts on top of the player bar's cover (or the floating
/// video, when that is showing) and grows into place, so opening Now Playing reads
/// as that song getting bigger; closing shrinks it back. Only when Now Playing opens
/// or closes: a song change inside it keeps its own push.
struct GrowFromBar: ViewModifier {
    @Environment(Router.self) private var router
    @Environment(Player.self) private var player
    @Environment(\.tideArrival) private var arrival
    @Environment(\.nowPlayingLeaving) private var leaving
    @State private var start: (offset: CGSize, scale: CGFloat)?
    @State private var settled = false
    @State private var frame = CGRect.zero

    /// Where the song sits outside Now Playing: the floating video when it shows, else the bar's cover.
    private var source: CGRect {
        let mini = player.videoMode && !router.miniPlayerHidden ? router.miniVideoFrame : .zero
        return mini.isEmpty ? router.barCoverFrame : mini
    }

    private func move(to target: CGRect, from frame: CGRect) -> (offset: CGSize, scale: CGFloat)? {
        guard !target.isEmpty, frame.width > 0 else { return nil }
        return (CGSize(width: target.midX - frame.midX, height: target.midY - frame.midY), target.width / frame.width)
    }

    func body(content: Content) -> some View {
        let from = leaving && !Motion.reduce ? move(to: source, from: frame) : (settled ? nil : start)
        content
            .environment(\.videoHeld, from != nil)
            .scaleEffect(from?.scale ?? 1)
            .offset(from?.offset ?? .zero)
            // Hidden for the one frame before its place is known, so it never flashes full size.
            .opacity(start == nil && !settled ? 0 : 1)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { new in
                frame = new
                router.nowPlayingCoverFrame = new
                guard start == nil, !settled else { return }
                guard isArriving(since: arrival, within: 0.4), let move = move(to: source, from: new) else {
                    settled = true
                    return
                }
                start = move
                DispatchQueue.main.async { withAnimation(.tide(.morph)) { settled = true } }
            }
    }
}

/// Fullscreen video growing out of the video it was opened from, and back into it.
struct GrowFrom: Transition {
    let source: CGRect

    func body(content: Content, phase: TransitionPhase) -> some View {
        let moving = !phase.isIdentity && !source.isEmpty && !Motion.reduce
        content
            .environment(\.videoHeld, moving)
            .visualEffect { [source] view, proxy in
                let frame = proxy.frame(in: .global)
                let scale = moving && frame.width > 0 ? source.width / frame.width : 1
                let offset = moving ? CGSize(width: source.midX - frame.midX, height: source.midY - frame.midY) : .zero
                return view.scaleEffect(scale).offset(offset)
            }
            .opacity(phase.isIdentity ? 1 : 0)
    }
}
