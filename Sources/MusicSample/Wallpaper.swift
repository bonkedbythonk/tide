import AppKit
import ImageIO
import SwiftUI

/// A wallpaper behind the app: off, the playing song's cover, your own image, or a
/// shuffle through a Pinterest board that `PinterestDownloader` keeps filled in
/// Application Support (the boards are the ones Pinstill follows).
@Observable final class WallpaperStore {
    enum Source: String, CaseIterable, Identifiable {
        case off, coverArt, pinstill, image
        var id: String { rawValue }
        var label: String {
            switch self {
            case .off: "None"
            case .coverArt: "Song's cover art"
            case .pinstill: "Pinterest board"
            case .image: "Your own image"
            }
        }
    }

    enum Shuffle: String, CaseIterable, Identifiable {
        case matchSong, matchMood, everySong, every5Minutes, every30Minutes, manual
        var id: String { rawValue }
        var label: String {
            switch self {
            case .matchSong: "Every song, matching its cover"
            case .matchMood: "Every song, matching its mood"
            case .everySong: "Every song"
            case .every5Minutes: "Every 5 minutes"
            case .every30Minutes: "Every 30 minutes"
            case .manual: "Only when I shuffle"
            }
        }
        var interval: TimeInterval? {
            switch self {
            case .every5Minutes: 300
            case .every30Minutes: 1800
            default: nil
            }
        }
    }

    struct Board: Identifiable, Hashable {
        let id: String
        let name: String
        let folder: URL
    }

    var source = Source(rawValue: Prefs.string("wallpaperSource") ?? "") ?? .off {
        didSet { Prefs.set(source.rawValue, "wallpaperSource"); refresh() }
    }
    var boardID = Prefs.string("wallpaperBoard") {
        didSet { Prefs.set(boardID ?? "", "wallpaperBoard"); refresh() }
    }
    var imagePath = Prefs.string("wallpaperImage") {
        didSet { Prefs.set(imagePath ?? "", "wallpaperImage"); refresh() }
    }
    // Changing on every track turns into flicker; a timer reads calmer.
    var shuffle = Shuffle(rawValue: Prefs.string("wallpaperShuffle") ?? "") ?? .every5Minutes {
        didSet { Prefs.set(shuffle.rawValue, "wallpaperShuffle"); restartTimer() }
    }
    /// One "how much of the picture shows" setting instead of separate blur and dim:
    /// 0 is a soft colour wash, 1 the image almost as is. Text stays readable across
    /// the range because the dim rises as the blur falls.
    var visibility = Prefs.double("wallpaperVisibility", 0.65) { didSet { Prefs.set(visibility, "wallpaperVisibility") } }

    /// Cover art is often low resolution, so it always shows as a wash.
    var blur: Double { source == .coverArt ? 70 : 80 * (1 - visibility) + 4 }
    var dim: Double { source == .coverArt ? 0.4 : 0.42 - 0.22 * visibility }

    private(set) var boards: [Board] = []
    /// The decoded image on screen now (nil = no wallpaper).
    private(set) var image: NSImage?
    private(set) var imageID = ""
    /// Average brightness of the image on screen, 0 (black) to 1 (white).
    private(set) var brightness = 0.0

    /// The black wash over the picture. In dark mode it's raised as far as needed
    /// to keep a light picture (a pale cover, a snowy board) from going grey-white
    /// behind white text: the result stays at or under `ceiling` brightness.
    func wash(sharp: Bool, dark: Bool) -> Double {
        let base = sharp ? 0.15 : dim
        guard dark, brightness > 0 else { return base }
        let ceiling = sharp ? 0.42 : 0.3
        return min(0.85, max(base, 1 - ceiling / brightness))
    }

    /// The wallpaper's main colour, for the sidebar, player bar and queue, so the
    /// panels and the picture share one colour instead of competing.
    private(set) var tint: Color?
    /// A colour from the playing song's cover for the player bar's active controls;
    /// nil for a grey cover, which keeps the system accent.
    private(set) var coverAccent: Color?
    /// The same colour, deep enough for white text on it (the Play button).
    private(set) var coverFill: Color?
    /// The cover's three main colours, for the light behind it in Now Playing.
    private(set) var coverPalette: [Color] = []

