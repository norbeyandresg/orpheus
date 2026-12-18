import AppKit
import SwiftUI

struct SettingsView: View {
    @Bindable var store: AppStore

    var body: some View {
        TabView {
            EnvConfigTab(
                store: store,
                keys: [
                    "LIBRARY_PATH",
                    "PLAYLISTS_PATH",
                    "BEETS_PATH",
                    "BLENDS_PATH",
                    "DEVICES_PATH",
                ]
            )
            .tabItem {
                Label("Paths", systemImage: "folder")
            }

            IntegrationsSettingsTab(store: store)
                .tabItem {
                    Label("Integrations", systemImage: "link")
                }

            RuntimeSettingsTab(store: store)
                .tabItem {
                    Label("Runtime", systemImage: "gearshape")
                }
        }
        .frame(width: 660, height: 520)
    }
}

private struct EnvConfigTab: View {
    @Bindable var store: AppStore
    let keys: [String]

    @State private var drafts: [String: String] = [:]

    private var fields: [ConfigField] {
        keys.compactMap { key in store.config.first(where: { $0.key == key }) }
    }

    var body: some View {
        Form {
            Section {
                ForEach(fields) { field in
                    EnvFieldRow(
                        field: field,
                        text: Binding(
                            get: { drafts[field.key] ?? field.value },
                            set: { drafts[field.key] = $0 }
                        ),
                        onSave: { newVal in
                            Task {
                                await store.setConfigValue(key: field.key, value: newVal)
                                drafts.removeValue(forKey: field.key)
                            }
                        }
                    )
                }
            } footer: {
                if !store.envPath.isEmpty {
                    Text("Saved to \(store.envPath)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            syncDrafts()
        }
        .onChange(of: store.config) {
            syncDrafts()
        }
    }

    private func syncDrafts() {
        for field in fields where drafts[field.key] == nil {
            drafts[field.key] = field.value
        }
    }
}

private struct EnvFieldRow: View {
    let field: ConfigField
    @Binding var text: String
    let onSave: (String) -> Void

    private var isDirty: Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines) != field.value
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(field.label)
                    .font(.body.weight(.medium))
                Text(field.source == "env" ? ".env" : "default")
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(.quaternary, in: Capsule())
                    .foregroundStyle(.secondary)
                Spacer()
                if isDirty {
                    Button("Save") {
                        onSave(text)
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .help("Save \(field.key) to .env")
                }
            }

            HStack(spacing: 6) {
                TextField(field.key, text: $text)
                    .textFieldStyle(.roundedBorder)
                    .font(.callout.monospaced())
                if field.is_path {
                    Button("Choose…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = field.key != "BEETS_PATH"
                            && field.key != "BLENDS_PATH"
                            && field.key != "DEVICES_PATH"
                        panel.canChooseFiles = !panel.canChooseDirectories
                        panel.allowsMultipleSelection = false
                        if panel.runModal() == .OK, let url = panel.url {
                            text = url.path
                            onSave(url.path)
                        }
                    }
                    .controlSize(.small)
                    .help("Browse for \(field.label)")
                }
            }

            Text(field.desc)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

private struct IntegrationsSettingsTab: View {
    @Bindable var store: AppStore
    @State private var drafts: [String: String] = [:]
    @State private var tokenDraft: String = ""
    @State private var didSeedToken = false
    @State private var verifyingToken = false
    @State private var tokenCheckMessage: String = ""
    @State private var showingHeaderSheet = false

    private var fields: [ConfigField] {
        ["LISTENBRAINZ_USER", "DISCOVERY_PLAYLIST_NAME", "AUTH_BROWSER", "AUTH_BROWSER_PROFILE"].compactMap { key in
            store.config.first(where: { $0.key == key })
        }
    }

    private var tokenField: ConfigField? {
        store.config.first(where: { $0.key == "LISTENBRAINZ_TOKEN" })
    }

    private var scrobbleField: ConfigField? {
        store.config.first(where: { $0.key == "LISTENBRAINZ_SCROBBLE" })
    }

    private var authBrowserName: String {
        store.config.first(where: { $0.key == "AUTH_BROWSER" })?.value ?? "brave"
    }

    var body: some View {
        Form {
            Section("ListenBrainz Scrobbling & Discovery") {
                if let tokenField {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(tokenField.label)
                                .font(.body)
                            Text(tokenField.desc)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        SecureField("Paste user token", text: $tokenDraft)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 220)
                            .onSubmit {
                                Task { await saveAndVerifyToken() }
                            }
                        Button("Save") {
                            Task { await saveAndVerifyToken() }
                        }
                        .disabled(tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines) == tokenField.value.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                    HStack(spacing: 10) {
                        let statusDisplay = tokenCheckMessage.isEmpty ? store.player.scrobbler.statusText : tokenCheckMessage
                        Text(statusDisplay.isEmpty ? "Submit your user token to scrobble plays" : statusDisplay)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if store.player.scrobbler.pendingCount > 0 {
                            Button("Flush \(store.player.scrobbler.pendingCount) Pending") {
                                Task { await store.player.scrobbler.flushPending() }
                            }
                            .controlSize(.small)
                        }
                        Button(verifyingToken ? "Verifying…" : "Verify Token") {
                            Task {
                                verifyingToken = true
                                let res = await store.player.scrobbler.verifyToken(
                                    tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                        ? tokenField.value
                                        : tokenDraft
                                )
                                tokenCheckMessage = res.message
                                verifyingToken = false
                            }
                        }
                        .controlSize(.small)
                        .disabled(verifyingToken)
                        if let settingsURL = URL(string: "https://listenbrainz.org/settings/") {
                            Link("Get Token", destination: settingsURL)
                                .font(.caption)
                        }
                    }
                }

                if let scrobbleField {
                    Toggle(
                        "Scrobble local playback to ListenBrainz",
                        isOn: Binding(
                            get: { !["0", "false", "no", "off"].contains(scrobbleField.value.lowercased()) },
                            set: { on in
                                Task { await store.setConfigValue(key: scrobbleField.key, value: on ? "true" : "false") }
                            }
                        )
                    )
                }

                ForEach(fields) { field in
                    EnvFieldRow(
                        field: field,
                        text: Binding(
                            get: { drafts[field.key] ?? field.value },
                            set: { drafts[field.key] = $0 }
                        ),
                        onSave: { newVal in
                            Task {
                                await store.setConfigValue(key: field.key, value: newVal)
                                drafts.removeValue(forKey: field.key)
                            }
                        }
                    )
                }
            }

            Section("YouTube Music Session (browser.json)") {
                HStack {
                    Text(store.ytmAuthStatus.isEmpty ? "Auto-syncs from \(authBrowserName) when needed" : store.ytmAuthStatus)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Test Auth") {
                        Task { await store.checkYtmAuth() }
                    }
                    .help("Verify if browser.json is currently authenticated")
                    Button("Sync from Browser") {
                        Task { await store.syncBrowserAuth() }
                    }
                    .buttonStyle(OrpheusPrimaryButtonStyle())
                    .disabled(store.isLoading || store.activeProgress != nil)
                    .help("Pull live YouTube cookies from \(authBrowserName) into browser.json")
                    Button("Paste Headers…") {
                        showingHeaderSheet = true
                    }
                    .help("Paste Request Headers or cURL manually from DevTools")
                }
                Text("Orpheus automatically refreshes browser.json and yt-dlp cookies from your configured browser (\(authBrowserName)) whenever YouTube rotates session cookies.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            if !didSeedToken {
                didSeedToken = true
                tokenDraft = tokenField?.value ?? ""
            }
        }
        .onChange(of: tokenField?.value ?? "") { _, newVal in
            if tokenDraft.isEmpty && !newVal.isEmpty {
                tokenDraft = newVal
            }
        }
        .sheet(isPresented: $showingHeaderSheet) {
            BrowserHeadersSheet(store: store)
        }
    }

    private func saveAndVerifyToken() async {
        let clean = tokenDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        tokenDraft = clean
        await store.setConfigValue(key: "LISTENBRAINZ_TOKEN", value: clean)
        guard !clean.isEmpty else {
            tokenCheckMessage = "Cleared ListenBrainz token"
            return
        }
        verifyingToken = true
        let res = await store.player.scrobbler.verifyToken(clean)
        tokenCheckMessage = res.message
        verifyingToken = false
    }
}

private struct BrowserHeadersSheet: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var rawHeaders = ""
    @State private var saving = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Update YouTube Music Browser Headers")
                    .font(.headline)
                Spacer()
                if saving { ProgressView().controlSize(.small) }
            }
            .padding(16)
            .overlay(alignment: .bottom) { Divider() }

