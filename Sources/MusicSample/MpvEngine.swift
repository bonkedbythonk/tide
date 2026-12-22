import AppKit
import Libmpv
import QuartzCore

/// The layer mpv draws video into (MPVKit's moltenvk context takes it as `wid`).
/// MoltenVK briefly sets the drawable to 1x1 during a resize; refusing that keeps
/// the picture from flickering or sticking at 1x1 (MPVKit's own workaround).
final class MpvMetalLayer: CAMetalLayer {
    override var drawableSize: CGSize {
        get { super.drawableSize }
        set { if newValue.width > 1, newValue.height > 1 { super.drawableSize = newValue } }
    }
}

/// Layer-hosting view for the video. It only keeps the drawable size in step
/// with its bounds; mpv does the drawing.
final class MpvMetalView: NSView {
    let metalLayer = MpvMetalLayer()
    var onDrawableSizeChanged: ((CGSize) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        metalLayer.backgroundColor = NSColor.black.cgColor
        metalLayer.contentsScale = 2
        // mpv can draw a frame at the old size while the stage changes shape (a square
        // cover becoming a wide video); clipped, it never spills over the controls.
        metalLayer.masksToBounds = true
        layer = metalLayer
        wantsLayer = true
        clipsToBounds = true
    }

    required init?(coder: NSCoder) { fatalError("unused") }

    override func layout() {
        super.layout()
        syncDrawableSize()
    }

    // Moving between fullscreen, Now Playing and the mini player resizes the view
    // without a layout pass; without this mpv kept drawing at the old size.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        syncDrawableSize()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncDrawableSize()
    }

    private func syncDrawableSize() {
        let scale = window?.backingScaleFactor ?? 2
        metalLayer.contentsScale = scale
        metalLayer.frame = bounds
        let target = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        guard target.width > 1, target.height > 1, metalLayer.drawableSize != target else { return }
        metalLayer.drawableSize = target
        onDrawableSizeChanged?(target)
    }
}