    /// Fills each board's folder with new pins by itself.
    let downloader = PinterestDownloader()
    @ObservationIgnored private var coverURL: URL?
    @ObservationIgnored private var song: Song?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var loadToken = 0

    var isActive: Bool { source != .off && image != nil }
    var selectedBoard: Board? { boards.first { $0.id == boardID } ?? boards.first }

    init() {
        loadBoards()
        refresh()
        restartTimer()
        downloader.boardIDs = { [weak self] in self?.boards.map(\.id) ?? [] }
        downloader.onNewPictures = { [weak self] in
            guard let self, self.source == .pinstill, self.image == nil else { return }
            self.refresh()
        }
        downloader.start()
    }

    /// Reads the boards Pinstill follows from its own settings file. Their pictures come
    /// from Tide's own folder, not Pinstill's.
    func loadBoards() {
        let plist = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Preferences/io.github.bonkedbythonk.pinstill.plist")
        struct Link: Decodable {
            struct B: Decodable { let id: String; let name: String }
            let board: B
        }
        guard let data = try? Data(contentsOf: plist),
              let prefs = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let links = prefs["links"] as? Data,
              let decoded = try? JSONDecoder().decode([Link].self, from: links) else {
            boards = []
            return
        }
        boards = decoded.map { Board(id: $0.board.id, name: $0.board.name, folder: PinterestDownloader.folder(for: $0.board.id)) }
    }

    /// Called when the playing song changes.
    func songChanged(cover: URL?, song: Song? = nil) {
        coverURL = cover
        self.song = song
        Task.detached(priority: .utility) { [weak self] in
            let image = if let cover { await ImageDecodeCache.shared.image(cover, maxPixelSize: 64) } else { CGImage?.none }
            let accent = image.flatMap { Self.accent($0, brightness: 0.95) }
            let fill = image.flatMap { Self.accent($0, brightness: 0.68) }
            let palette = image.map(Self.palette) ?? []
            await MainActor.run { [weak self] in
                guard let self, self.coverURL == cover else { return }
                withAnimation(.easeInOut(duration: 0.4)) {
                    self.coverAccent = accent
                    self.coverFill = fill
                }
                withAnimation(.easeInOut(duration: 1.2)) { self.coverPalette = palette }
            }
        }
        switch source {
        case .coverArt: refresh()
        case .pinstill where shuffle == .everySong: shuffleNow()
        case .pinstill where shuffle == .matchSong: matchCover()
        case .pinstill where shuffle == .matchMood: matchMood()
        default: break
        }
    }