            TextEditor(text: $rawHeaders)
                .font(.caption.monospaced())
                .padding(8)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save & Verify") {
                    saving = true
                    Task {
                        let ok = await store.updateBrowserAuth(rawHeaders: rawHeaders)
                        saving = false
                        if ok { dismiss() }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(rawHeaders.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || saving)
            }
            .padding(16)
            .overlay(alignment: .top) { Divider() }
        }
        .frame(width: 540, height: 380)
    }
}

private struct RuntimeSettingsTab: View {
    @Bindable var store: AppStore

    private var autoUpdateEnabled: Bool {
        let val = store.config.first(where: { $0.key == "AUTO_UPDATE_PACKAGES" })?.value ?? "true"
        return !["0", "false", "no", "off"].contains(val.lowercased())
    }

    var body: some View {
        Form {
            Section("Backend Bridge") {
                HStack {
                    TextField("Orpheus Repo", text: $store.repoPath)
                        .font(.callout.monospaced())
                    Button("Choose…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        if panel.runModal() == .OK, let url = panel.url {
                            store.repoPath = url.path
                        }
                    }
                }
                HStack {
                    TextField("Python Venv", text: $store.pythonPath)
                        .font(.callout.monospaced())
                    Button("Choose…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = false
                        panel.canChooseFiles = true
                        if panel.runModal() == .OK, let url = panel.url {
                            store.pythonPath = url.path
                        }
                    }
                }
            }

            Section("Python Packages & Auto-Update") {
                Toggle(
                    "Auto-update core packages daily (yt-dlp, ytmusicapi, beets)",
                    isOn: Binding(
                        get: { autoUpdateEnabled },
                        set: { on in
                            Task {
                                await store.setConfigValue(
                                    key: "AUTO_UPDATE_PACKAGES",
                                    value: on ? "true" : "false"
                                )
                            }
                        }
                    )
                )
                .help("Automatically checks PyPI once every 24 hours on launch or sync")

                HStack {
                    Button("Check & Update Now") {
                        Task { await store.autoUpdatePackages(force: true) }
                    }
                    .disabled(store.isUpdatingPackages)
                    .help("Run pip list --outdated and upgrade Orpheus dependencies")

                    if store.isUpdatingPackages {
                        ProgressView().controlSize(.small)
                    }
                    if !store.packageStatusNote.isEmpty {
                        Text(store.packageStatusNote)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if !store.packages.isEmpty {
                    ForEach(store.packages) { pkg in
                        HStack {
                            Text(pkg.name)
                                .font(.callout)
                            Spacer()
                            Text(pkg.version)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Section {
                Button("Reload State from Backend") {
                    Task { await store.refreshState() }
                }
                .help("Re-read playlists, .env config, and devices from Python backend")
            }
        }
        .formStyle(.grouped)
    }
}
