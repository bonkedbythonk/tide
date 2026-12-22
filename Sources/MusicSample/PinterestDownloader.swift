import SwiftUI
import WebKit

/// A pin with a full-size image.
struct BoardPin: Equatable {
    let id: String
    let imageURL: URL
    let width: Int?
    let height: Int?
}

/// Pinterest's internal web endpoints (`/resource/<Name>/get/`), as pinterest.com itself uses
/// them; the same ones Pinstill uses. Undocumented: if Pinterest changes them, this breaks.
enum PinterestFeed {
    static let headers = [
        "Accept": "application/json",
        "X-Requested-With": "XMLHttpRequest",
        // Requests without it get 403.
        "X-Pinterest-PWS-Handler": "www/index.js",
    ]

    static func boardOptions(boardID: String, bookmark: String?) -> [String: Any] {
        var options: [String: Any] = ["board_id": boardID, "page_size": 25, "field_set_key": "react_grid_pin"]
        if let bookmark { options["bookmarks"] = [bookmark] }
        return options
    }

    /// "More like this" under a pin on pinterest.com.
    static func relatedOptions(pinID: String) -> [String: Any] {
        ["pin_id": pinID, "context_pin_ids": [String](), "page_size": 12, "search_query": "",
         "source": "deep_linking", "top_level_source": "deep_linking", "top_level_source_depth": 1, "is_pdp": false]
    }

    /// Image pins with an original image; ads, videos and stories are left out.
    static func parse(_ data: Data) throws -> (pins: [BoardPin], bookmark: String?) {
        let response = try JSONDecoder().decode(Envelope.self, from: data).resource_response
        let pins = (response.data ?? []).compactMap(\.value).compactMap { item -> BoardPin? in
            guard item.type == "pin", item.is_promoted != true,
                  let orig = item.images?["orig"] ?? nil, let url = orig.url.flatMap(URL.init(string:)) else { return nil }
            return BoardPin(id: item.id, imageURL: url, width: orig.width, height: orig.height)
        }
        let bookmark = response.bookmark.flatMap { $0.isEmpty || $0 == "-end-" ? nil : $0 }
        return (pins, bookmark)
    }

    /// Whether filling a 16:10 window keeps at least 60% of the picture (Pinstill's rule).
    /// Unknown sizes pass.
    static func fitsWindow(_ pin: BoardPin) -> Bool {
        guard let w = pin.width, let h = pin.height, w > 0, h > 0 else { return true }
        let ratio = Double(w) / Double(h) / 1.6
        return min(ratio, 1 / ratio) >= 0.6
    }

    /// The 1200 px wide copy: plenty behind a blurred, darkened window.
    static func smaller(_ url: URL) -> URL {
        URL(string: url.absoluteString.replacingOccurrences(of: #"pinimg\.com/[^/]+/"#, with: "pinimg.com/1200x/",
                                                           options: .regularExpression)) ?? url
    }

    private struct Envelope: Decodable {
        struct Response: Decodable {
            let data: [Lossy]?
            let bookmark: String?
        }
        let resource_response: Response
    }

    /// One odd item shouldn't fail the whole page.
    private struct Lossy: Decodable {
        let value: Item?
        init(from decoder: Decoder) throws { value = try? Item(from: decoder) }
    }

    private struct Item: Decodable {
        struct Image: Decodable { let url: String?; let width: Int?; let height: Int? }
        let id: String
        let type: String?
        let is_promoted: Bool?
        let images: [String: Image?]?
    }
}

/// Keeps each board's folder in Application Support filled: the board's own pins, plus
/// Pinterest's "more like this" pins so new pictures arrive without pinning anything.
/// Signs in through a hidden pinterest.com web view and runs Pinterest's own `fetch`
/// inside it, so no cookies are copied out.
@Observable final class PinterestDownloader {
    static let keep = 150
    static let relatedPerCheck = 12
    static let checkEvery: TimeInterval = 6 * 3600

    private(set) var username = Prefs.string("pinterestUser").flatMap { $0.isEmpty ? nil : $0 }
    private(set) var checking = false
    private(set) var lastChecked = UserDefaults.standard.object(forKey: "pinterestChecked") as? Date
    private(set) var problem: String?
    /// Called after a check added pictures.
    @ObservationIgnored var onNewPictures: (() -> Void)?
    @ObservationIgnored var boardIDs: () -> [String] = { [] }
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored @MainActor private lazy var session = PinterestSession()

