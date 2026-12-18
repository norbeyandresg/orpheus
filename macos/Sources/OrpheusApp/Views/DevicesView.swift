import AppKit
import SwiftUI

struct DevicesView: View {
    @Bindable var store: AppStore
    @State private var editorDraft: DeviceDraft?
    @State private var translateDraft: TranslateDraft?
    @State private var selectiveSyncDevice: DeviceProfile?
    @State private var pendingDeleteDevice: DeviceProfile?

    private let defaultPrefix = "/storage/external_sd/Music"

    private func suggestedPrefix(for mountPath: String) -> String {
        mountPath.contains("/storage/emulated/0") ? "/storage/emulated/0/Music" : defaultPrefix
    }

    var body: some View {
        VStack(spacing: 0) {
            OrpheusPageHeader(
                "Devices & DAPs",
                subtitle: "\(store.devices.filter(\.mounted).count) mounted · \(store.volumes.count) external volume(s) · Source: \(store.playlistsPath)",
                actions: {
                    OrpheusHeaderIconButton(
                        systemImage: "arrow.triangle.2.circlepath",
                        helpText: "Translate canonical .m3u8 playlists for a device or folder",
                        isDisabled: store.activeProgress != nil
                    ) {
                        let firstVol = store.volumes.first
                        let defaultDest = firstVol.map { ($0.path as NSString).appendingPathComponent("Playlists") } ?? ""
                        translateDraft = TranslateDraft(
                            title: firstVol?.name ?? "Custom Folder",
                            destDir: defaultDest,
                            audioPrefix: defaultPrefix,
                            deleteRemoved: false
                        )
                    }

                    OrpheusHeaderIconButton(
                        systemImage: "arrow.clockwise",
                        helpText: "Refresh devices and mounted volumes",
                        isDisabled: store.isLoading || store.activeProgress != nil
                    ) {
                        Task { await store.refreshState() }
                    }

                    OrpheusHeaderIconButton(
                        systemImage: "plus",
                        helpText: "Add a new DAP or destination folder",
                        isAccent: true
                    ) {
                        editorDraft = DeviceDraft(
                            name: "",
                            mountPath: "",
                            musicDir: "Music",
                            playlistsDir: "Playlists",
                            audioPrefix: defaultPrefix,
                            deleteRemoved: false
                        )
                    }
                }
            )

            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    savedDevicesSection
                    mountedVolumesSection
                }
                .padding(24)
            }
        }
        .task {
            await store.refreshDeviceTransfers(pollUntilDone: true)
        }
        .sheet(item: $editorDraft) { draft in
            DeviceEditorSheet(store: store, draft: draft)
        }
        .sheet(item: $translateDraft) { draft in
            TranslatePlaylistsSheet(store: store, draft: draft)
        }
        .sheet(item: $selectiveSyncDevice) { device in
            DeviceSelectiveSyncSheet(store: store, device: device)
        }
        .confirmationDialog(
            "Remove device '\(pendingDeleteDevice?.name ?? "")'?",
            isPresented: Binding(
                get: { pendingDeleteDevice != nil },
                set: { if !$0 { pendingDeleteDevice = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) {
                if let dev = pendingDeleteDevice {
                    pendingDeleteDevice = nil
                    Task { await store.removeDevice(name: dev.name) }
                }
            }
            Button("Cancel", role: .cancel) {
                pendingDeleteDevice = nil
            }
        }
    }

    private var savedDevicesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Saved Devices")
                .font(.headline)

            if store.devices.isEmpty {
                GroupBox {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("No saved devices yet")
                                .font(.body.weight(.medium))
                            Text("Plug in your DAP / SD card below or add a custom destination folder.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Add Device…") {
                            editorDraft = DeviceDraft(
                                name: "",
                                mountPath: "",
                                musicDir: "Music",
                                playlistsDir: "Playlists",
                                audioPrefix: defaultPrefix,
                                deleteRemoved: false
                            )
                        }
                    }
                    .padding(6)
                }
            } else {
                ForEach(store.devices) { device in
                    GroupBox {
                        HStack(spacing: 14) {
                            Image(systemName: device.mounted ? "externaldrive.fill.badge.checkmark" : "externaldrive")
                                .font(.title2)
                                .foregroundStyle(device.mounted ? OrpheusTheme.emerald : .secondary)
                                .frame(width: 28)

                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 8) {
                                    Text(device.name)
                                        .font(.body.weight(.semibold))
                                    Text(device.mounted ? "Mounted" : "Not Mounted")
                                        .font(.caption2.weight(.medium))
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(
                                            (device.mounted ? OrpheusTheme.emerald : Color.secondary).opacity(0.15),
                                            in: Capsule()
                                        )
                                        .foregroundStyle(device.mounted ? OrpheusTheme.emerald : .secondary)
                                    if device.delete_removed {
                                        Text("Mirror")
                                            .font(.caption2)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.orange.opacity(0.15), in: Capsule())
                                            .foregroundStyle(.orange)
                                    }
                                    let count = device.selectedPlaylists.count
                                    Text(count == 0 ? "All playlists" : "\(count) playlist(s)")
                                        .font(.caption2)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(OrpheusTheme.cyan.opacity(0.14), in: Capsule())
                                        .foregroundStyle(OrpheusTheme.cyan)
                                }
                                Text(device.mount_path)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                Text("Audio: \(device.music_dir.isEmpty ? "." : device.music_dir)  ·  Playlists: \(device.playlists_dir.isEmpty ? "off" : device.playlists_dir)  ·  Prefix: \(device.audio_prefix)")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)

                                if let transfer = store.deviceTransfers[device.name] {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            if transfer.isTransferring {
                                                ProgressView()
                                                    .controlSize(.mini)
                                                Text("MacDroid transferring: \(transfer.uploaded)/\(transfer.total) files (\(transfer.uploading) queued)")
                                                    .font(.caption.weight(.medium))
                                                    .foregroundStyle(OrpheusTheme.cyan)
                                            } else if transfer.errors > 0 {
                                                Image(systemName: "exclamationmark.triangle.fill")
                                                    .font(.caption)
                                                    .foregroundStyle(.orange)
                                                Text("MacDroid transfer: \(transfer.uploaded)/\(transfer.total) uploaded, \(transfer.errors) error(s)")
                                                    .font(.caption.weight(.medium))
                                                    .foregroundStyle(.orange)
                                            } else {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .font(.caption)
                                                    .foregroundStyle(OrpheusTheme.emerald)
                                                Text("MacDroid synced: all \(transfer.total) file(s) transferred to phone")
                                                    .font(.caption.weight(.medium))
                                                    .foregroundStyle(OrpheusTheme.emerald)
                                            }
                                        }
                                        if transfer.isTransferring {
                                            GeometryReader { geo in
                                                ZStack(alignment: .leading) {
                                                    Capsule()
                                                        .fill(Color.white.opacity(0.10))
                                                    Capsule()
                                                        .fill(OrpheusTheme.brandGradient)
                                                        .frame(width: max(6, geo.size.width * transfer.fraction))
                                                }
                                            }
                                            .frame(maxWidth: 320, maxHeight: 4)
                                        }
                                    }
                                    .padding(.top, 2)
                                    .help("Live macOS FileProvider upload status for MacDroid")
                                }
                            }

                            Spacer()

                            Button("Edit") {
                                editorDraft = DeviceDraft(
                                    name: device.name,
                                    mountPath: device.mount_path,
                                    musicDir: device.music_dir,
                                    playlistsDir: device.playlists_dir,
                                    audioPrefix: device.audio_prefix,
                                    deleteRemoved: device.delete_removed,
                                    selectedPlaylists: Set(device.selectedPlaylists)
                                )
                            }
                            .help("Edit settings for \(device.name)")

                            Button {
                                selectiveSyncDevice = device
                            } label: {
                                Label("Select…", systemImage: "checklist")
                            }
                            .buttonStyle(.bordered)
                            .disabled(!device.mounted || store.activeProgress != nil || store.playlists.isEmpty)
                            .help(device.mounted ? "Choose specific playlists to sync or translate to \(device.name)" : "\(device.name) is not mounted")

                            Button {
                                Task { await store.translateDevicePlaylists(deviceName: device.name) }
                            } label: {
                                Label("Translate", systemImage: "arrow.triangle.2.circlepath")
                            }
                            .buttonStyle(.bordered)
                            .disabled(!device.mounted || device.playlists_dir.isEmpty || store.activeProgress != nil)
                            .help(
                                !device.mounted
                                    ? "\(device.name) is not mounted"
                                    : (device.playlists_dir.isEmpty
                                        ? "Set a Playlists Subfolder on \(device.name) to translate playlists"
                                        : "Transform canonical .m3u8 playlists using '\(device.audio_prefix)' onto \(device.name)")
                            )

                            Button("Sync Now") {
                                Task { await store.syncToDevice(name: device.name) }
                            }
                            .buttonStyle(OrpheusPrimaryButtonStyle())
                            .disabled(!device.mounted || store.activeProgress != nil)
                            .help(
                                !device.mounted
                                    ? "\(device.name) is not mounted"
                                    : (device.selectedPlaylists.isEmpty
                                        ? "Copy all audio and playlists to \(device.name)"
                                        : "Copy \(device.selectedPlaylists.count) selected playlist(s) to \(device.name)")
                            )

                            Menu {
                                Button("Open in Finder") {
                                    NSWorkspace.shared.open(URL(fileURLWithPath: device.mount_path))
                                }
                                .disabled(!device.mounted)
                                Button("Remove Profile", role: .destructive) {
                                    pendingDeleteDevice = device
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle")
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize()
                            .help("More device options")
                        }
                        .padding(6)
                    }
                }
            }
        }
    }

    private var mountedVolumesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Mounted Volumes & MacDroid")
                .font(.headline)

            if store.volumes.isEmpty {
                GroupBox {
                    HStack {
                        Text("No external drives, SD cards, or MacDroid mounts detected.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(6)
                }
            } else {
                ForEach(store.volumes) { vol in
                    let alreadySaved = store.devices.contains { $0.mount_path == vol.path }
                    GroupBox {
                        HStack {
                            Image(systemName: "sdcard")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(vol.name)
                                    .font(.body.weight(.medium))
                                Text(vol.path)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if alreadySaved {
                                Text("Configured")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                Button("Translate…") {
                                    translateDraft = TranslateDraft(
                                        title: vol.name,
                                        destDir: (vol.path as NSString).appendingPathComponent("Playlists"),
                                        audioPrefix: suggestedPrefix(for: vol.path),
                                        deleteRemoved: false
                                    )
                                }
                                .disabled(store.activeProgress != nil)
                                .help("Transform canonical .m3u8 playlists onto \(vol.name)")

                                Button("Add as Device…") {
                                    editorDraft = DeviceDraft(
                                        name: vol.name,
                                        mountPath: vol.path,
                                        musicDir: "Music",
                                        playlistsDir: "Playlists",
                                        audioPrefix: suggestedPrefix(for: vol.path),
                                        deleteRemoved: false
                                    )
                                }
                                .help("Configure \(vol.name) as a sync target")
                            }
                        }
                        .padding(4)
                    }
                }
            }
        }
    }
}

