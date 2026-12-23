import CryptoKit
import Foundation

/// The programs Tide plays through. A Homebrew copy is used when there is one; otherwise
/// Tide downloads the official build into its own folder and keeps it up to date.
enum Tool: String, CaseIterable {
    case ytdlp = "yt-dlp"
    /// Solves YouTube's JavaScript challenge for yt-dlp.
    case deno

    private var repo: String { self == .ytdlp ? "yt-dlp/yt-dlp" : "denoland/deno" }
    private var asset: String { self == .ytdlp ? "yt-dlp_macos.zip" : "deno-aarch64-apple-darwin.zip" }
    private var sums: String { self == .ytdlp ? "SHA2-256SUMS" : asset + ".sha256sum" }
    private var binary: String { self == .ytdlp ? "yt-dlp_macos" : "deno" }
    /// Rough share of the whole download, for the progress bar.
    var share: Double { self == .ytdlp ? 0.58 : 0.42 }

    /// `-ignoreHomebrew YES` as a launch argument: behave as on a Mac without Homebrew.
    static let homebrew: URL? = UserDefaults.standard.bool(forKey: "ignoreHomebrew")
        ? nil : URL(fileURLWithPath: "/opt/homebrew")

    static let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(AppFiles.folder, isDirectory: true)
        .appendingPathComponent("tools", isDirectory: true)

    /// PATH for yt-dlp, which looks for deno on it.
    static var searchPath: String {
        let own = allCases.compactMap { $0.installed()?.deletingLastPathComponent().path }
        return ((homebrew.map { [$0.appendingPathComponent("bin").path] } ?? []) + own + ["/usr/bin", "/bin"])
            .joined(separator: ":")
    }

    var inHomebrew: URL? {
        guard let url = Self.homebrew?.appendingPathComponent("bin/" + rawValue),
              FileManager.default.isExecutableFile(atPath: url.path) else { return nil }
        return url
    }

    /// Looked up every time: setup or an update can add one while Tide runs.
    var executable: URL? { inHomebrew ?? installed() }

    // MARK: Tide's own copies, in <folder>/<tool>-<version>/

    private func versions(in folder: URL) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasPrefix(rawValue + "-") }.map { String($0.dropFirst(rawValue.count + 1)) }
            .sorted { $0.compare($1, options: .numeric) == .orderedAscending }
    }

    func installedVersion(in folder: URL = Tool.folder) -> String? { versions(in: folder).last }

    func installed(in folder: URL = Tool.folder) -> URL? {
        installedVersion(in: folder).map { folder.appendingPathComponent("\(rawValue)-\($0)/\(binary)") }
    }

    /// Only at launch: a running yt-dlp loads files from its folder as it goes.
    func removeOldVersions(in folder: URL = Tool.folder) {
        for version in versions(in: folder).dropLast() {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent("\(rawValue)-\(version)"))
        }
        // Left behind when Tide quit in the middle of a download.
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(".new-") {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    struct InstallError: LocalizedError { let errorDescription: String? }

    /// The newest release's tag, from where GitHub's "latest" page leads.
    func latestVersion() async throws -> String {
        var request = URLRequest(url: URL(string: "https://github.com/\(repo)/releases/latest")!)
        request.httpMethod = "HEAD"
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let url = response.url, url.path.contains("/releases/tag/") else {
            throw InstallError(errorDescription: "Couldn't find the latest \(rawValue) on GitHub.")
        }
        return url.lastPathComponent
    }

    func install(_ version: String, progress: @escaping @Sendable (Double) -> Void) async throws {
        let base = URL(string: "https://github.com/\(repo)/releases/download/\(version)")!
        try await install(version, from: base, in: Self.folder, progress: progress)
    }

    /// Downloads, checks against the release's checksum, unpacks and tries it before it
    /// counts as installed, so a failure leaves the version before in use.
    func install(_ version: String, from base: URL, in folder: URL,
                 progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        let files = FileManager.default
        let (list, _) = try await URLSession.shared.data(from: base.appendingPathComponent(sums))
        guard let expected = Self.checksum(of: asset, in: String(decoding: list, as: UTF8.self)) else {
            throw InstallError(errorDescription: "GitHub has no checksum for \(asset).")
        }
        let (zip, _) = try await URLSession.shared.download(from: base.appendingPathComponent(asset),
                                                            delegate: DownloadProgress(progress))
        defer { try? files.removeItem(at: zip) }
        let digest = SHA256.hash(data: try Data(contentsOf: zip, options: .mappedIfSafe))
        guard digest.map({ String(format: "%02x", $0) }).joined() == expected else {
            throw InstallError(errorDescription: "The \(rawValue) download doesn't match its checksum, so it wasn't used.")
        }

        // Beside its final place, so the move at the end can't stop halfway.
        let fresh = folder.appendingPathComponent(".new-" + UUID().uuidString)
        try files.createDirectory(at: fresh, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: fresh) }
        guard await Self.run("/usr/bin/ditto", ["-x", "-k", zip.path, fresh.path]),
              await Self.run(fresh.appendingPathComponent(binary).path, ["--version"]) else {
            throw InstallError(errorDescription: "\(rawValue) was downloaded but doesn't start on this Mac.")
        }
        let place = folder.appendingPathComponent("\(rawValue)-\(version)")
        try? files.removeItem(at: place)
        try files.moveItem(at: fresh, to: place)
    }

    /// Lines of "<sha256>  <file name>".
    static func checksum(of name: String, in list: String) -> String? {
        for line in list.split(separator: "\n") {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            if parts.count == 2, parts[1] == name, parts[0].count == 64 { return parts[0].lowercased() }
        }
        return nil
    }

    private static func run(_ path: String, _ arguments: [String]) async -> Bool {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus == 0) }
            do { try process.run() } catch { continuation.resume(returning: false) }
        }
    }
}

