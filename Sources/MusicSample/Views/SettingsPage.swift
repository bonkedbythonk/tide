import QuickLook
import SwiftUI

/// Every setting in one page of the main window (⌘, or the gear in the sidebar).
struct SettingsPage: View {
    @Environment(Player.self) private var player
    @Environment(Library.self) private var library
    @Environment(Router.self) private var router
    @State private var noticesPreview: URL?

    /// Copied into Tide.app/Contents/Resources by run.sh; nil under `swift run`.
    private static let noticesURL = Bundle.main.url(forResource: "THIRD_PARTY_NOTICES", withExtension: "txt")

    var body: some View {
        @Bindable var player = player
        VStack(alignment: .leading, spacing: 0) {
            Text("Settings")
                .font(.system(size: 30, weight: .bold))
                .padding(.horizontal, 24)
                .padding(.top, 50)
            Form {
                Section("Playback") {
                    LabeledContent("Crossfade") {
                        HStack {
                            Slider(value: $player.crossfade, in: 0...12, step: 1)
                            Text(player.crossfade == 0 ? "Off" : "\(Int(player.crossfade)) s")
                                .monospacedDigit().frame(width: 34, alignment: .trailing)
                        }
                    }
                    .disabled(player.smartTransitions)
                    .help(player.smartTransitions ? "Smart transitions choose the crossfade" : "")
                    Toggle("Autoplay similar songs", isOn: $player.autoplay)
                    Toggle("Smooth transitions", isOn: $player.smoothTransitions)
                    Toggle("Match YouTube Music loudness", isOn: $player.matchLoudness)
                    Toggle("Show what's playing on Discord", isOn: $player.discordPresence)
                    Toggle("Add songs you play to your YouTube history", isOn: $player.addToHistory)
                    Picker("Video quality", selection: $player.videoQuality) {
                        ForEach([480, 720, 1080, 1440, 2160], id: \.self) { Text("\($0)p").tag($0) }
                    }
                }
                WallpaperSettings()
                AppleTVSettings()
                Section("Account") {
                    LabeledContent("Library") {
                        Button("Refresh") { Task { await library.refresh() } }
                    }
                    LabeledContent("YouTube Music") {
                        Button("Sign Out") { Task { await library.signOut() } }
                    }
                }
                Section("Help") {
                    LabeledContent("Keyboard shortcuts") {
                        Button("Show") { router.showShortcuts = true }
                    }
                }
                Section {
                    LabeledContent {
                        Button("View") { noticesPreview = Self.noticesURL }
                            .disabled(Self.noticesURL == nil)
                    } label: {
                        Text("Acknowledgements")
                        Text("The licenses of the libraries this app is built with, and where their source is.")
                    }
                } header: {
                    Text("Licenses")
                } footer: {
                    Text("Tide is free software under the GPL, version 3.")
                }
            }
            .quickLookPreview($noticesPreview)
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .frame(maxWidth: 640)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// Tide on Apple TV plays through this Mac while this is on.
private struct AppleTVSettings: View {
    @Environment(TVServer.self) private var server

    var body: some View {
        @Bindable var server = server
        Section {
            Toggle("Let Tide on Apple TV play through this Mac", isOn: $server.enabled)
            if server.enabled {
                LabeledContent("Pairing code") {
                    Text(server.code).font(.body.monospacedDigit()).textSelection(.enabled)
                }
            }
        } header: {
            Text("Apple TV")
        } footer: {
            Text(server.enabled
                 ? (server.status.isEmpty ? "Starting..." : server.status) + ". Enter the code on the TV the first time. Keep this Mac awake while you listen."
                 : "Apple TV uses this Mac's sign-in and yt-dlp, over your home network.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