private struct DeviceDraft: Identifiable {
    let id = UUID()
    var name: String
    var mountPath: String
    var musicDir: String
    var playlistsDir: String
    var audioPrefix: String
    var deleteRemoved: Bool
    var selectedPlaylists: Set<String> = []
}

private struct DeviceSelectiveSyncSheet: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let device: DeviceProfile

    @State private var selected: Set<String> = []

    private var orderedSelected: [String] {
        store.playlists.map(\.name).filter { selected.contains($0) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Sync Selected to \(device.name)")
                        .font(.headline)
                    Text("Only tracks from checked playlists will be copied or translated.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("All") { selected = Set(store.playlists.map(\.name)) }
                    .controlSize(.small)
                Button("Clear") { selected.removeAll() }
                    .controlSize(.small)
            }
            .padding(16)
            .overlay(alignment: .bottom) { Divider() }

            List(store.playlists) { pl in
                let isSel = selected.contains(pl.name)
                Button {
                    if isSel { selected.remove(pl.name) } else { selected.insert(pl.name) }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: isSel ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(isSel ? OrpheusTheme.cyan : .secondary)
                        Text(pl.name)
                            .foregroundStyle(.primary)
                        if pl.is_blend {
                            Text("Blend")
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(OrpheusTheme.cyan.opacity(0.15), in: Capsule())
                                .foregroundStyle(OrpheusTheme.cyan)
                        }
                        Spacer()
                        Text("\(pl.downloadedCount)/\(pl.tracks.count) local")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .listStyle(.inset)

            HStack {
                Text("\(selected.count) playlist(s) selected")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Translate Only") {
                    let chosen = orderedSelected
                    dismiss()
                    Task { await store.translateDevicePlaylists(deviceName: device.name, playlists: chosen) }
                }
                .disabled(selected.isEmpty || device.playlists_dir.isEmpty)
                .help("Only rewrite selected .m3u8 files onto \(device.name)")
                Button("Sync Audio & Playlists") {
                    let chosen = orderedSelected
                    dismiss()
                    Task { await store.syncToDevice(name: device.name, playlists: chosen) }
                }
                .buttonStyle(OrpheusPrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(selected.isEmpty)
            }
            .padding(16)
            .overlay(alignment: .top) { Divider() }
        }
        .frame(width: 520, height: 460)
        .onAppear {
            selected = Set(device.selectedPlaylists)
        }
    }
}

private struct TranslateDraft: Identifiable {
    let id = UUID()
    var title: String
    var destDir: String
    var audioPrefix: String
    var deleteRemoved: Bool
}

private struct TranslatePlaylistsSheet: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State var draft: TranslateDraft

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Translate Playlists")
                        .font(.headline)
                    Text("Rewrite paths from \(store.playlistsPath) for \(draft.title)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(16)
            .overlay(alignment: .bottom) { Divider() }

            Form {
                HStack {
                    TextField("Output Playlists Folder", text: $draft.destDir, prompt: Text("/Volumes/FIIO_SD/Playlists"))
                    Button("Choose…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.allowsMultipleSelection = false
                        if panel.runModal() == .OK, let url = panel.url {
                            draft.destDir = url.path
                        }
                    }
                }
                TextField("Audio Path Prefix", text: $draft.audioPrefix, prompt: Text("/storage/external_sd/Music"))
                HStack(spacing: 8) {
                    Text("Presets:")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("FiiO SD") { draft.audioPrefix = "/storage/external_sd/Music" }
                        .controlSize(.small)
                    Button("Navidrome") { draft.audioPrefix = "/music/Library" }
                        .controlSize(.small)
                }
                Toggle("Remove stale .m3u8 files in destination", isOn: $draft.deleteRemoved)
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Translate Playlists") {
                    let snapshot = draft
                    dismiss()
                    Task {
                        await store.translatePlaylistsToFolder(
                            destDir: snapshot.destDir,
                            audioPrefix: snapshot.audioPrefix,
                            deleteRemoved: snapshot.deleteRemoved
                        )
                    }
                }
                .buttonStyle(OrpheusPrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(
                    draft.destDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || draft.audioPrefix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
            }
            .padding(16)
            .overlay(alignment: .top) { Divider() }
        }
        .frame(width: 500, height: 320)
    }
}