    /// Shows the board picture whose colours come closest to the playing song's
    /// cover, picking among the three closest so the same one doesn't always win.
    /// Each picture's colour is measured once and kept on disk per board.
    private func matchCover() {
        guard source == .pinstill, let board = selectedBoard, let cover = coverURL else { return shuffleNow() }
        let current = imageID
        Task.detached(priority: .utility) { [weak self] in
            guard let coverImage = await ImageDecodeCache.shared.image(cover, maxPixelSize: 64) else { return }
            let target = Self.signature(coverImage)
            let key = "board-colors-" + board.id
            var known = DiskCache.load([String: [Double]].self, key) ?? [:]
            let files = ((try? FileManager.default.contentsOfDirectory(at: board.folder, includingPropertiesForKeys: nil)) ?? [])
                .filter { ["jpg", "jpeg", "png", "heic", "webp"].contains($0.pathExtension.lowercased()) }
            var measured = false
            for file in files where known[file.lastPathComponent] == nil {
                guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
                      let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                          kCGImageSourceCreateThumbnailFromImageAlways: true,
                          kCGImageSourceThumbnailMaxPixelSize: 64,
                      ] as CFDictionary) else { continue }
                known[file.lastPathComponent] = Self.signature(thumb)
                measured = true
            }
            if measured { DiskCache.save(known, key) }
            func distance(_ c: [Double]) -> Double {
                var sum = 0.0
                for i in 0..<3 { sum += (c[i] - target[i]) * (c[i] - target[i]) }
                return sum
            }
            var ranked: [(file: URL, distance: Double)] = []
            for file in files where file.path != current {
                if let c = known[file.lastPathComponent] { ranked.append((file, distance(c))) }
            }
            ranked.sort { $0.distance < $1.distance }
            guard let pick = ranked.prefix(3).randomElement()?.file else { return }
            await MainActor.run { [weak self] in
                guard let self, self.coverURL == cover, [.matchSong, .matchMood].contains(self.shuffle) else { return }
                self.show(pick)
            }
        }
    }

    /// Shows a board picture that suits the song's mood (see `WallpaperMood`), or the
    /// colour match when nothing fits or Apple Intelligence can't answer.
    private func matchMood() {
        guard source == .pinstill, let board = selectedBoard, let song else { return matchCover() }
        let current = imageID
        Task.detached(priority: .utility) { [weak self] in
            let files = PinterestDownloader.pictures(in: board.folder)
            let pick = await WallpaperMood.pick(for: song, files: files, boardID: board.id, avoiding: current)
            await MainActor.run { [weak self] in
                guard let self, self.song?.id == song.id, self.shuffle == .matchMood else { return }
                if let pick { self.show(pick) } else { self.matchCover() }
            }
        }
    }

    func shuffleNow() {
        guard source == .pinstill, let board = selectedBoard else { return }
        let files = (try? FileManager.default.contentsOfDirectory(at: board.folder, includingPropertiesForKeys: nil)) ?? []
        let images = files.filter { ["jpg", "jpeg", "png", "heic", "webp"].contains($0.pathExtension.lowercased()) }
        let candidates = images.filter { $0.path != imageID }
        guard let pick = (candidates.isEmpty ? images : candidates).randomElement() else {
            show(nil)
            return
        }
        show(pick)
    }

    private func refresh() {
        switch source {
        case .off: show(nil)
        case .coverArt: show(coverURL)
        case .image: show(imagePath.flatMap { $0.isEmpty ? nil : URL(filePath: $0) })
        case .pinstill:
            switch shuffle {
            case .matchSong: matchCover()
            case .matchMood: matchMood()
            default: shuffleNow()
            }
        }
    }

    private func restartTimer() {
        timer?.invalidate()
        timer = nil
        guard let interval = shuffle.interval else { return }
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.shuffleNow() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Decodes at screen size off the main thread.
    private func show(_ url: URL?) {
        loadToken += 1
        let token = loadToken
        guard let url else {
            withAnimation(.easeInOut(duration: 1.2)) { image = nil; imageID = ""; brightness = 0; tint = nil }
            return
        }
        Task.detached(priority: .utility) { [weak self] in
            var decoded: CGImage?
            if url.isFileURL {
                if let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
                    decoded = Self.downsample(source)
                }
            } else if let (data, _) = try? await URLSession.shared.data(from: url),
                      let source = CGImageSourceCreateWithData(data as CFData, nil) {
                decoded = Self.downsample(source)
            }
            let light = decoded.map(Self.averageBrightness) ?? 0
            let color = decoded.map(Self.mainColor)
            await MainActor.run {
                guard let self, token == self.loadToken, let decoded else { return }
                withAnimation(.easeInOut(duration: 1.2)) {
                    self.image = NSImage(cgImage: decoded, size: NSSize(width: decoded.width, height: decoded.height))
                    self.imageID = url.path
                    self.brightness = light
                    self.tint = color
                }
            }
        }
    }

    /// Average colour, weighted toward saturated pixels so a grey background
    /// doesn't win over the coloured subject. RGB, 0 to 1.
    static func signature(_ image: CGImage) -> [Double] {
        let side = 24
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(data: &pixels, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return [0.5, 0.5, 0.5] }
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        var r = 0.0, g = 0.0, b = 0.0, total = 0.0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let pr = Double(pixels[i]) / 255, pg = Double(pixels[i + 1]) / 255, pb = Double(pixels[i + 2]) / 255
            let maxC = max(pr, pg, pb), minC = min(pr, pg, pb)
            let weight = (maxC - minC) + 0.05
            r += pr * weight; g += pg * weight; b += pb * weight; total += weight
        }
        return [r / total, g / total, b / total]
    }

    /// The picture's main colour, toned down to sit behind white text.
    static func mainColor(_ image: CGImage) -> Color {
        let rgb = signature(image)
        let ns = NSColor(srgbRed: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1)
        var h: CGFloat = 0, s: CGFloat = 0, v: CGFloat = 0
        ns.getHue(&h, saturation: &s, brightness: &v, alpha: nil)
        return Color(hue: h, saturation: min(0.22, s * 0.8), brightness: 0.17)
    }

    /// The cover's own colour, made clear enough to read: bright for text and icons
    /// on dark, deeper behind white text.
    static func accent(_ image: CGImage, brightness: Double) -> Color? {
        let rgb = signature(image)
        let ns = NSColor(srgbRed: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1)
        var h: CGFloat = 0, s: CGFloat = 0, v: CGFloat = 0
        ns.getHue(&h, saturation: &s, brightness: &v, alpha: nil)
        guard s > 0.15 else { return nil }
        return Color(hue: h, saturation: min(0.8, max(0.5, s)), brightness: brightness)
    }

    /// Up to three main colours: pixels grouped by hue (12 groups), each group weighted
    /// by how colourful its pixels are, the strongest groups averaged. A grey cover
    /// gives its average grey.
    static func palette(_ image: CGImage) -> [Color] {
        let side = 24
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(data: &pixels, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return [] }
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        var groups = [(r: Double, g: Double, b: Double, weight: Double)](repeating: (0, 0, 0, 0), count: 12)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let r = Double(pixels[i]) / 255, g = Double(pixels[i + 1]) / 255, b = Double(pixels[i + 2]) / 255
            var h: CGFloat = 0, s: CGFloat = 0, v: CGFloat = 0
            NSColor(srgbRed: r, green: g, blue: b, alpha: 1).getHue(&h, saturation: &s, brightness: &v, alpha: nil)
            let weight = Double(s * v) + 0.01
            let group = min(11, Int(h * 12))
            groups[group].r += r * weight; groups[group].g += g * weight
            groups[group].b += b * weight; groups[group].weight += weight
        }
        return groups.filter { $0.weight > 0.5 }.sorted { $0.weight > $1.weight }.prefix(3).map { group in
            let ns = NSColor(srgbRed: group.r / group.weight, green: group.g / group.weight, blue: group.b / group.weight, alpha: 1)
            var h: CGFloat = 0, s: CGFloat = 0, v: CGFloat = 0
            ns.getHue(&h, saturation: &s, brightness: &v, alpha: nil)
            // Glowing, not muddy: lift the brightness, keep the hue.
            return Color(hue: h, saturation: min(0.85, s * 1.1), brightness: max(0.55, min(0.95, v * 1.2)))
        }
    }

    /// Draws the image into one pixel and reads its luma.
    private static func averageBrightness(_ image: CGImage) -> Double {
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return 0 }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (0.2126 * Double(pixel[0]) + 0.7152 * Double(pixel[1]) + 0.0722 * Double(pixel[2])) / 255
    }

    private static func downsample(_ source: CGImageSource) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 2400,
        ] as CFDictionary)
    }
}