    static func folder(for boardID: String) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "\(AppFiles.folder)/wallpapers/\(boardID.filter { $0.isLetter || $0.isNumber })", directoryHint: .isDirectory)
    }

    static func pictures(in folder: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { ["jpg", "jpeg", "png", "heic", "webp"].contains($0.pathExtension.lowercased()) }
    }

    /// A check now, then every `checkEvery`.
    func start() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: Self.checkEvery, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.check() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        Task { @MainActor in await check() }
    }

    @MainActor var webView: WKWebView { session.webView }

    @MainActor func showLogin() { session.webView.load(URLRequest(url: URL(string: "https://www.pinterest.com/login/")!)) }

    /// Polled while the login sheet is open; true once logged in.
    @MainActor func checkLogin() async -> Bool {
        guard let name = try? await session.username() else { return false }
        username = name
        Prefs.set(name, "pinterestUser")
        session.leaveFeed()
        return true
    }

    @MainActor func signOut() async {
        await session.logOut()
        username = nil
        Prefs.set("", "pinterestUser")
    }

    @MainActor func check() async {
        guard username != nil, !checking else { return }
        checking = true
        defer { checking = false }
        var added = 0
        do {
            for id in boardIDs() { added += try await sync(boardID: id) }
            problem = nil
            lastChecked = .now
            Prefs.set(Date.now, "pinterestChecked")
        } catch PinterestSession.Failure.http(let status) where [401, 403].contains(status) {
            problem = "Pinterest signed you out. Sign in again."
        } catch {
            problem = "Couldn't reach Pinterest."
        }
        if added > 0 { onNewPictures?() }
    }

    /// Downloads the board's new pins and some related ones, then trims the folder to `keep`.
    /// Returns how many pictures were added.
    @MainActor private func sync(boardID: String) async throws -> Int {
        let folder = Self.folder(for: boardID)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Every pin handled once (downloaded, skipped or trimmed away), so none comes back.
        let seenKey = "pinterest-seen-" + boardID
        var seen = Set(DiskCache.load([String].self, seenKey) ?? [])
        var added = 0

        var boardPins: [BoardPin] = [], bookmark: String?
        repeat {
            let page = try PinterestFeed.parse(await session.resource("BoardFeedResource",
                options: PinterestFeed.boardOptions(boardID: boardID, bookmark: bookmark)))
            boardPins += page.pins
            bookmark = page.bookmark
        } while bookmark != nil && boardPins.count < Self.keep

        for pin in boardPins.prefix(Self.keep) where !seen.contains(pin.id) {
            guard PinterestFeed.fitsWindow(pin) else { seen.insert(pin.id); continue }
            // A failed download stays unseen, so the next check tries again.
            if await download(pin, to: folder, prefix: "board") { seen.insert(pin.id); added += 1 }
        }

        // Related pins fail soft: the board's own pins still count if this call stops working.
        var related = 0
        for seed in boardPins.shuffled().prefix(3) where related < Self.relatedPerCheck {
            guard let data = try? await session.resource("RelatedModulesResource", options: PinterestFeed.relatedOptions(pinID: seed.id)),
                  let page = try? PinterestFeed.parse(data) else { continue }
            for pin in page.pins where related < Self.relatedPerCheck && !seen.contains(pin.id) {
                guard PinterestFeed.fitsWindow(pin) else { seen.insert(pin.id); continue }
                if await download(pin, to: folder, prefix: "related") { seen.insert(pin.id); related += 1 }
            }
        }

        DiskCache.save(Array(seen), seenKey)
        trim(folder)
        return added + related
    }

    @MainActor private func download(_ pin: BoardPin, to folder: URL, prefix: String) async -> Bool {
        for url in [PinterestFeed.smaller(pin.imageURL), pin.imageURL] {
            guard let (tmp, response) = try? await URLSession.shared.download(from: url),
                  (response as? HTTPURLResponse)?.statusCode == 200 else { continue }
            let ext = url.pathExtension.isEmpty ? "jpg" : url.pathExtension
            let dest = folder.appending(path: "\(prefix)-\(pin.id).\(ext)")
            try? FileManager.default.removeItem(at: dest)
            if (try? FileManager.default.moveItem(at: tmp, to: dest)) != nil { return true }
        }
        return false
    }

    /// Over `keep`, the oldest related pictures go first, then the oldest board pictures.
    @MainActor private func trim(_ folder: URL) {
        let files = Self.pictures(in: folder)
        guard files.count > Self.keep else { return }
        func date(_ url: URL) -> Date { (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast }
        let order = files.sorted {
            let a = $0.lastPathComponent.hasPrefix("board-"), b = $1.lastPathComponent.hasPrefix("board-")
            return a != b ? !a : date($0) < date($1)
        }
        for file in order.prefix(files.count - Self.keep) { try? FileManager.default.removeItem(at: file) }
    }
}