/// One libmpv instance for the whole app: audio always, video into `videoView`
/// when the current track plays as a music video.
final class MpvEngine {
    let videoView = MpvMetalView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))

    var onTime: ((Double) -> Void)?
    var onDuration: ((Double) -> Void)?
    var onVideoAspect: ((Double) -> Void)?
    var onPause: ((Bool) -> Void)?
    var onBuffering: ((Bool) -> Void)?
    var onEnded: (() -> Void)?
    var onFileLoaded: (() -> Void)?
    var onError: ((String) -> Void)?

    private var mpv: OpaquePointer?
    private var pictureWidth = 0
    private var pictureHeight = 0
    private var nudgeRestore: DispatchWorkItem?
    /// Black bands baked into the video, cropped off: the picture's shape without them.
    private var barsAspect: Double?
    private var barsChecked = false
    /// The low-end EQ smart transitions swap the bass with: nil until the first file
    /// has loaded, then whether mpv accepted it.
    private(set) var hasBassFilter: Bool?
    /// Bands that act as shelves (the build's ffmpeg has no shelf or pass filters, so no
    /// lowpass either): three for the bass (about 30-220 Hz), three for the highs (about
    /// 2-16 kHz). They sit at 0 dB until a transition moves them. Between them, one band
    /// per octave from 500 Hz to 14 kHz that `setFilter` cuts together, a low-pass sweeping down.
    private static let passHz = [500.0, 1000, 2000, 4000, 8000, 14000]
    private static let bassFilter = "@bass:lavfi=[equalizer=f=50:t=o:w=2:g=0,equalizer=f=100:t=o:w=1.8:g=0,equalizer=f=180:t=o:w=1.5:g=0],"
        + passHz.enumerated().map { "@lp\($0.offset):lavfi=[equalizer=f=\(Int($0.element)):t=o:w=1.2:g=0]," }.joined()
        + "@highs:lavfi=[equalizer=f=7000:t=o:w=1.5:g=0,equalizer=f=11000:t=o:w=1.5:g=0,equalizer=f=15000:t=o:w=1.5:g=0]"

    /// Before the level reading: catches the peaks two songs summed can reach, and
    /// loudness-matched or EQ-boosted ones, which would clip. Does nothing under 0.95.
    private static let limiterFilter = "@limit:lavfi=[alimiter=limit=0.95:attack=5:release=80:level=0]"

    /// Last in the chain: EBU R128 loudness measured on what plays, passed through
    /// unchanged. Its momentary reading is read back from the filter's metadata.
    private static let levelFilter = "@lvl:lavfi=[ebur128=metadata=1]"
    private var hasLevelFilter = true
    private var hasLimiter = false

    /// Momentary loudness in LUFS (about -70 quiet, -10 loud), nil without the filter.
    func loudness() -> Double? {
        guard hasBassFilter == true, hasLevelFilter, let text = getString("af-metadata/lvl/lavfi.r128.M") else { return nil }
        return Double(text)
    }

    init() {
        guard let handle = mpv_create() else { return }
        var wid = Int64(Int(bitPattern: Unmanaged.passUnretained(videoView.metalLayer).toOpaque()))
        mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &wid)
        let options: [(String, String)] = [
            ("vo", "gpu-next"), ("gpu-api", "vulkan"), ("gpu-context", "moltenvk"),
            ("hwdec", "videotoolbox"),
            // Fill the frame, cropping a sliver, rather than adding thin black bars when
            // the picture's shape is a hair off the frame's.
            ("panscan", "1.0"),
            ("input-default-bindings", "no"), ("input-cursor", "no"),
            ("input-vo-keyboard", "no"), ("input-media-keys", "no"),
            ("osc", "no"), ("osd-level", "0"),
            ("idle", "yes"), ("keep-open", "no"), ("ytdl", "no"),
            ("cache", "yes"), ("demuxer-max-bytes", "64M"), ("demuxer-readahead-secs", "20"),
            ("audio-display", "no"), ("terminal", "yes"), ("msg-level", "all=warn"),
        ]
        for (k, v) in options { mpv_set_option_string(handle, k, v) }
        // From anicat: on macOS 27, mpv 0.41's CoreAudio output fails to start with
        // planar audio and then crashes on the next device change. Interleaved float
        // stereo makes it start.
        if ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 {
            mpv_set_option_string(handle, "audio-format", "float")
            mpv_set_option_string(handle, "audio-channels", "stereo")
        }
        guard mpv_initialize(handle) >= 0 else {
            mpv_destroy(handle)
            return
        }
        mpv = handle
        mpv_observe_property(handle, 1, "time-pos", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 2, "duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, 3, "pause", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, 4, "paused-for-cache", MPV_FORMAT_FLAG)
        // The decoded picture's real size. Not "video-params/aspect": that follows
        // video-aspect-override, which the resize nudge changes, and sizing the stage
        // from it made a square picture resize back and forth forever.
        mpv_observe_property(handle, 5, "width", MPV_FORMAT_INT64)
        mpv_observe_property(handle, 6, "height", MPV_FORMAT_INT64)

        videoView.onDrawableSizeChanged = { [weak self] _ in self?.nudgeVideoSize() }

        let thread = Thread { [weak self] in self?.eventLoop(handle) }
        thread.name = "mpv events"
        thread.start()
    }

    var isAvailable: Bool { mpv != nil }

    /// Plays one track. `video` nil means audio only.
    /// `gainDb` lowers loud tracks to YouTube Music's level (0 = as mastered).
    func load(audio: URL, video: URL?, start: Double, paused: Bool, gainDb: Double) {
        set("vid", video == nil ? "no" : "auto")
        set("pause", paused ? "yes" : "no")
        set("volume-gain", String(format: "%.2f", gainDb))
        // YouTube serves video and audio as separate streams. Registering the audio
        // before loading makes mpv open both and start them together; adding it
        // after the video had loaded left the first seconds silent.
        command(["change-list", "audio-files", "clr", ""])
        if let video, video != audio {
            command(["change-list", "audio-files", "append", audio.absoluteString])
        }
        command(["loadfile", (video ?? audio).absoluteString, "replace", "-1", "start=\(start)"])
    }

    func stop() { command(["stop"]) }

    /// Adds the bass EQ once a file plays. Not at start-up: a filter mpv can't build
    /// there would leave every song silent; here mpv just refuses it.
    func installBassFilter() {
        guard hasBassFilter == nil else { return }
        hasLimiter = trySet("af", Self.bassFilter + "," + Self.limiterFilter + "," + Self.levelFilter)
        hasBassFilter = hasLimiter ? true : trySet("af", Self.bassFilter + "," + Self.levelFilter)
        if hasBassFilter != true {
            // A build without ebur128 still gets the EQ, just no levels.
            hasLevelFilter = false
            hasBassFilter = trySet("af", Self.bassFilter)
        }
        if hasBassFilter == true, !preset.isEmpty { applyPreset() }
    }

    /// The listener's EQ preset (ffmpeg filters), after the transition bands. Changing
    /// it rebuilds the chain, which also puts those bands back at 0 dB.
    var preset = "" {
        didSet { if preset != oldValue, hasBassFilter == true { applyPreset() } }
    }

    private func applyPreset() {
        let chain = (preset.isEmpty ? Self.bassFilter : Self.bassFilter + ",@eq:lavfi=[\(preset)]")
            + (hasLimiter ? "," + Self.limiterFilter : "")
        let levels = hasLevelFilter ? "," + Self.levelFilter : ""
        if !trySet("af", chain + levels) { _ = trySet("af", Self.bassFilter + levels) }
    }

    /// Low end in dB: 0 is as mastered, -24 all but removes the bass.
    func setBass(_ db: Double) {
        guard hasBassFilter == true else { return }
        command(["af-command", "bass", "g", String(format: "%.1f", db), "equalizer"])
    }

    /// What each pass band is cut by now, in dB, so a sweep only sends what moved.
    private var passCuts = [Double](repeating: 0, count: MpvEngine.passHz.count)

    /// The low-pass filter, 0 open to 1 closed: a band an octave or more over the
    /// cutoff is cut by 36 dB, one at the cutoff by half, one an octave under not at all.
    func setFilter(_ amount: Double) {
        guard hasBassFilter == true else { return }
        let cutoff = TransitionPlan.cutoff(amount)
        for (i, hz) in Self.passHz.enumerated() {
            let t = min(1, max(-1, log2(hz / cutoff)))
            let cut = (-36 * (t + 1)).rounded() / 2
            guard cut != passCuts[i] else { continue }
            passCuts[i] = cut
            command(["af-command", "lp\(i)", "g", String(format: "%.1f", cut), "equalizer"])
        }
    }

    /// High end in dB, for a transition's filter sweep: 0 as mastered, -18 muffled.
    func setHighs(_ db: Double) {
        guard hasBassFilter == true else { return }
        command(["af-command", "highs", "g", String(format: "%.1f", db), "equalizer"])
    }

    /// What a transition changed back to normal: speed, bass, filter and highs.
    func resetTransition() {
        set("speed", "1")
        setBass(0)
        setFilter(0)
        setHighs(0)
    }

    func double(_ property: String) -> Double? {
        guard let mpv else { return nil }
        var value = 0.0
        return mpv_get_property(mpv, property, MPV_FORMAT_DOUBLE, &value) >= 0 ? value : nil
    }

    /// Puts a video picture on the track that's already playing; the audio carries on.
    func addVideo(_ url: URL) {
        set("vid", "auto")
        // Async: video-add opens the stream before returning, which held up the
        // whole window while it connected.
        command(["video-add", url.absoluteString, "select"], async: true)
    }

    func hideVideo() { set("vid", "no") }
    /// Redraws the picture into the layer, e.g. after the window was hidden for long.
    func refreshVideo() { nudgeVideoSize() }
    func seek(_ seconds: Double) { command(["seek", String(seconds), "absolute"]) }

    func set(_ property: String, _ value: String) {
        guard let mpv else { return }
        mpv_set_property_string(mpv, property, value)
    }

    /// False when mpv refuses, e.g. `ao-volume` while no audio output exists yet.
    func trySet(_ property: String, _ value: String) -> Bool {
        guard let mpv else { return false }
        return mpv_set_property_string(mpv, property, value) >= 0
    }

    func command(_ args: [String], async: Bool = false) {
        guard let mpv else { return }
        var cargs = args.map { strdup($0) } + [nil]
        defer { cargs.forEach { free($0) } }
        cargs.withUnsafeMutableBufferPointer { buffer in
            buffer.baseAddress!.withMemoryRebound(to: UnsafePointer<CChar>?.self, capacity: buffer.count) {
                _ = async ? mpv_command_async(mpv, 0, $0) : mpv_command(mpv, $0)
            }
        }
    }

    /// Some uploads are a wide picture inside a 4:3 frame with black bands above and
    /// below. mpv looks at the first seconds; bands it finds are cropped off and the
    /// stage takes the picture's real shape.
    private func cropBars() {
        barsChecked = true
        command(["vf", "add", "@bars:cropdetect=limit=24/255:round=2:reset=0"])
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.barsChecked, self.pictureWidth > 0, self.pictureHeight > 0 else { return }
            let value = { (key: String) in self.getString("vf-metadata/bars/lavfi.cropdetect.\(key)").flatMap { Int($0) } }
            let found = (value("w"), value("h"), value("x"), value("y"))
            self.command(["vf", "remove", "@bars"])
            guard let w = found.0, let h = found.1, let x = found.2, let y = found.3 else { return }
            let keepW = Double(w) / Double(self.pictureWidth), keepH = Double(h) / Double(self.pictureHeight)
            // Only clear bands: a thin dark edge is left alone, and an opening far smaller
            // than the frame (a dark opening scene) isn't trusted.
            guard min(keepW, keepH) < 0.95, keepW > 0.5, keepH > 0.5 else { return }
            self.set("video-crop", "\(w)x\(h)+\(x)+\(y)")
            self.barsAspect = Double(w) / Double(h)
            self.onVideoAspect?(Double(w) / Double(h))
        }
    }

    private func resetBars() {
        if barsChecked { command(["vf", "remove", "@bars"]) }
        set("video-crop", "")
        barsAspect = nil
        barsChecked = false
    }

    /// mpv's moltenvk context only re-reads the layer size when the video
    /// reconfigures, so after a resize nudge the aspect override to force one
    /// (anicat's fix, simplified).
    private func nudgeVideoSize() {
        guard let mpv else { return }
        nudgeRestore?.cancel()
        // A hair off the picture's own shape, so the nudge itself doesn't show (a fixed
        // 16:9 briefly squeezed 4:3 and square videos). mpv applies it before any crop.
        let aspect = pictureHeight > 0 ? Double(pictureWidth) / Double(pictureHeight) : 16.0 / 9
        mpv_set_property_string(mpv, "video-aspect-override", String(format: "%.4f", aspect * 1.001))
        let paused = (getString("pause") == "yes")
        let restore = DispatchWorkItem { [weak self] in self?.set("video-aspect-override", "-2") }
        nudgeRestore = restore
        DispatchQueue.main.asyncAfter(deadline: .now() + (paused ? 2 : 0.3), execute: restore)
    }

    private func getString(_ property: String) -> String? {
        guard let mpv, let c = mpv_get_property_string(mpv, property) else { return nil }
        defer { mpv_free(c) }
        return String(cString: c)
    }

    private func eventLoop(_ handle: OpaquePointer) {
        while true {
            guard let event = mpv_wait_event(handle, -1)?.pointee else { continue }
            switch event.event_id {
            case MPV_EVENT_SHUTDOWN:
                return
            case MPV_EVENT_PROPERTY_CHANGE:
                guard let p = event.data?.assumingMemoryBound(to: mpv_event_property.self).pointee,
                      let data = p.data else { continue }
                let name = String(cString: p.name)
                if p.format == MPV_FORMAT_INT64 {
                    let value = Int(data.assumingMemoryBound(to: Int64.self).pointee)
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        if name == "width" { self.pictureWidth = value } else { self.pictureHeight = value }
                        if self.pictureWidth > 0, self.pictureHeight > 0 {
                            self.onVideoAspect?(self.barsAspect ?? Double(self.pictureWidth) / Double(self.pictureHeight))
                            if !self.barsChecked { self.cropBars() }
                        }
                    }
                } else if p.format == MPV_FORMAT_DOUBLE {
                    let value = data.assumingMemoryBound(to: Double.self).pointee
                    DispatchQueue.main.async { [weak self] in
                        if name == "time-pos" { self?.onTime?(value) } else { self?.onDuration?(value) }
                    }
                } else if p.format == MPV_FORMAT_FLAG {
                    let value = data.assumingMemoryBound(to: Int32.self).pointee != 0
                    DispatchQueue.main.async { [weak self] in
                        if name == "pause" { self?.onPause?(value) } else { self?.onBuffering?(value) }
                    }
                }
            case MPV_EVENT_FILE_LOADED:
                DispatchQueue.main.async { [weak self] in
                    self?.resetBars()
                    self?.installBassFilter()
                    self?.onFileLoaded?()
                }
            case MPV_EVENT_END_FILE:
                guard let end = event.data?.assumingMemoryBound(to: mpv_event_end_file.self).pointee else { continue }
                if end.reason == MPV_END_FILE_REASON_EOF {
                    DispatchQueue.main.async { [weak self] in self?.onEnded?() }
                } else if end.reason == MPV_END_FILE_REASON_ERROR {
                    let message = String(cString: mpv_error_string(end.error))
                    DispatchQueue.main.async { [weak self] in self?.onError?(message) }
                }
            default:
                continue
            }
        }
    }
}