/// Size of the whole window's content, so each area can show its own slice of one
/// wallpaper and the sidebar, content and player bar line up as one picture.
struct WallpaperCanvasKey: EnvironmentKey {
    static let defaultValue: CGSize = .zero
}

extension EnvironmentValues {
    var wallpaperCanvas: CGSize {
        get { self[WallpaperCanvasKey.self] }
        set { self[WallpaperCanvasKey.self] = newValue }
    }
    /// The colour for active controls: from the playing song's cover, or the system accent.
    @Entry var barAccent: Color = .accentColor
    /// The light a song mixing in gives off: its cover colour, or white for grey covers.
    @Entry var mixGlow: Color = .white
    /// Its deeper form, for filled buttons with white text.
    @Entry var accentFill: Color = .accentColor
}

/// Over a wallpaper the sidebar and main area float as rounded panels on a darker
/// frame, like Spotify; the player bar sits on the frame.
enum PanelStyle {
    /// The gap around the panels, and their corners: the window's own rounding minus
    /// that gap, so the curves run parallel.
    static let margin: CGFloat = 8
    static let radius: CGFloat = 14
    static let sidebarWidth: CGFloat = 222
    static let barHeight: CGFloat = 66
}

/// Moves the window buttons down and right, into the sidebar panel's corner instead of
/// over its curved edge. AppKit lays the title bar out again on resize, focus and
/// fullscreen changes, so the move is redone then; leaving the wallpaper puts them back.
struct WindowButtonsLowered: NSViewRepresentable {
    final class Coordinator {
        weak var window: NSWindow?
        var origins: [NSWindow.ButtonType: NSPoint] = [:]
        var observers: [Any] = []
        static let types: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]

