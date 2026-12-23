import SwiftUI
import WebKit

/// What Tide needs before it can play: its player and your sign-in. Shown in place of
/// the pages until both are there, so also when you sign out or a tool goes missing.
struct SetupView: View {
    @Environment(Library.self) private var library
    @Environment(ToolStore.self) private var tools
    @State private var signingIn = false

    private var signedIn: Bool { library.state != .signedOut }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Set up Tide").font(.system(size: 30, weight: .bold))
            Text("Two things and you're listening.")
                .foregroundStyle(.secondary)
                .padding(.top, 4)
                .padding(.bottom, 24)
            Divider()
            playerRow
            Divider()
            SetupRow(symbol: "person.crop.circle", title: "YouTube Music account", done: signedIn,
                     detail: signedIn ? "Signed in" : "You sign in on Google's own page. Your sign-in stays on this Mac.") {
                if !signedIn {
                    Button("Sign In") { signingIn = true }
                        .buttonStyle(PillButtonStyle(prominent: tools.state == .ready))
                }
            }
            Divider()
            SetupRow(symbol: "sparkles", title: "Automatic mixes", done: AudioClip.ffmpeg != nil,
                     detail: AudioClip.ffmpeg != nil ? "ffmpeg found. Choose Auto under Transitions in Settings."
                                                     : "Optional, and needs ffmpeg. See Transitions in Settings.") {
                if AudioClip.ffmpeg == nil { Text("Later").foregroundStyle(.secondary) }
            }
            Divider()
            Text("Tide is an unofficial app, not made by Google or YouTube.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 16)
        }
        .frame(maxWidth: 520)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $signingIn) {
            SignInSheet {
                signingIn = false
                Task { await library.start() }
            }
        }
    }

    @ViewBuilder private var playerRow: some View {
        switch tools.state {
        case .ready:
            SetupRow(symbol: "play.circle", title: "Player", done: true, detail: "Ready") {}
        case .missing:
            SetupRow(symbol: "play.circle", title: "Player",
                     detail: "Tide plays through yt-dlp and deno. It gets both from their official GitHub pages, about 95 MB.") {
                Button("Download") { Task { await tools.install() } }.buttonStyle(PillButtonStyle(prominent: true))
            }
        case .installing(let part):
            SetupRow(symbol: "play.circle", title: "Player", detail: part < 1 ? "Downloading…" : "Checking…") {
                ProgressView(value: part).frame(width: 120)
            }
        case .failed(let reason):
            SetupRow(symbol: "exclamationmark.triangle", title: "Player", detail: reason) {
                Button("Try Again") { Task { await tools.install() } }.buttonStyle(PillButtonStyle(prominent: true))
            }
        }
    }
}

private struct SetupRow<Action: View>: View {
    let symbol: String
    let title: String
    var done = false
    let detail: String
    @ViewBuilder let action: Action

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: done ? "checkmark.circle.fill" : symbol)
                .font(.title2)
                .foregroundStyle(done ? Color.green : Color.secondary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 16)
            action
        }
        .padding(.vertical, 16)
    }
}

/// Google's own login page in a web view. The app only keeps the resulting cookies.
struct SignInSheet: View {
    @Environment(\.dismiss) private var dismiss
    let signedIn: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Sign in to YouTube Music").font(.headline)
                Spacer()
                Button("Cancel") { dismiss() }
            }
            .padding(12)
            Divider()
            SignInWebView(signedIn: signedIn)
        }
        .frame(width: 520, height: 700)
    }
}

struct SignInWebView: NSViewRepresentable {
    let signedIn: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(signedIn: signedIn) }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let view = WKWebView(frame: .zero, configuration: config)
        view.customUserAgent = YTClient.userAgent
        view.navigationDelegate = context.coordinator
        let url = "https://accounts.google.com/ServiceLogin?service=youtube&continue=https%3A%2F%2Fmusic.youtube.com%2F"
        view.load(URLRequest(url: URL(string: url)!))
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        let signedIn: () -> Void
        private var done = false

        init(signedIn: @escaping () -> Void) { self.signedIn = signedIn }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard !done, webView.url?.host == "music.youtube.com" else { return }
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
                guard let self, !self.done,
                      cookies.contains(where: { $0.name == "SAPISID" && $0.domain.hasSuffix("youtube.com") }) else { return }
                self.done = true
                DispatchQueue.main.async { self.signedIn() }
            }
        }
    }
}