private struct DeviceEditorSheet: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State var draft: DeviceDraft

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(draft.name.isEmpty ? "Add Device / DAP" : "Edit Device")
                    .font(.headline)
                Spacer()
            }
            .padding(16)
            .overlay(alignment: .bottom) { Divider() }

            Form {
                TextField("Device Name", text: $draft.name, prompt: Text("FiiO M11"))
                HStack {
                    TextField("Mount / Destination Path", text: $draft.mountPath, prompt: Text("/Volumes/FIIO_SD"))
                    Button("Choose…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.allowsMultipleSelection = false
                        if panel.runModal() == .OK, let url = panel.url {
                            draft.mountPath = url.path
                            if draft.name.isEmpty {
                                draft.name = url.lastPathComponent
                            }
                        }
                    }
                }
                TextField("Audio Subfolder", text: $draft.musicDir, prompt: Text("Music (blank = root)"))
                TextField("Playlists Subfolder", text: $draft.playlistsDir, prompt: Text("Playlists (blank = skip .m3u8)"))
                TextField("Playlist Audio Prefix", text: $draft.audioPrefix, prompt: Text("/storage/emulated/0/Music"))
                HStack(spacing: 8) {
                    Text("Presets:")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("Android Internal") { draft.audioPrefix = "/storage/emulated/0/Music" }
                        .controlSize(.small)
                    Button("FiiO SD") { draft.audioPrefix = "/storage/external_sd/Music" }
                        .controlSize(.small)
                }
                Toggle("Mirror mode (delete tracks/playlists removed from library)", isOn: $draft.deleteRemoved)

                Section {
                    if draft.selectedPlaylists.isEmpty {
                        Text("Syncing all playlists (check specific playlists below to limit scope)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        HStack {
                            Text("Syncing \(draft.selectedPlaylists.count) selected playlist(s)")
                                .font(.caption)
                                .foregroundStyle(OrpheusTheme.cyan)
                            Spacer()
                            Button("Use All Playlists") {
                                draft.selectedPlaylists.removeAll()
                            }
                            .controlSize(.small)
                        }
                    }
                    ForEach(store.playlists) { pl in
                        Toggle(pl.name, isOn: Binding(
                            get: { draft.selectedPlaylists.contains(pl.name) },
                            set: { on in
                                if on {
                                    draft.selectedPlaylists.insert(pl.name)
                                } else {
                                    draft.selectedPlaylists.remove(pl.name)
                                }
                            }
                        ))
                    }
                } header: {
                    Text("Playlist Scope")
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save Device") {
                    let snapshot = draft
                    let orderedPlaylists = store.playlists
                        .map(\.name)
                        .filter { snapshot.selectedPlaylists.contains($0) }
                    dismiss()
                    Task {
                        await store.saveDevice(
                            name: snapshot.name,
                            mountPath: snapshot.mountPath,
                            musicDir: snapshot.musicDir,
                            playlistsDir: snapshot.playlistsDir,
                            audioPrefix: snapshot.audioPrefix,
                            deleteRemoved: snapshot.deleteRemoved,
                            playlists: orderedPlaylists
                        )
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(
                    draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || draft.mountPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
            }
            .padding(16)
            .overlay(alignment: .top) { Divider() }
        }
        .frame(width: 520, height: 540)
    }
}
