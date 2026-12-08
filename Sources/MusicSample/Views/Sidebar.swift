import AppKit
import SwiftUI

enum RailMetrics {
    static let rail: CGFloat = 72
    static let sidebar: CGFloat = 232
}

/// The rail's open state: pinned open by the button or ⌃⌘S (kept between launches), or
/// opened for a moment while a song is dragged over it. Also the hover name labels.
@Observable final class SidebarState {
    var pinned = Prefs.bool("sidebarPinned", false) {
        didSet { Prefs.set(pinned, "sidebarPinned") }
    }
    var dragOpen = false
    /// The rail item whose name label shows.
    var hoverID: String?
    /// The playlist being dragged to a new place in the list, read from the drag itself
    /// so a song dragged later is never taken for it.
    var draggingPlaylist: String? {
        guard let s = NSPasteboard(name: .drag).string(forType: .string), s.hasPrefix("playlist:") else { return nil }
        return String(s.dropFirst(9))
    }

    @ObservationIgnored private var hoverTask: Task<Void, Never>?
    @ObservationIgnored private var targets: Set<String> = []
    @ObservationIgnored private var closeTask: Task<Void, Never>?

    var width: CGFloat { pinned ? RailMetrics.sidebar : RailMetrics.rail }

    private static var motion: Animation? {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .spring(duration: 0.35, bounce: 0)
    }

    func togglePinned() {
        hoverID = nil
        dragOpen = false
        withAnimation(Self.motion) { pinned.toggle() }
    }

    /// The label waits a moment, so passing over the rail shows nothing; once one shows,
    /// the next icon's shows at once, like the Dock.
    func hover(_ id: String, _ on: Bool) {
        hoverTask?.cancel()
        if on {
            if hoverID != nil { hoverID = id; return }
            hoverTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(400))
                if !Task.isCancelled { self.hoverID = id }
            }
        } else {
            hoverTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(120))
                if !Task.isCancelled { self.hoverID = nil }
            }
        }
    }

    /// Anything in the rail or the opened panel a drag is over. The innermost drop target
    /// wins, so moving from the rail onto a row ends one target as the next begins: the
    /// panel only closes once none has been targeted for a moment.
    func dragTarget(_ id: String, _ on: Bool) {
        if on {
            targets.insert(id)
            closeTask?.cancel()
            if !pinned, !dragOpen {
                hoverID = nil
                withAnimation(Self.motion ?? .easeOut(duration: 0.15)) { dragOpen = true }
            }
        } else {
            targets.remove(id)
            guard targets.isEmpty else { return }
            closeTask?.cancel()
            closeTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled, self.targets.isEmpty else { return }
                withAnimation(Self.motion ?? .easeOut(duration: 0.15)) { self.dragOpen = false }
            }
        }
    }

    func dropped() {
        targets.removeAll()
        closeTask?.cancel()
        withAnimation(Self.motion ?? .easeOut(duration: 0.15)) { dragOpen = false }
    }
}

/// The 72pt icon rail, or the 232pt sidebar when pinned open. A song dragged over the
/// rail opens the sidebar over the page, so it can be dropped on a playlist by name.
struct NavRail: View {
    @Environment(SidebarState.self) private var sidebar
    @Environment(WallpaperStore.self) private var wallpaper

    var body: some View {
        RailColumn(expanded: sidebar.pinned, id: "rail")
            .frame(width: sidebar.width)
            .frame(maxHeight: .infinity)
            .overlay(alignment: .topLeading) {
                if sidebar.dragOpen, !sidebar.pinned {
                    RailColumn(expanded: true, id: "panel")
                        .frame(width: RailMetrics.sidebar)
                        .frame(maxHeight: .infinity)
                        .background {
                            RoundedRectangle(cornerRadius: wallpaper.isActive ? PanelStyle.radius : 0, style: .continuous)
                                .fill(.regularMaterial)
                                .shadow(color: .black.opacity(0.35), radius: 24, x: 8)
                        }
                        .transition(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                            ? .opacity : .move(edge: .leading).combined(with: .opacity))
                }
            }
            // Drawn here, outside the scrolling list, so the rail's edge doesn't clip it.
            .overlayPreferenceValue(RailLabelKey.self) { anchors in
                GeometryReader { proxy in
                    ZStack(alignment: .topLeading) {
                        Color.clear
                        if !sidebar.pinned, !sidebar.dragOpen, let id = sidebar.hoverID, let item = anchors[id] {
                            let rect = proxy[item.anchor]
                            Text(item.title)
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                                .fixedSize()
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(.regularMaterial, in: Capsule())
                                .overlay(Capsule().strokeBorder(.white.opacity(0.1)))
                                .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
                                .alignmentGuide(.leading) { _ in -(rect.maxX + 8) }
                                .alignmentGuide(.top) { d in -rect.midY + d.height / 2 }
                                .transition(.opacity)
                        }
                    }
                    .allowsHitTesting(false)
                }
                .animation(.easeOut(duration: 0.12), value: sidebar.hoverID)
            }
    }
}

