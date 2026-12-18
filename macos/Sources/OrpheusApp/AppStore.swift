import Foundation
import Observation

@MainActor
@Observable
final class AppStore {
    var playlists: [LocalPlaylist] = []
    var config: [ConfigField] = []
    var devices: [DeviceProfile] = []
    var volumes: [MountedVolume] = []
    var envPath: String = ""

    var upstreamPlaylists: [UpstreamPlaylist] = []
    var upstreamError: String?
    var discovery: WeeklyDiscovery?
    var packages: [PackageInfo] = []
    var isUpdatingPackages: Bool = false
    var packageStatusNote: String = ""
    var ytmAuthStatus: String = ""

    var logs: [LogEntry] = []
    var activeProgress: JobProgress?
    var deviceTransfers: [String: DeviceTransferStatus] = [:]
    var statusMessage: String = "Ready"
    var errorMessage: String?
    var isLoading: Bool = false
    let player = AudioPlayer()
    var quickActions: [OrpheusQuickAction] = []
    private var didScheduleAutoUpdate = false
    private var didFetchUpstreamInitial = false
    private var transferMonitorTask: Task<Void, Never>?

    var repoPath: String {
        didSet { UserDefaults.standard.set(repoPath, forKey: "orpheus.repoPath") }
    }
    var pythonPath: String {
        didSet { UserDefaults.standard.set(pythonPath, forKey: "orpheus.pythonPath") }
    }

    private var activeHandle: BridgeProcessHandle?
    private var volumeWatcher: VolumeWatcher?

    var standardPlaylists: [LocalPlaylist] {
        playlists.filter { !$0.is_blend }
    }

    var blends: [LocalPlaylist] {
        playlists.filter { $0.is_blend }
    }

    var libraryPath: String {
        config.first(where: { $0.key == "LIBRARY_PATH" })?.value
            ?? (NSHomeDirectory() as NSString).appendingPathComponent("Music/Library")
    }

    var playlistsPath: String {
        config.first(where: { $0.key == "PLAYLISTS_PATH" })?.value
            ?? (NSHomeDirectory() as NSString).appendingPathComponent("Music/Playlists")
    }

    init() {
        let home = NSHomeDirectory()
        let envRepo = ProcessInfo.processInfo.environment["ORPHEUS_REPO_PATH"]
        let envPy = ProcessInfo.processInfo.environment["ORPHEUS_PYTHON_PATH"]

        self.repoPath = UserDefaults.standard.string(forKey: "orpheus.repoPath")
            ?? envRepo
            ?? (home as NSString).appendingPathComponent("Projects/orpheus")

        self.pythonPath = UserDefaults.standard.string(forKey: "orpheus.pythonPath")
            ?? envPy
            ?? (home as NSString).appendingPathComponent(".virtualenvs/orph/bin/python")

        self.volumeWatcher = VolumeWatcher { [weak self] in
            guard let self else { return }
            Task { await self.refreshState() }
        }

        self.player.scrobbler.onLog = { [weak self] lvl, msg in
            self?.appendLog(level: lvl, message: msg)
        }

        self.player.onRequestDefaultPlayback = { [weak self] in
            guard let self else { return }
            let playable = self.playlists.filter { $0.downloadedCount > 0 }
            guard !playable.isEmpty else { return }
            self.player.playPlaylists(
                playable,
                libraryPath: self.libraryPath,
                shuffle: true,
                label: "Library Mix"
            )
        }
    }

    private var client: BridgeClient {
        BridgeClient(pythonPath: pythonPath, repoPath: repoPath)
    }

    func appendLog(level: String, message: String) {
        guard !message.isEmpty else { return }
        logs.append(LogEntry(timestamp: Date(), level: level, message: message))
        if logs.count > 500 {
            logs.removeFirst(logs.count - 500)
        }
    }

