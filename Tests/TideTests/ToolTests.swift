import CryptoKit
import Foundation
import Testing
@testable import MusicSample

/// Tide's own copies of its tools, installed from made-up releases on this Mac.
@Suite struct ToolTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tide-tools-\(UUID().uuidString)")

    /// A release folder: deno as a script that exits with `status`, zipped, and its checksum.
    private func release(status: Int = 0, tampered: Bool = false) throws -> URL {
        let files = FileManager.default
        let base = files.temporaryDirectory.appendingPathComponent("tide-release-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: base, withIntermediateDirectories: true)
        let script = base.appendingPathComponent("deno")
        try "#!/bin/sh\nexit \(status)\n".write(to: script, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let zip = base.appendingPathComponent("deno-aarch64-apple-darwin.zip")
        let ditto = try Process.run(URL(fileURLWithPath: "/usr/bin/ditto"), arguments: ["-c", "-k", script.path, zip.path])
        ditto.waitUntilExit()
        var hash = SHA256.hash(data: try Data(contentsOf: zip)).map { String(format: "%02x", $0) }.joined()
        if tampered { hash = String(hash.reversed()) }
        try "\(hash)  \(zip.lastPathComponent)\n".write(to: base.appendingPathComponent(zip.lastPathComponent + ".sha256sum"),
                                                        atomically: true, encoding: .utf8)
        return base
    }

    @Test func installsAndUpdates() async throws {
        #expect(Tool.deno.installed(in: folder) == nil)
        try await Tool.deno.install("v2.9.9", from: release(), in: folder)
        #expect(Tool.deno.installedVersion(in: folder) == "v2.9.9")
        try await Tool.deno.install("v2.9.10", from: release(), in: folder)
        // By number, not by letter: 10 comes after 9.
        #expect(Tool.deno.installedVersion(in: folder) == "v2.9.10")
        #expect(FileManager.default.isExecutableFile(atPath: try #require(Tool.deno.installed(in: folder)).path))
        Tool.deno.removeOldVersions(in: folder)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["deno-v2.9.10"])
    }

    @Test func badDownloadsLeaveTheOldVersion() async throws {
        try await Tool.deno.install("v1.0.0", from: release(), in: folder)
        await #expect(throws: Tool.InstallError.self) {
            try await Tool.deno.install("v2.0.0", from: release(tampered: true), in: folder)
        }
        await #expect(throws: Tool.InstallError.self) {
            try await Tool.deno.install("v3.0.0", from: release(status: 1), in: folder)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["deno-v1.0.0"])
    }

    @Test func checksumIsForTheExactFile() {
        let a = String(repeating: "a", count: 64), b = String(repeating: "b", count: 64)
        let list = "\(a)  yt-dlp_macos\n\(b)  yt-dlp_macos.zip\n"
        #expect(Tool.checksum(of: "yt-dlp_macos.zip", in: list) == b)
        #expect(Tool.checksum(of: "yt-dlp_macos", in: list) == a)
        #expect(Tool.checksum(of: "yt-dlp", in: list) == nil)
        #expect(Tool.checksum(of: "x", in: "<html>x</html>") == nil)
    }
}
