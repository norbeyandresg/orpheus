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
        }

        Settings {
            SettingsView(store: store)
                .preferredColorScheme(.dark)
                .tint(OrpheusTheme.cyan)
        }
    }
}