    func upstreamCount(for playlistName: String) -> Int? {
        let target = playlistName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let match = upstreamPlaylists.first { up in
            let title = up.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let safe = title.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "\\", with: "_")
            return title == target || safe == target
        }
        return match?.count
    }

    func refreshState(includeUpstream: Bool = false) async {
        isLoading = true
        defer { isLoading = false }
        do {
            let state = try await client.runSingle(["state"], as: BridgeState.self) { [weak self] lvl, msg in
                Task { @MainActor in self?.appendLog(level: lvl, message: msg) }
            }
            playlists = state.playlists
            config = state.config
            player.scrobbler.applyConfig(config)
            devices = state.devices
            volumes = state.volumes
            packages = state.packages
            envPath = state.env_path
            errorMessage = nil

            if !didScheduleAutoUpdate {
                didScheduleAutoUpdate = true
                Task { await self.autoUpdatePackages(force: false) }
            }
            if includeUpstream || !didFetchUpstreamInitial {
                didFetchUpstreamInitial = true
                Task { _ = await self.fetchUpstreamPlaylists(silent: true) }
            }
            if devices.contains(where: { $0.mounted && $0.isMacDroidCloudStorage }) {
                Task { await self.refreshDeviceTransfers(pollUntilDone: true) }
            }
        } catch {
            errorMessage = error.localizedDescription
            appendLog(level: "ERROR", message: error.localizedDescription)
        }
    }

    func fetchUpstreamPlaylists(silent: Bool = false) async -> [UpstreamPlaylist] {
        if !silent {
            isLoading = true
            upstreamError = nil
        }
        defer {
            if !silent {
                isLoading = false
            }
        }
        do {
            let list = try await client.runSingle(["upstream-playlists"], as: [UpstreamPlaylist].self)
            upstreamPlaylists = list
            if !silent {
                errorMessage = nil
            }
            return list
        } catch {
            if !silent {
                upstreamPlaylists = []
                upstreamError = error.localizedDescription
                errorMessage = error.localizedDescription
                appendLog(level: "ERROR", message: error.localizedDescription)
            }
            return []
        }
    }

    func autoUpdatePackages(force: Bool) async {
        guard !isUpdatingPackages else { return }
        isUpdatingPackages = true
        if force {
            packageStatusNote = "Checking PyPI for updates…"
        }
        defer { isUpdatingPackages = false }

        struct UpdatedPkg: Codable { let name: String; let from: String; let to: String }
        struct PkgUpdateResp: Codable {
            let skipped: Bool
            let reason: String?
            let updated: [UpdatedPkg]
            let packages: [PackageInfo]?
        }

        let args = force ? ["packages-update", "--force"] : ["packages-update"]
        do {
            let res = try await client.runSingle(args, as: PkgUpdateResp.self) { [weak self] lvl, msg in
                Task { @MainActor in self?.appendLog(level: lvl, message: msg) }
            }
            if let latest = res.packages {
                packages = latest
            }
            if !res.updated.isEmpty {
                let summary = res.updated.map { "\($0.name) (\($0.from)→\($0.to))" }.joined(separator: ", ")
                packageStatusNote = "Updated: \(summary)"
                statusMessage = "Updated \(res.updated.count) Python package(s)"
            } else if force {
                packageStatusNote = "All core packages are up to date."
            }
        } catch {
            if force {
                packageStatusNote = "Update failed: \(error.localizedDescription)"
            }
            appendLog(level: "WARNING", message: "Package update check failed: \(error.localizedDescription)")
        }
    }

    func checkYtmAuth() async {
        struct AuthResp: Codable { let authenticated: Bool; let account: String?; let error: String? }
        do {
            let res = try await client.runSingle(["auth-status"], as: AuthResp.self)
            if res.authenticated {
                let acct = res.account ?? "Signed in"
                ytmAuthStatus = "Authenticated (\(acct.isEmpty ? "OK" : acct))"
            } else {
                ytmAuthStatus = "Expired / Signed out"
            }
        } catch {
            ytmAuthStatus = "Check failed: \(error.localizedDescription)"
        }
    }

    func syncBrowserAuth() async -> Bool {
        struct AuthResp: Codable { let authenticated: Bool; let account: String?; let browser: String? }
        isLoading = true
        defer { isLoading = false }
        do {
            let res = try await client.runSingle(["auth-refresh"], as: AuthResp.self)
            let acct = res.account ?? "OK"
            ytmAuthStatus = "Authenticated (\(acct.isEmpty ? "OK" : acct))"
            statusMessage = "Synced YouTube Music session from \(res.browser ?? "browser")"
            errorMessage = nil
            upstreamError = nil
            return true
        } catch {
            ytmAuthStatus = error.localizedDescription
            errorMessage = error.localizedDescription
            appendLog(level: "ERROR", message: error.localizedDescription)
            return false
        }
    }

    func updateBrowserAuth(rawHeaders: String) async -> Bool {
        struct AuthResp: Codable { let authenticated: Bool; let account: String? }
        do {
            let res = try await client.runSingle(
                ["auth-update"],
                as: AuthResp.self,
                stdinData: Data(rawHeaders.utf8)
            )
            let acct = res.account ?? "OK"
            ytmAuthStatus = "Authenticated (\(acct.isEmpty ? "OK" : acct))"
            statusMessage = "Updated YouTube Music session"
            errorMessage = nil
            upstreamError = nil
            return true
        } catch {
            ytmAuthStatus = error.localizedDescription
            errorMessage = error.localizedDescription
            appendLog(level: "ERROR", message: error.localizedDescription)
            return false
        }
    }

    func fetchDiscovery() async {
        isLoading = true
        statusMessage = "Fetching ListenBrainz weekly discovery…"
        defer { isLoading = false }
        do {
            let result = try await client.runSingle(["weekly-discovery"], as: WeeklyDiscovery?.self)
            discovery = result
            if let result {
                statusMessage = "Weekly discovery: \(result.tracks.count) tracks (\(result.week))"
            } else {
                statusMessage = "No weekly discovery playlist found"
            }
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
            statusMessage = "Discovery fetch failed"
            appendLog(level: "ERROR", message: error.localizedDescription)
        }
    }

    func setConfigValue(key: String, value: String) async {
        struct ConfigResp: Codable { let config: [ConfigField] }
        do {
            let resp = try await client.runSingle(["config-set", "--key", key, "--value", value], as: ConfigResp.self)
            config = resp.config
            player.scrobbler.applyConfig(config)
            statusMessage = "Saved \(key)"
            errorMessage = nil
            await refreshState()
        } catch {
            errorMessage = error.localizedDescription
            appendLog(level: "ERROR", message: error.localizedDescription)
        }
    }

    func createBlend(name: String, sources: [String]) async {
        struct BlendResp: Codable { let name: String }
        do {
            _ = try await client.runSingle(["blend-create", "--name", name, "--sources"] + sources, as: BlendResp.self)
            statusMessage = "Created blend '\(name)'"
            errorMessage = nil
            await refreshState()
        } catch {
            errorMessage = error.localizedDescription
            appendLog(level: "ERROR", message: error.localizedDescription)
        }
    }

    func updateBlend(name: String) async {
        struct BlendResp: Codable { let name: String }
        do {
            _ = try await client.runSingle(["blend-update", "--name", name], as: BlendResp.self)
            statusMessage = "Updated blend '\(name)'"
            errorMessage = nil
            await refreshState()
        } catch {
            errorMessage = error.localizedDescription
            appendLog(level: "ERROR", message: error.localizedDescription)
        }
    }

    func removePlaylist(name: String, deleteDownloads: Bool) async {
        do {
            if deleteDownloads {
                struct RmResp: Codable { let deleted: Int; let kept_shared: Int }
                let res = try await client.runSingle(["playlist-remove-downloads", "--name", name], as: RmResp.self)
                statusMessage = "Removed '\(name)': deleted \(res.deleted) file(s), kept \(res.kept_shared) shared"
            } else {
                struct RmResp: Codable { let name: String }
                _ = try await client.runSingle(["playlist-remove", "--name", name], as: RmResp.self)
                statusMessage = "Removed playlist '\(name)'"
            }
            errorMessage = nil
            await refreshState()
        } catch {
            errorMessage = error.localizedDescription
            appendLog(level: "ERROR", message: error.localizedDescription)
        }
    }

    struct OrphanAudioReport: Codable, Sendable {
        let orphaned_count: Int
        let deleted_count: Int
        let freed_bytes: Int64
        let dry_run: Bool
        let sample: [String]

        var formattedSize: String {
            ByteCountFormatter.string(fromByteCount: freed_bytes, countStyle: .file)
        }
    }

    func removePlaylists(names: [String], deleteDownloads: Bool) async {
        guard !names.isEmpty else { return }
        struct BatchRmResp: Codable { let removed: [String]; let count: Int; let deleted: Int; let kept_shared: Int }
        var args = ["playlists-remove", "--names"]
        args.append(contentsOf: names)
        if deleteDownloads {
            args.append("--delete-downloads")
        }
        do {
            let res = try await client.runSingle(args, as: BatchRmResp.self)
            if deleteDownloads {
                statusMessage = "Deleted \(res.count) playlist(s) · \(res.deleted) audio file(s) removed (\(res.kept_shared) shared kept)"
            } else {
                statusMessage = "Removed \(res.count) playlist file(s)"
            }
            errorMessage = nil
            await refreshState()
        } catch {
            errorMessage = error.localizedDescription
            appendLog(level: "ERROR", message: error.localizedDescription)
        }
    }

    func previewOrphanedAudio() async -> OrphanAudioReport? {
        do {
            return try await client.runSingle(["prune-orphaned-audio", "--dry-run"], as: OrphanAudioReport.self)
        } catch {
            errorMessage = error.localizedDescription
            appendLog(level: "ERROR", message: error.localizedDescription)
            return nil
        }
    }

    func pruneOrphanedAudio() async -> OrphanAudioReport? {
        do {
            let res = try await client.runSingle(["prune-orphaned-audio"], as: OrphanAudioReport.self)
            statusMessage = "Cleaned up \(res.deleted_count) orphaned audio file(s) (\(res.formattedSize))"
            errorMessage = nil
            await refreshState()
            return res
        } catch {
            errorMessage = error.localizedDescription
            appendLog(level: "ERROR", message: error.localizedDescription)
            return nil
        }
    }

    func saveDevice(
        name: String,
        mountPath: String,
        musicDir: String,
        playlistsDir: String,
        audioPrefix: String,
        deleteRemoved: Bool,
        playlists: [String] = []
    ) async {
        struct SaveResp: Codable { let name: String }
        var args = [
            "device-save",
            "--name", name,
            "--mount-path", mountPath,
            "--music-dir", musicDir,
            "--playlists-dir", playlistsDir,
            "--audio-prefix", audioPrefix,
        ]
        if deleteRemoved {
            args.append("--delete-removed")
        }
        args.append("--playlists")
        args.append(contentsOf: playlists)
        do {
            _ = try await client.runSingle(args, as: SaveResp.self)
            statusMessage = "Saved device '\(name)'"
            errorMessage = nil
            await refreshState()
        } catch {
            errorMessage = error.localizedDescription
            appendLog(level: "ERROR", message: error.localizedDescription)
        }
    }

    func removeDevice(name: String) async {
        struct RmDevResp: Codable { let removed: Bool }
        do {
            _ = try await client.runSingle(["device-remove", "--name", name], as: RmDevResp.self)
            statusMessage = "Removed device '\(name)'"
            errorMessage = nil
            await refreshState()
        } catch {
            errorMessage = error.localizedDescription
            appendLog(level: "ERROR", message: error.localizedDescription)
        }
    }

    func runSync(all: Bool, ids: [String] = [], titles: [String] = []) async {
        var args = ["sync"]
        if all {
            args.append("--all")
        } else if !ids.isEmpty {
            args.append("--ids")
            args.append(contentsOf: ids)
        } else if !titles.isEmpty {
            args.append("--titles")
            args.append(contentsOf: titles)
        } else {
            return
        }

        struct SyncResp: Codable { let synced: Int; let failed: Int; let total: Int }
        let handle = BridgeProcessHandle()
        activeHandle = handle
        let initialCount = max(1, max(ids.count, titles.count))
        activeProgress = JobProgress(
            phase: "sync",
            current: titles.first ?? "Starting…",
            done: 0,
            total: initialCount,
            itemDone: 0,
            itemTotal: 0
        )
        defer {
            activeHandle = nil
            activeProgress = nil
        }

        do {
            var summary: SyncResp?
            for try await event in client.runStreaming(args, handle: handle) {
                switch event {
                case .log(let lvl, let msg):
                    appendLog(level: lvl, message: msg)
                case .progress(let prog):
                    activeProgress = prog
                case .result(let data):
                    summary = try JSONDecoder().decode(SyncResp.self, from: data)
                }
            }
            if let s = summary {
                statusMessage = s.failed > 0
                    ? "Synced \(s.synced)/\(s.total) playlists (\(s.failed) failed)"
                    : "Synced \(s.synced) playlist(s)"
            }
            errorMessage = nil
            await refreshState()
        } catch {
            errorMessage = error.localizedDescription
            statusMessage = "Sync stopped"
            appendLog(level: "ERROR", message: error.localizedDescription)
        }
    }

    func overwriteDiscovery() async {
        struct DiscResp: Codable { let playlist: String; let removed: Int; let added: Int; let missed: Int }
        let handle = BridgeProcessHandle()
        activeHandle = handle
        activeProgress = JobProgress(phase: "discovery", current: "Resolving tracks…", done: 0, total: 1, itemDone: 0, itemTotal: discovery?.tracks.count ?? 0)
        defer {
            activeHandle = nil
            activeProgress = nil
        }

        do {
            var summary: DiscResp?
            for try await event in client.runStreaming(["discovery-overwrite"], handle: handle) {
                switch event {
                case .log(let lvl, let msg):
                    appendLog(level: lvl, message: msg)
                case .progress(let prog):
                    activeProgress = prog
                case .result(let data):
                    summary = try JSONDecoder().decode(DiscResp.self, from: data)
                }
            }
            if let s = summary {
                let miss = s.missed > 0 ? " (\(s.missed) not found)" : ""
                statusMessage = "Overwrote '\(s.playlist)': +\(s.added) / -\(s.removed)\(miss)"
            }
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
            statusMessage = "Discovery overwrite failed"
            appendLog(level: "ERROR", message: error.localizedDescription)
        }
    }

    func syncToDevice(name: String, playlists: [String]? = nil) async {
        struct DevResp: Codable {
            let copied: Int
            let skipped: Int
            let playlists: Int
            let deleted_audio: Int
            let deleted_playlists: Int
        }
        let handle = BridgeProcessHandle()
        activeHandle = handle
        activeProgress = JobProgress(phase: "device-sync", current: name, done: 0, total: 1, itemDone: 0, itemTotal: 0)
        defer {
            activeHandle = nil
            activeProgress = nil
        }

        var args = ["device-sync", "--name", name]
        if let playlists, !playlists.isEmpty {
            args.append("--playlists")
            args.append(contentsOf: playlists)
        }

        do {
            var summary: DevResp?
            for try await event in client.runStreaming(args, handle: handle) {
                switch event {
                case .log(let lvl, let msg):
                    appendLog(level: lvl, message: msg)
                case .progress(let prog):
                    activeProgress = prog
                case .result(let data):
                    summary = try JSONDecoder().decode(DevResp.self, from: data)
                }
            }
            if let s = summary {
                statusMessage = "Synced '\(name)': copied \(s.copied), skipped \(s.skipped), \(s.playlists) playlists"
            }
            errorMessage = nil
            await refreshDeviceTransfers(pollUntilDone: true)
        } catch {
            errorMessage = error.localizedDescription
            statusMessage = "Device sync failed"
            appendLog(level: "ERROR", message: error.localizedDescription)
        }
    }

    func translateDevicePlaylists(deviceName: String, playlists: [String]? = nil) async {
        var args = ["translate-playlists", "--device", deviceName]
        if let playlists, !playlists.isEmpty {
            args.append("--playlists")
            args.append(contentsOf: playlists)
        }
        await runTranslateJob(args: args, displayTarget: deviceName)
    }

    func translatePlaylistsToFolder(
        destDir: String,
        audioPrefix: String,
        deleteRemoved: Bool = false,
        playlists: [String]? = nil
    ) async {
        var args = [
            "translate-playlists",
            "--dest-dir", destDir,
            "--audio-prefix", audioPrefix,
        ]
        if deleteRemoved {
            args.append("--delete-removed")
        }
        if let playlists, !playlists.isEmpty {
            args.append("--playlists")
            args.append(contentsOf: playlists)
        }
        let targetName = (destDir as NSString).lastPathComponent
        await runTranslateJob(args: args, displayTarget: targetName.isEmpty ? destDir : targetName)
    }

    private func runTranslateJob(args: [String], displayTarget: String) async {
        struct TranslateResp: Codable {
            let dest_dir: String
            let audio_prefix: String
            let playlists: Int
            let deleted_playlists: Int
        }
        let handle = BridgeProcessHandle()
        activeHandle = handle
        activeProgress = JobProgress(
            phase: "translate",
            current: displayTarget,
            done: 0,
            total: 1,
            itemDone: 0,
            itemTotal: playlists.count
        )
        defer {
            activeHandle = nil
            activeProgress = nil
        }

        do {
            var summary: TranslateResp?
            for try await event in client.runStreaming(args, handle: handle) {
                switch event {
                case .log(let lvl, let msg):
                    appendLog(level: lvl, message: msg)
                case .progress(let prog):
                    activeProgress = prog
                case .result(let data):
                    summary = try JSONDecoder().decode(TranslateResp.self, from: data)
                }
            }
            if let s = summary {
                let delNote = s.deleted_playlists > 0 ? ", removed \(s.deleted_playlists) stale" : ""
                statusMessage = "Translated \(s.playlists) playlist(s) for '\(displayTarget)'\(delNote)"
            }
            errorMessage = nil
            await refreshDeviceTransfers(pollUntilDone: true)
        } catch {
            errorMessage = error.localizedDescription
            statusMessage = "Playlist translation failed"
            appendLog(level: "ERROR", message: error.localizedDescription)
        }
    }

    func refreshDeviceTransfers(pollUntilDone: Bool = false) async {
        let targets = devices.filter { $0.mounted && $0.isMacDroidCloudStorage }
        if targets.isEmpty {
            deviceTransfers.removeAll()
            transferMonitorTask?.cancel()
            transferMonitorTask = nil
            return
        }

        let results = await Self.scanDeviceTransfers(targets)
        deviceTransfers = results

        let anyActive = results.values.contains(where: \.isTransferring)
        if anyActive && pollUntilDone {
            if transferMonitorTask == nil {
                transferMonitorTask = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(2))
                        guard let self, !Task.isCancelled else { break }
                        let curTargets = self.devices.filter { $0.mounted && $0.isMacDroidCloudStorage }
                        if curTargets.isEmpty {
                            self.deviceTransfers.removeAll()
                            break
                        }
                        let updated = await Self.scanDeviceTransfers(curTargets)
                        self.deviceTransfers = updated
                        if !updated.values.contains(where: \.isTransferring) {
                            break
                        }
                    }
                    self?.transferMonitorTask = nil
                }
            }
        } else if !anyActive {
            transferMonitorTask?.cancel()
            transferMonitorTask = nil
        }
    }

    private nonisolated static func scanDeviceTransfers(_ targets: [DeviceProfile]) async -> [String: DeviceTransferStatus] {
        await Task.detached(priority: .utility) {
            let keys: Set<URLResourceKey> = [
                .ubiquitousItemIsUploadedKey,
                .ubiquitousItemIsUploadingKey,
                .ubiquitousItemUploadingErrorKey,
            ]
            let keyArray = Array(keys)
            var out: [String: DeviceTransferStatus] = [:]

            for dev in targets {
                let root = URL(fileURLWithPath: dev.mount_path)
                var dirs: [(URL, String)] = []
                let musicURL = dev.music_dir.isEmpty ? root : root.appendingPathComponent(dev.music_dir)
                dirs.append((musicURL, "mp3"))
                if !dev.playlists_dir.isEmpty {
                    dirs.append((root.appendingPathComponent(dev.playlists_dir), "m3u8"))
                }

                var total = 0
                var uploaded = 0
                var uploading = 0
                var errors = 0

                for (dirURL, ext) in dirs {
                    guard let items = try? FileManager.default.contentsOfDirectory(
                        at: dirURL,
                        includingPropertiesForKeys: keyArray,
                        options: [.skipsHiddenFiles]
                    ) else { continue }

                    for fileURL in items where fileURL.pathExtension.lowercased() == ext {
                        guard let vals = try? fileURL.resourceValues(forKeys: keys) else { continue }
                        if vals.ubiquitousItemIsUploaded == nil && vals.ubiquitousItemIsUploading == nil {
                            continue
                        }
                        total += 1
                        if vals.ubiquitousItemUploadingError != nil {
                            errors += 1
                        }
                        if vals.ubiquitousItemIsUploading == true {
                            uploading += 1
                        } else if vals.ubiquitousItemIsUploaded == true {
                            uploaded += 1
                        }
                    }
                }

                if total > 0 {
                    out[dev.name] = DeviceTransferStatus(
                        total: total,
                        uploaded: uploaded,
                        uploading: uploading,
                        errors: errors,
                        checkedAt: Date()
                    )
                }
            }
            return out
        }.value
    }

    func cancelActiveJob() {
        activeHandle?.cancel()
        statusMessage = "Cancelling…"
    }

    func previewDeduplicate(
        playlists: [String]?,
        exactOnly: Bool = false,
        matchVersions: Bool = true
    ) async -> DeduplicateReport? {
        await runDeduplicate(
            playlists: playlists,
            exactOnly: exactOnly,
            matchVersions: matchVersions,
            dryRun: true
        )
    }

    func applyDeduplicate(
        playlists: [String]?,
        exactOnly: Bool = false,
        matchVersions: Bool = true
    ) async -> DeduplicateReport? {
        let report = await runDeduplicate(
            playlists: playlists,
            exactOnly: exactOnly,
            matchVersions: matchVersions,
            dryRun: false
        )
        if let report {
            statusMessage = "Removed \(report.total_upstream_removed) upstream & \(report.total_local_removed) local duplicate(s)"
            await refreshState()
        }
        return report
    }

    private func runDeduplicate(
        playlists: [String]?,
        exactOnly: Bool,
        matchVersions: Bool,
        dryRun: Bool
    ) async -> DeduplicateReport? {
        var args = ["playlist-deduplicate"]
        if let playlists, !playlists.isEmpty {
            args.append("--names")
            args.append(contentsOf: playlists)
        } else {
            args.append("--all")
        }
        if exactOnly { args.append("--exact-only") }
        if !matchVersions { args.append("--no-versions") }
        if dryRun { args.append("--dry-run") }

        let handle = BridgeProcessHandle()
        activeHandle = handle
        activeProgress = JobProgress(
            phase: "deduplicate",
            current: dryRun ? "Scanning for duplicates…" : "Removing duplicates…",
            done: 0,
            total: 1,
            itemDone: 0,
            itemTotal: playlists?.count ?? standardPlaylists.count
        )
        defer {
            activeHandle = nil
            activeProgress = nil
        }

        do {
            var report: DeduplicateReport?
            for try await event in client.runStreaming(args, handle: handle) {
                switch event {
                case .log(let lvl, let msg):
                    appendLog(level: lvl, message: msg)
                case .progress(let prog):
                    activeProgress = prog
                case .result(let data):
                    report = try JSONDecoder().decode(DeduplicateReport.self, from: data)
                }
            }
            errorMessage = nil
            return report
        } catch {
            errorMessage = error.localizedDescription
            statusMessage = dryRun ? "Duplicate scan failed" : "Deduplication failed"
            appendLog(level: "ERROR", message: error.localizedDescription)
            return nil
        }
    }
}
