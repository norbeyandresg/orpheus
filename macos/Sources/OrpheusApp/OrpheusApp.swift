import AppKit
import SwiftUI

@main
struct OrpheusApp: App {
    @State private var store = AppStore()

    init() {
        if let url = Bundle.main.url(forResource: "logo", withExtension: "png"),
           let icon = NSImage(contentsOf: url) {
            NSApplication.shared.applicationIconImage = icon
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView(store: store)
                .frame(minWidth: 760, minHeight: 540)
                .preferredColorScheme(.dark)
                .tint(OrpheusTheme.cyan)
                .task {
                    await store.refreshState()
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1020, height: 680)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Refresh Library") {
                    Task { await store.refreshState() }
                }
                .keyboardShortcut("r", modifiers: .command)
            }

            CommandMenu("Playback") {
                Button(store.player.isPlaying ? "Pause" : "Play") {
                    store.player.togglePlayPause()
                }
                .keyboardShortcut("\\", modifiers: .command)
                .disabled(store.player.queue.isEmpty && store.playlists.allSatisfy { $0.downloadedCount == 0 })

                Button("Next Track") {
                    store.player.nextTrack()
                }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(store.player.queue.isEmpty)

                Button("Previous Track") {
                    store.player.previousTrack()
                }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(store.player.queue.isEmpty)

                Divider()

                Button(store.player.isShuffleEnabled ? "Disable Smart Shuffle" : "Enable Smart Shuffle") {
                    store.player.toggleShuffle()
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])

                Button("Reshuffle Up Next") {
                    store.player.reshuffleUpNext()
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(store.player.queue.count < 2)

                Button("Shuffle All Downloaded") {
                    let playable = store.playlists.filter { $0.downloadedCount > 0 }
                    store.player.playPlaylists(
                        playable,
                        libraryPath: store.libraryPath,
                        shuffle: true,
                        label: "All Playlists (\(playable.count))"
                    )
                }
                .disabled(store.playlists.allSatisfy { $0.downloadedCount == 0 })

                Divider()

                Button(store.player.showingNowPlaying ? "Minimize Now Playing" : "Show Now Playing") {
                    withAnimation(.easeOut(duration: 0.12)) {
                        store.player.showingNowPlaying.toggle()
                    }
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(store.player.currentTrack == nil)
            }
        }

        Settings {
            SettingsView(store: store)
                .preferredColorScheme(.dark)
                .tint(OrpheusTheme.cyan)
        }
    }
}