/// A pinterest.com web view with its own cookie store, kept apart from YouTube's so signing
/// out of one leaves the other alone.
@MainActor final class PinterestSession: NSObject, WKNavigationDelegate {
    enum Failure: Error { case http(Int), badResult }

    let webView: WKWebView
    private var waiters: [CheckedContinuation<Void, Error>] = []
    private static let store = UUID(uuidString: "6A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D")!

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = WKWebsiteDataStore(forIdentifier: Self.store)
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 520, height: 700), configuration: config)
        // Pinterest serves a lesser page to unknown embedded browsers.
        webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/19.0 Safari/605.1.15"
        super.init()
        webView.navigationDelegate = self
    }

    /// Any pinterest.com page lets the in-page `fetch` use the session. robots.txt is the
    /// lightest one and, unlike the home page, shows no feed.
    private static let blankPage = URL(string: "https://www.pinterest.com/robots.txt")!

    /// Pinterest opens the home feed after logging in; don't sit on it.
    func leaveFeed() { webView.load(URLRequest(url: Self.blankPage)) }

    func username() async throws -> String? {
        struct Settings: Decodable {
            struct Response: Decodable { struct D: Decodable { let username: String? }; let data: D? }
            let resource_response: Response
        }
        let data = try await resource("UserSettingsResource", options: [:])
        return (try? JSONDecoder().decode(Settings.self, from: data))?.resource_response.data?.username
    }

    func logOut() async {
        let store = webView.configuration.websiteDataStore
        let records = await store.dataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes())
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), for: records)
        webView.load(URLRequest(url: Self.blankPage))
    }

    func resource(_ name: String, options: [String: Any]) async throws -> Data {
        if !(webView.url?.host()?.hasSuffix("pinterest.com") ?? false) || webView.isLoading {
            if !webView.isLoading { webView.load(URLRequest(url: Self.blankPage)) }
            try await withCheckedThrowingContinuation { waiters.append($0) }
        }
        let script = """
            const url = `/resource/${name}/get/?data=${encodeURIComponent(JSON.stringify({ options }))}`;
            const response = await fetch(url, { headers, credentials: "include" });
            return { status: response.status, body: await response.text() };
            """
        let result = try await webView.callAsyncJavaScript(
            script, arguments: ["name": name, "options": options, "headers": PinterestFeed.headers],
            in: nil, contentWorld: .defaultClient)
        guard let dict = result as? [String: Any], let status = (dict["status"] as? NSNumber)?.intValue,
              let body = dict["body"] as? String else { throw Failure.badResult }
        guard status == 200 else { throw Failure.http(status) }
        return Data(body.utf8)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { resume(nil) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { resume(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { resume(error) }

    private func resume(_ error: Error?) {
        // A load replaced by a redirect reports "cancelled"; wait for the next one.
        if let error = error as? URLError, error.code == .cancelled { return }
        let pending = waiters
        waiters.removeAll()
        for w in pending { if let error { w.resume(throwing: error) } else { w.resume() } }
    }
}

/// Pinterest's own login page. Tide never sees the password; it keeps only the session cookie.
struct PinterestSignInSheet: View {
    let downloader: PinterestDownloader
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Sign in to Pinterest").font(.headline)
                Spacer()
                Button("Cancel") { dismiss() }
            }
            .padding(12)
            Divider()
            WebViewHost(webView: downloader.webView)
        }
        .frame(width: 520, height: 700)
        .onAppear { downloader.showLogin() }
        .task {
            // Some logins finish without a page load, so check every few seconds.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                if await downloader.checkLogin() {
                    // Not tied to this sheet's task, which ends when it closes.
                    Task { await downloader.check() }
                    dismiss()
                    return
                }
            }
        }
    }
}

/// Shows an existing web view (the downloader's), keeping it alive between sheets.
private struct WebViewHost: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        attach(to: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        if webView.superview !== container { attach(to: container) }
    }

    private func attach(to container: NSView) {
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = true
        webView.autoresizingMask = [.width, .height]
        webView.frame = container.bounds
        container.addSubview(webView)
    }
}