private struct RailLabel {
    let title: String
    let anchor: Anchor<CGRect>
}

private struct RailLabelKey: PreferenceKey {
    static let defaultValue: [String: RailLabel] = [:]
    static func reduce(value: inout [String: RailLabel], nextValue: () -> [String: RailLabel]) {
        value.merge(nextValue()) { $1 }
    }
}

/// The rail's contents, in either width.
private struct RailColumn: View {
    @Environment(Library.self) private var library
    @Environment(Router.self) private var router
    @Environment(SidebarState.self) private var sidebar
    let expanded: Bool
    /// Tells the rail's drop targets apart from the opened panel's.
    let id: String

    var body: some View {
        VStack(spacing: 2) {
            RailItem(title: "Home", route: .home, expanded: expanded, scope: id) { RailSymbol("house") }
            RailItem(title: "Search", route: .search, expanded: expanded, scope: id, action: { router.openSearch() }) {
                RailSymbol("magnifyingglass")
            }
            RailItem(title: "Library", route: .library, expanded: expanded, scope: id) { RailSymbol("books.vertical") }
            RailItem(title: "History", route: .history, expanded: expanded, scope: id) { RailSymbol("clock.arrow.circlepath") }

            Divider().frame(width: expanded ? nil : 28).padding(.vertical, 8)

            ScrollView(showsIndicators: false) {
                VStack(spacing: 2) {
                    if expanded {
                        HStack {
                            Text("Playlists").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(.horizontal, 10)
                        .padding(.bottom, 2)
                    }
                    RailItem(title: "Liked Songs", route: .liked, expanded: expanded, scope: id,
                             onDrop: { library.like($0) }) {
                        Image(systemName: "heart.fill")
                            .font(.system(size: expanded ? 11 : 16))
                            .foregroundStyle(Color(red: 1, green: 0.42, blue: 0.5))
                            .frame(width: expanded ? 24 : 36, height: expanded ? 24 : 36)
                            .background(Color(red: 1, green: 0.42, blue: 0.5).opacity(0.18),
                                        in: RoundedRectangle(cornerRadius: expanded ? 5 : 8, style: .continuous))
                    }
                    ForEach(library.playlists) { p in
                        RailItem(title: p.title, route: .page(p.id), expanded: expanded, scope: id,
                                 onDrop: { library.add($0, to: p.id) }, cover: true,
                                 onReorder: {
                                     guard let dragged = sidebar.draggingPlaylist else { return }
                                     withAnimation(.snappy(duration: 0.2)) { library.movePlaylist(dragged, to: p.id) }
                                 }) {
                            Artwork(hue: p.hue, url: p.artwork, side: expanded ? 24 : 36,
                                    radius: expanded ? 5 : 8, symbol: nil)
                        }
                        // Dragged over the other playlists, it moves into place as it goes.
                        .draggable("playlist:\(p.id)")
                        .contextMenu { Button("Copy Link") { library.copyLink(p.id) } }
                    }
                    RailItem(title: "New Playlist", route: nil, expanded: expanded, scope: id,
                             action: { router.newPlaylist(library) }) {
                        RailSymbol("plus").foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)
            }

            RailItem(title: expanded ? "Hide Sidebar" : "Show Sidebar", route: nil, expanded: expanded, scope: id,
                     action: { sidebar.togglePinned() }) {
                RailSymbol("sidebar.left").foregroundStyle(.secondary)
            }
            .help("⌃⌘S")
            RailItem(title: "Settings", route: .settings, expanded: expanded, scope: id) { RailSymbol("gearshape") }
        }
        .padding(.top, 10)
        .padding(.bottom, 12)
        .padding(.horizontal, expanded ? 10 : 0)
        .frame(maxHeight: .infinity, alignment: .top)
        // Over the gaps between items too, so a drag there keeps the panel open.
        .contentShape(Rectangle())
        .dropDestination(for: String.self) { _, _ in
            let reordering = sidebar.draggingPlaylist != nil
            sidebar.dropped()
            return reordering
        } isTargeted: { sidebar.dragTarget("\(id)-column", $0) }
        // Outside the drop area: the top around the window buttons is left to the title
        // bar, so dragging and double-clicking it work as in any window (filled or tiled
        // windows dragged off the edge go back to their size).
        .padding(.top, 36)
        .clipped()
    }
}

private struct RailSymbol: View {
    let name: String
    init(_ name: String) { self.name = name }

    var body: some View {
        Image(systemName: name).font(.system(size: 16)).frame(width: 24, height: 24)
    }
}

/// One rail entry: an icon with a name label on hover, or icon and name side by side.
/// Entries with `onDrop` take dragged songs and light up while one is over them.
private struct RailItem<Icon: View>: View {
    @Environment(Router.self) private var router
    @Environment(SidebarState.self) private var sidebar
    let title: String
    let route: Route?
    let expanded: Bool
    let scope: String
    var action: (() -> Void)?
    var onDrop: (([String]) -> Void)?
    var cover = false
    /// For a playlist: moves the playlist being dragged to this one's place.
    var onReorder: (() -> Void)?
    @ViewBuilder let icon: Icon
    @State private var hovering = false
    @State private var targeted = false

    var body: some View {
        let selected = route != nil && router.current == route && !router.showNowPlaying
        let key = "\(scope)-\(title)-\(route.map { "\($0)" } ?? "")"
        // A tap, not a Button: a Button keeps the mouse, so a playlist couldn't be dragged.
        HStack(spacing: 10) {
            icon
            if expanded {
                Text(title)
                    .fontWeight(selected ? .semibold : .regular)
                    .lineLimit(1)
                    .transition(.opacity)
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, expanded ? 8 : 0)
        .frame(width: expanded ? nil : 48, height: expanded ? 32 : 44)
        .frame(maxWidth: expanded ? .infinity : nil, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture(perform: open)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open() }
        .foregroundStyle(selected ? Color.primary : Color.primary.opacity(0.8))
        .background {
            RoundedRectangle(cornerRadius: expanded ? 7 : 10, style: .continuous).fill(
                targeted ? Color.primary.opacity(0.2)
                    : selected && !(cover && !expanded) ? Color.primary.opacity(0.13)
                    : hovering ? Color.primary.opacity(0.06) : .clear
            )
        }
        // A collapsed cover shows it's open with a ring, like the mockup.
        .overlay {
            if cover, !expanded, selected {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.9), lineWidth: 2)
                    .frame(width: 42, height: 42)
            }
        }
        .accessibilityLabel(title)
        .onHover { on in
            hovering = on
            if !expanded { sidebar.hover(key, on) }
        }
        .anchorPreference(key: RailLabelKey.self, value: .bounds) { expanded ? [:] : [key: RailLabel(title: title, anchor: $0)] }
        .dropDestination(for: String.self) { items, _ in
            if sidebar.draggingPlaylist != nil {
                sidebar.dropped()
                return onReorder != nil
            }
            let ids = SongDrag.ids(from: items)
            guard let onDrop, !ids.isEmpty else { return false }
            onDrop(ids)
            sidebar.dropped()
            return true
        } isTargeted: { on in
            targeted = on && onDrop != nil && sidebar.draggingPlaylist == nil
            if on { onReorder?() }
            sidebar.dragTarget(key, on)
        }
    }

    private func open() {
        sidebar.hoverID = nil
        if let action { action() } else if let route { router.go(route) }
        if sidebar.dragOpen { sidebar.dropped() }
    }
}

/// Over a wallpaper the panels float on a darker frame; this is that frame, with the
/// rail's hole as wide as the rail, so it widens with it.
struct RailFrameShade: Shape {
    var railWidth: CGFloat

    var animatableData: CGFloat {
        get { railWidth }
        set { railWidth = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let m = PanelStyle.margin, r = PanelStyle.radius
        let height = rect.height - PanelStyle.barHeight - 2 * m
        let rail = CGRect(x: m, y: m, width: railWidth, height: height)
        let main = CGRect(x: rail.maxX + m, y: m, width: rect.width - rail.maxX - 2 * m, height: height)
        var path = Path()
        path.addRect(rect)
        path.addRoundedRect(in: rail, cornerSize: CGSize(width: r, height: r), style: .continuous)
        path.addRoundedRect(in: main, cornerSize: CGSize(width: r, height: r), style: .continuous)
        return path
    }
}