private final class DownloadProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let report: @Sendable (Double) -> Void
    private var observation: NSKeyValueObservation?

    init(_ report: @escaping @Sendable (Double) -> Void) { self.report = report }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        observation = task.progress.observe(\.fractionCompleted) { [report] progress, _ in report(progress.fractionCompleted) }
    }
}

/// Whether Tide has what it needs to play, for the setup page, and keeping it current:
/// an old yt-dlp is the usual reason songs stop playing.
@MainActor @Observable final class ToolStore {
    enum State: Equatable { case missing, installing(Double), failed(String), ready }

    private(set) var state: State = Tool.allCases.allSatisfy { $0.executable != nil } ? .ready : .missing
    /// Homebrew copies with an update, which are yours to run.
    private(set) var outdated: [String] = []
    var command: String { "brew upgrade " + outdated.joined(separator: " ") }
    @ObservationIgnored private var done: [Tool: Double] = [:]

    func install() async {
        if case .installing = state { return }
        let missing = Tool.allCases.filter { $0.executable == nil }
        done = [:]
        state = .installing(0)
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for tool in missing {
                    group.addTask {
                        try await tool.install(try await tool.latestVersion()) { part in
                            Task { @MainActor in self.progressed(tool, part, of: missing) }
                        }
                    }
                }
                try await group.waitForAll()
            }
            state = .ready
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    private func progressed(_ tool: Tool, _ part: Double, of tools: [Tool]) {
        guard case .installing = state else { return }
        done[tool] = part
        state = .installing(tools.reduce(0) { $0 + $1.share * (done[$1] ?? 0) } / tools.reduce(0) { $0 + $1.share })
    }

    /// Updates Tide's own copies, and asks Homebrew about the ones it keeps.
    func update() async {
        for tool in Tool.allCases where tool.inHomebrew == nil {
            guard let current = tool.installedVersion(), let latest = try? await tool.latestVersion(),
                  current.compare(latest, options: .numeric) == .orderedAscending else { continue }
            do { try await tool.install(latest) { _ in } } catch {
                PlaybackLog.write("Couldn't update \(tool.rawValue): \(error.localizedDescription)")
            }
        }
        let brewed = Tool.allCases.filter { $0.inHomebrew != nil }.map(\.rawValue)
        outdated = brewed.isEmpty ? [] : await Task.detached(priority: .utility) { Self.askHomebrew(brewed) }.value
    }

    nonisolated private static func askHomebrew(_ tools: [String]) -> [String] {
        guard let brew = Tool.homebrew?.appendingPathComponent("bin/brew") else { return [] }
        let process = Process()
        process.executableURL = brew
        process.arguments = ["outdated", "--quiet"] + tools
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return [] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return parse(String(decoding: data, as: UTF8.self))
    }

    nonisolated static func parse(_ output: String) -> [String] {
        let lines = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        return Tool.allCases.map(\.rawValue).filter(lines.contains)
    }
}