        func attach(_ window: NSWindow) {
            self.window = window
            place()
            for name in [NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification,
                         NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                         NSWindow.didExitFullScreenNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    DispatchQueue.main.async { self?.place() }
                })
            }
            // A title change (switching pages) lays the title bar out again without any
            // window notification, so also catch AppKit moving the buttons themselves.
            for t in Self.types {
                guard let b = window.standardWindowButton(t) else { continue }
                b.postsFrameChangedNotifications = true
                observers.append(NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: b, queue: .main) { [weak self] _ in
                    // After AppKit's layout pass, which would undo a move made during it.
                    DispatchQueue.main.async { self?.place() }
                })
            }
        }

        func place() {
            guard let window else { return }
            for t in Self.types {
                guard let b = window.standardWindowButton(t), let sup = b.superview else { continue }
                if origins[t] == nil { origins[t] = b.frame.origin }
                // Centred 24pt below the window's top edge, 8pt right of where AppKit puts it.
                let y = sup.isFlipped ? 24 - b.frame.height / 2 : sup.bounds.height - 24 - b.frame.height / 2
                let target = NSPoint(x: origins[t]!.x + 8, y: y)
                if b.frame.origin != target { b.setFrameOrigin(target) }
            }
        }

        func detach() {
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            for (t, o) in origins { window?.standardWindowButton(t)?.setFrameOrigin(o) }
        }
    }

    /// Attaches once it is in a window: checking on the next run loop missed it when
    /// SwiftUI added the view to the window later, leaving the buttons unmoved.
    final class HostView: NSView {
        var onWindow: ((NSWindow) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, let onWindow else { return }
            self.onWindow = nil
            DispatchQueue.main.async { onWindow(window) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = HostView()
        let coordinator = context.coordinator
        view.onWindow = { coordinator.attach($0) }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) { coordinator.detach() }
}

/// One wallpaper behind the whole window, darkened everywhere except where
/// the sidebar and main panels are, so both show exactly the same picture.
struct FrameShade: View {
    var body: some View {
        GeometryReader { proxy in
            let m = PanelStyle.margin, r = PanelStyle.radius
            let height = proxy.size.height - PanelStyle.barHeight - 2 * m
            let sidebar = CGRect(x: m, y: m, width: PanelStyle.sidebarWidth, height: height)
            let main = CGRect(x: sidebar.maxX + m, y: m, width: proxy.size.width - sidebar.maxX - 2 * m, height: height)
            Path { path in
                path.addRect(CGRect(origin: .zero, size: proxy.size))
                path.addRoundedRect(in: sidebar, cornerSize: CGSize(width: r, height: r), style: .continuous)
                path.addRoundedRect(in: main, cornerSize: CGSize(width: r, height: r), style: .continuous)
            }
            .fill(Color.black.opacity(0.5), style: FillStyle(eoFill: true))
        }
    }
}

/// A card over the wallpaper (Now Playing's queue and lyrics): its slice of the
/// blurred wallpaper under a wash of its own main colour, so text stays readable.
struct PanelBackground: View {
    @Environment(WallpaperStore.self) private var wallpaper

    var body: some View {
        ZStack {
            WallpaperBackground()
            (wallpaper.tint ?? .black).opacity(0.7)
        }
        .allowsHitTesting(false)
    }
}

/// The wallpaper layer: blurred and dimmed per settings, crossfading when it changes.
/// It draws the slice of a window-sized picture that sits under this view.
/// `sharp` shows it with no blur (Now Playing).
struct WallpaperBackground: View {
    @Environment(WallpaperStore.self) private var wallpaper
    @Environment(\.wallpaperCanvas) private var canvas
    @Environment(\.colorScheme) private var colorScheme
    var sharp = false

    var body: some View {
        GeometryReader { proxy in
            let frame = proxy.frame(in: .global)
            let size = canvas == .zero ? proxy.size : canvas
            if let image = wallpaper.image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: size.width, height: size.height)
                    .clipped()
                    .blur(radius: sharp && wallpaper.source != .coverArt ? 0 : wallpaper.blur, opaque: true)
                    .saturation(wallpaper.blur > 40 ? 1.3 : 1)
                    .overlay(Color.black.opacity(wallpaper.wash(sharp: sharp, dark: colorScheme == .dark)))
                    .offset(x: canvas == .zero ? 0 : -frame.minX, y: canvas == .zero ? 0 : -frame.minY)
                    .id(wallpaper.imageID)
                    .transition(.opacity)
            }
        }
        .clipped()
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

struct WallpaperSettings: View {
    @Environment(WallpaperStore.self) private var wallpaper

    var body: some View {
        @Bindable var wallpaper = wallpaper
            Section("Wallpaper") {
                Picker("Show", selection: $wallpaper.source) {
                    ForEach(WallpaperStore.Source.allCases) { Text($0.label).tag($0) }
                }
                if wallpaper.source == .pinstill {
                    if wallpaper.boards.isEmpty {
                        Text("No board yet. Link a Pinterest board in Pinstill first.")
                            .foregroundStyle(.secondary)
                    } else {
                        Picker("Board", selection: Binding(
                            get: { wallpaper.selectedBoard?.id ?? "" },
                            set: { wallpaper.boardID = $0 }
                        )) {
                            ForEach(wallpaper.boards) { Text($0.name).tag($0.id) }
                        }
                        PinterestSettingsRows(downloader: wallpaper.downloader, folder: wallpaper.selectedBoard?.folder)
                        Picker("Shuffle", selection: $wallpaper.shuffle) {
                            ForEach(WallpaperStore.Shuffle.allCases) { Text($0.label).tag($0) }
                        }
                        Button("Shuffle Now") { wallpaper.shuffleNow() }
                    }
                }
                if wallpaper.source == .image {
                    LabeledContent("Image") {
                        HStack {
                            Text(wallpaper.imagePath.map { URL(filePath: $0).lastPathComponent } ?? "None")
                                .foregroundStyle(.secondary)
                            Button("Choose…") { chooseImage() }
                        }
                    }
                }
                if wallpaper.source != .off && wallpaper.source != .coverArt {
                    LabeledContent("Picture") {
                        Slider(value: $wallpaper.visibility, in: 0...1) {
                            EmptyView()
                        } minimumValueLabel: {
                            Text("Soft").font(.caption)
                        } maximumValueLabel: {
                            Text("Clear").font(.caption)
                        }
                    }
                }
            }
            .onAppear { wallpaper.loadBoards() }
    }

    private func chooseImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            wallpaper.imagePath = url.path
        }
    }
}

/// The Pinterest account and how many pictures the board's folder holds.
private struct PinterestSettingsRows: View {
    let downloader: PinterestDownloader
    let folder: URL?
    @State private var signingIn = false

    var body: some View {
        LabeledContent("Pinterest") {
            HStack {
                if let name = downloader.username {
                    Text("Signed in as \(name)").foregroundStyle(.secondary)
                    Button("Sign Out") { Task { await downloader.signOut() } }
                } else {
                    Button("Sign In…") { signingIn = true }
                }
            }
        }
        .sheet(isPresented: $signingIn) { PinterestSignInSheet(downloader: downloader) }
        if downloader.username != nil {
            LabeledContent("Pictures") {
                HStack {
                    Text(status).foregroundStyle(downloader.problem == nil ? .secondary : Color.red)
                    Button(downloader.checking ? "Checking…" : "Check Now") { Task { await downloader.check() } }
                        .disabled(downloader.checking)
                }
            }
        }
    }

    private var status: String {
        if let problem = downloader.problem { return problem }
        let count = folder.map { PinterestDownloader.pictures(in: $0).count } ?? 0
        guard let date = downloader.lastChecked else { return "\(count)" }
        return "\(count) · checked \(date.formatted(.relative(presentation: .named)))"
    }
}
