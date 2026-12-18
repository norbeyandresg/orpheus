import AppKit
import SwiftUI

private enum LibraryBrowserTab: String, CaseIterable {
    case local = "Local"
    case upstream = "YouTube Music"
}

struct LibraryView: View {
    @Bindable var store: AppStore
    let blendsOnly: Bool

    @State private var browserTab: LibraryBrowserTab = .local
    @State private var openedPlaylistName: String?
    @State private var selectedPlaylistNames: Set<String> = []
    @State private var selectedUpstreamIDs: Set<String> = []
    @State private var upstreamLoading = false
    @State private var searchText: String = ""
    @State private var trackFilter: String = ""
    @State private var showingBlendSheet = false
    @State private var showingOrphanSheet = false
    @State private var dedupTarget: DedupTarget?
    @State private var confirmFullSync = false
    @State private var pendingRemoval: (name: String, deleteDownloads: Bool)?
    @State private var pendingBatchRemoval: [String]?

    private var basePlaylists: [LocalPlaylist] {
        blendsOnly ? store.blends : store.standardPlaylists
    }

    private var filteredPlaylists: [LocalPlaylist] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return basePlaylists }
        return basePlaylists.filter {
            $0.name.lowercased().contains(q)
                || $0.sources.joined(separator: " ").lowercased().contains(q)
        }
    }

    private var openedPlaylist: LocalPlaylist? {
        guard let name = openedPlaylistName else { return nil }
        return basePlaylists.first(where: { $0.name == name })
    }

    var body: some View {
        VStack(spacing: 0) {
            libraryHeader

            if let playlist = openedPlaylist {
                PlaylistDetailView(
                    store: store,
                    playlist: playlist,
                    trackFilter: trackFilter,
                    onBack: {
                        searchText = ""
                        trackFilter = ""
                        openedPlaylistName = nil
                    },
                    onDeduplicate: {
                        dedupTarget = DedupTarget(playlists: [playlist.name])
                    },
                    onRemove: { deleteDownloads in
                        pendingRemoval = (playlist.name, deleteDownloads)
                    }
                )
            } else if !blendsOnly && browserTab == .upstream {
                UpstreamPlaylistsView(
                    store: store,
                    searchText: $searchText,
                    selectedIDs: $selectedUpstreamIDs,
                    loading: $upstreamLoading,
                    onSyncStarted: {
                        withAnimation(.snappy(duration: 0.18)) {
                            browserTab = .local
                        }
                    }
                )
            } else {
                playlistGridView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .sheet(isPresented: $showingBlendSheet) {
            CreateBlendSheet(store: store)
        }
        .sheet(isPresented: $showingOrphanSheet) {
            OrphanAudioCleanupSheet(store: store)
        }
        .sheet(item: $dedupTarget) { target in
            DeduplicateSheet(store: store, target: target)
        }
        .confirmationDialog(
            "Sync all upstream playlists?",
            isPresented: $confirmFullSync,
            titleVisibility: .visible
        ) {
            Button("Full Sync") {
                Task { await store.runSync(all: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Downloads new tracks, prunes removed tracks, and updates all blends.")
        }
        .confirmationDialog(
            pendingRemoval?.deleteDownloads == true
                ? "Delete audio & playlist files for '\(pendingRemoval?.name ?? "")'?"
                : "Remove '\(pendingRemoval?.name ?? "")' playlist files?",
            isPresented: Binding(
                get: { pendingRemoval != nil },
                set: { if !$0 { pendingRemoval = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(
                pendingRemoval?.deleteDownloads == true ? "Delete Audio & Files" : "Remove Files",
                role: .destructive
            ) {
                if let item = pendingRemoval {
                    pendingRemoval = nil
                    if openedPlaylistName == item.name {
                        openedPlaylistName = nil
                    }
                    Task {
                        await store.removePlaylist(name: item.name, deleteDownloads: item.deleteDownloads)
                    }
                }
            }
            Button("Cancel", role: .cancel) {
                pendingRemoval = nil
            }
        } message: {
            if pendingRemoval?.deleteDownloads == true {
                Text("Tracks shared with other playlists or blends will be kept automatically.")
            } else {
                Text("Removes the .m3u8 files locally and keeps downloaded .mp3 files.")
            }
        }
        .confirmationDialog(
            "Delete \(pendingBatchRemoval?.count ?? 0) selected playlist(s)?",
            isPresented: Binding(
                get: { pendingBatchRemoval != nil },
                set: { if !$0 { pendingBatchRemoval = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete Playlists & Audio", role: .destructive) {
                if let names = pendingBatchRemoval {
                    pendingBatchRemoval = nil
                    selectedPlaylistNames.removeAll()
                    Task { await store.removePlaylists(names: names, deleteDownloads: true) }
                }
            }
            Button("Remove .m3u8 Only (Keep Audio)") {
                if let names = pendingBatchRemoval {
                    pendingBatchRemoval = nil
                    selectedPlaylistNames.removeAll()
                    Task { await store.removePlaylists(names: names, deleteDownloads: false) }
                }
            }
            Button("Cancel", role: .cancel) {
                pendingBatchRemoval = nil
            }
        } message: {
            Text("Delete Playlists & Audio removes unshared .mp3 files while keeping tracks still used by unselected playlists.")
        }
        .onAppear {
            publishQuickActions()
        }
        .onChange(of: blendsOnly) {
            browserTab = .local
            openedPlaylistName = nil
            selectedPlaylistNames.removeAll()
            selectedUpstreamIDs.removeAll()
            searchText = ""
            trackFilter = ""
            publishQuickActions()
        }
        .onChange(of: browserTab) {
            selectedPlaylistNames.removeAll()
            if browserTab == .upstream && store.upstreamPlaylists.isEmpty && !upstreamLoading {
                upstreamLoading = true
                Task {
                    _ = await store.fetchUpstreamPlaylists()
                    upstreamLoading = false
                    publishQuickActions()
                }
            }
            publishQuickActions()
        }
        .onChange(of: openedPlaylistName) {
            publishQuickActions()
        }
        .onChange(of: selectedPlaylistNames) {
            publishQuickActions()
        }
        .onChange(of: selectedUpstreamIDs) {
            publishQuickActions()
        }
        .onChange(of: store.playlists.count) {
            publishQuickActions()
        }
        .onChange(of: store.activeProgress == nil) {
            publishQuickActions()
        }
    }

    private func publishQuickActions() {
        let busy = store.activeProgress != nil
        var actions: [OrpheusQuickAction] = []

        if let pl = openedPlaylist {
            actions.append(
                OrpheusQuickAction(
                    id: "pl-play",
                    title: "Play Playlist",
                    subtitle: pl.name,
                    systemImage: "play.fill",
                    isDisabled: pl.downloadedCount == 0
                ) {
                    store.player.playPlaylist(pl, libraryPath: store.libraryPath, shuffle: false)
                }
            )
            actions.append(
                OrpheusQuickAction(
                    id: "pl-shuffle",
                    title: "Smart Shuffle",
                    subtitle: "Artist-balanced shuffle",
                    systemImage: "shuffle",
                    isAccent: true,
                    isDisabled: pl.downloadedCount == 0
                ) {
                    store.player.playPlaylist(pl, libraryPath: store.libraryPath, shuffle: true)
                }
            )
            if pl.is_blend {
                actions.append(
                    OrpheusQuickAction(
                        id: "pl-update-blend",
                        title: "Update Blend",
                        subtitle: "Regenerate from source playlists",
                        systemImage: "arrow.triangle.2.circlepath",
                        isDisabled: busy
                    ) {
                        Task { await store.updateBlend(name: pl.name) }
                    }
                )
            } else {
                actions.append(
                    OrpheusQuickAction(
                        id: "pl-download",
                        title: "Download & Sync",
                        subtitle: "Sync '\(pl.name)' from YouTube Music",
                        systemImage: "arrow.down.circle",
                        isDisabled: busy
                    ) {
                        Task { await store.runSync(all: false, titles: [pl.name]) }
                    }
                )
                actions.append(
                    OrpheusQuickAction(
                        id: "pl-dedup",
                        title: "Deduplicate Tracks…",
                        subtitle: "Scan local & YT Music duplicates",
                        systemImage: "scissors",
                        isDisabled: busy
                    ) {
                        dedupTarget = DedupTarget(playlists: [pl.name])
                    }
                )
            }
        } else if !blendsOnly && browserTab == .upstream {
            let filteredCount = store.upstreamPlaylists.filter {
                let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return q.isEmpty || $0.title.lowercased().contains(q)
            }.count
            if !selectedUpstreamIDs.isEmpty {
                let ids = Array(selectedUpstreamIDs)
                actions.append(
                    OrpheusQuickAction(
                        id: "up-download-selected",
                        title: "Download Selected (\(ids.count))",
                        subtitle: "Sync checked YouTube Music playlists",
                        systemImage: "arrow.down.circle.fill",
                        isAccent: true,
                        isDisabled: busy
                    ) {
                        selectedUpstreamIDs.removeAll()
                        withAnimation(.snappy(duration: 0.18)) { browserTab = .local }
                        Task { await store.runSync(all: false, ids: ids) }
                    }
                )
            }
            actions.append(
                OrpheusQuickAction(
                    id: "up-select-all",
                    title: "Select All Upstream",
                    subtitle: "\(filteredCount) playlist(s)",
                    systemImage: "checkmark.circle",
                    isDisabled: filteredCount == 0
                ) {
                    let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    let visible = store.upstreamPlaylists.filter { q.isEmpty || $0.title.lowercased().contains(q) }
                    selectedUpstreamIDs = Set(visible.compactMap(\.playlistId))
                }
            )
            if !selectedUpstreamIDs.isEmpty {
                actions.append(
                    OrpheusQuickAction(
                        id: "up-clear",
                        title: "Clear Selection",
                        systemImage: "xmark.circle"
                    ) {
                        selectedUpstreamIDs.removeAll()
                    }
                )
            }
            actions.append(
                OrpheusQuickAction(
                    id: "up-full-sync",
                    title: "Full Sync All Playlists",
                    subtitle: "Download new tracks & update blends",
                    systemImage: "arrow.triangle.2.circlepath.circle",
                    isDisabled: busy
                ) {
                    confirmFullSync = true
                }
            )
        } else if !selectedPlaylistNames.isEmpty {
            let names = Array(selectedPlaylistNames)
            let count = names.count
            let selectedPlayable = basePlaylists.filter {
                selectedPlaylistNames.contains($0.name) && $0.downloadedCount > 0
            }
            actions.append(
                OrpheusQuickAction(
                    id: "sel-shuffle",
                    title: "Smart Shuffle (\(count))",
                    subtitle: "Play downloaded tracks from selection",
                    systemImage: "shuffle",
                    isAccent: true,
                    isDisabled: selectedPlayable.isEmpty
                ) {
                    store.player.playPlaylists(
                        selectedPlayable,
                        libraryPath: store.libraryPath,
                        shuffle: true,
                        label: selectedPlayable.count == 1 ? selectedPlayable[0].name : "\(selectedPlayable.count) Selected Playlists"
                    )
                }
            )
            if blendsOnly {
                actions.append(
                    OrpheusQuickAction(
                        id: "sel-update-blends",
                        title: "Update Blends (\(count))",
                        systemImage: "arrow.triangle.2.circlepath",
                        isDisabled: busy
                    ) {
                        selectedPlaylistNames.removeAll()
                        Task {
                            for n in names { await store.updateBlend(name: n) }
                        }
                    }
                )
            } else {
                actions.append(
                    OrpheusQuickAction(
                        id: "sel-download",
                        title: "Download Selected (\(count))",
                        systemImage: "arrow.down.circle.fill",
                        isDisabled: busy
                    ) {
                        selectedPlaylistNames.removeAll()
                        Task { await store.runSync(all: false, titles: names) }
                    }
                )
                actions.append(
                    OrpheusQuickAction(
                        id: "sel-dedup",
                        title: "Deduplicate Selected…",
                        systemImage: "scissors",
                        isDisabled: busy
                    ) {
                        selectedPlaylistNames.removeAll()
                        dedupTarget = DedupTarget(playlists: names)
                    }
                )
            }
            actions.append(
                OrpheusQuickAction(
                    id: "sel-delete",
                    title: "Delete Selected (\(count))…",
                    subtitle: "Remove playlists and optionally local audio",
                    systemImage: "trash",
                    isDisabled: busy
                ) {
                    pendingBatchRemoval = names
                }
            )
            actions.append(
                OrpheusQuickAction(
                    id: "sel-clear",
                    title: "Clear Selection",
                    systemImage: "xmark.circle"
                ) {
                    selectedPlaylistNames.removeAll()
                }
            )
        } else if blendsOnly {
            actions.append(
                OrpheusQuickAction(
                    id: "blends-new",
                    title: "New Blend…",
                    subtitle: "Mix 2+ local playlists",
                    systemImage: "plus",
                    isAccent: true,
                    isDisabled: store.standardPlaylists.count < 2 || busy
                ) {
                    showingBlendSheet = true
                }
            )
            actions.append(
                OrpheusQuickAction(
                    id: "blends-shuffle",
                    title: "Smart Shuffle All Blends",
                    systemImage: "shuffle",
                    isDisabled: basePlaylists.allSatisfy { $0.downloadedCount == 0 }
                ) {
                    store.player.playPlaylists(
                        basePlaylists.filter { $0.downloadedCount > 0 },
                        libraryPath: store.libraryPath,
                        shuffle: true,
                        label: "All Blends"
                    )
                }
            )
        } else {
            actions.append(
                OrpheusQuickAction(
                    id: "lib-shuffle",
                    title: "Smart Shuffle Library",
                    subtitle: "Artist-balanced shuffle across all tracks",
                    systemImage: "shuffle",
                    isAccent: true,
                    isDisabled: basePlaylists.allSatisfy { $0.downloadedCount == 0 }
                ) {
                    store.player.playPlaylists(
                        basePlaylists.filter { $0.downloadedCount > 0 },
                        libraryPath: store.libraryPath,
                        shuffle: true,
                        label: "Library Mix"
                    )
                }
            )
            actions.append(
                OrpheusQuickAction(
                    id: "lib-dedup",
                    title: "Deduplicate Playlists…",
                    subtitle: "Scan local & YT Music duplicates",
                    systemImage: "scissors",
                    isDisabled: basePlaylists.isEmpty || busy
                ) {
                    dedupTarget = DedupTarget(playlists: nil)
                }
            )
            actions.append(
                OrpheusQuickAction(
                    id: "lib-orphans",
                    title: "Clean Up Orphaned Audio…",
                    subtitle: "Remove .mp3 files not in any playlist",
                    systemImage: "trash.slash",
                    isDisabled: busy
                ) {
                    showingOrphanSheet = true
                }
            )
            actions.append(
                OrpheusQuickAction(
                    id: "lib-browse-ytm",
                    title: "Browse YouTube Music",
                    subtitle: "Select upstream playlists to download",
                    systemImage: "arrow.down.circle",
                    isDisabled: busy
                ) {
                    withAnimation(.snappy(duration: 0.16)) { browserTab = .upstream }
                }
            )
            actions.append(
                OrpheusQuickAction(
                    id: "lib-full-sync",
                    title: "Full Sync All Playlists",
                    subtitle: "Download new tracks & update blends",
                    systemImage: "arrow.triangle.2.circlepath.circle",
                    isDisabled: busy
                ) {
                    confirmFullSync = true
                }
            )
        }

        actions.append(
            OrpheusQuickAction(
                id: "lib-refresh",
                title: "Refresh",
                subtitle: "Reload playlists, upstream & devices (⌘R)",
                systemImage: "arrow.clockwise",
                isDisabled: store.isLoading || busy
            ) {
                if !blendsOnly && browserTab == .upstream {
                    upstreamLoading = true
                    Task {
                        _ = await store.fetchUpstreamPlaylists()
                        upstreamLoading = false
                    }
                } else {
                    Task { await store.refreshState(includeUpstream: true) }
                }
            }
        )

        store.quickActions = actions
    }

    private var libraryHeader: some View {
        ZStack {
            OrpheusSearchField(
                text: openedPlaylist == nil ? $searchText : $trackFilter,
                prompt: openedPlaylist == nil
                    ? (blendsOnly ? "Search blends" : (browserTab == .upstream ? "Search YouTube Music playlists" : "Search playlists"))
                    : "Search tracks in \(openedPlaylist?.name ?? "")",
                width: nil,
                maxWidth: 380
            )
            .padding(.horizontal, 195)

            HStack(spacing: 10) {
                if let pl = openedPlaylist {
                    OrpheusHeaderIconButton(
                        systemImage: "chevron.left",
                        helpText: "Back to playlists grid"
                    ) {
                        searchText = ""
                        trackFilter = ""
                        openedPlaylistName = nil
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(pl.name)
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                        Text("\(pl.tracks.count) tracks")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    HStack(spacing: 8) {
                        let infoText = !blendsOnly && browserTab == .upstream
                            ? "\(store.upstreamPlaylists.count) upstream"
                            : "\(basePlaylists.count) " + (blendsOnly ? (basePlaylists.count == 1 ? "blend" : "blends") : (basePlaylists.count == 1 ? "playlist" : "playlists"))
                        Text(infoText)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize()

                        if !selectedPlaylistNames.isEmpty {
                            Button {
                                selectedPlaylistNames.removeAll()
                            } label: {
                                Label("\(selectedPlaylistNames.count) selected", systemImage: "xmark.circle.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(OrpheusTheme.cyan)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(OrpheusTheme.cyan.opacity(0.12), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .help("Clear selected playlists")
                        } else if !blendsOnly && browserTab == .upstream && !selectedUpstreamIDs.isEmpty {
                            Text("· \(selectedUpstreamIDs.count) selected")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(OrpheusTheme.cyan)
                                .lineLimit(1)
                        }
                    }
                }

                Spacer(minLength: 12)

                if let pl = openedPlaylist {
                    SyncStatusBadge(
                        status: pl.syncStatus(upstreamCount: store.upstreamCount(for: pl.name)),
                        compact: true
                    )
                } else if !blendsOnly {
                    HStack(spacing: 2) {
                        ForEach(LibraryBrowserTab.allCases, id: \.self) { tab in
                            let isActive = browserTab == tab
                            Button {
                                withAnimation(.snappy(duration: 0.16)) {
                                    browserTab = tab
                                }
                            } label: {
                                Text(tab.rawValue)
                                    .font(.caption.weight(isActive ? .semibold : .medium))
                                    .foregroundStyle(isActive ? Color(red: 0.03, green: 0.08, blue: 0.10) : .secondary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(
                                        isActive
                                            ? AnyShapeStyle(OrpheusTheme.brandGradient)
                                            : AnyShapeStyle(Color.clear),
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(3)
                    .background(Color.white.opacity(0.06), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75))
                } else {
                    Button {
                        showingBlendSheet = true
                    } label: {
                        Label("New Blend", systemImage: "plus")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(OrpheusPrimaryButtonStyle())
                    .disabled(store.standardPlaylists.count < 2 || store.activeProgress != nil)
                    .help("Combine two or more local playlists into a blend")
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 10)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.white.opacity(0.07))
                .frame(height: 1)
        }
    }

    private var playlistGridView: some View {
        Group {
            if basePlaylists.isEmpty {
                ContentUnavailableView {
                    Label(blendsOnly ? "No Blends" : "No Playlists", systemImage: blendsOnly ? "sparkles.rectangle.stack" : "music.note.list")
                } description: {
                    Text(
                        blendsOnly
                            ? "Combine two or more playlists into a blend."
                            : "Browse YouTube Music playlists to pick what to download, or run Full Sync."
                    )
                } actions: {
                    if blendsOnly {
                        Button("New Blend") { showingBlendSheet = true }
                            .buttonStyle(OrpheusPrimaryButtonStyle())
                            .disabled(store.standardPlaylists.count < 2)
                    } else {
                        HStack(spacing: 10) {
                            Button("Browse YouTube Music") {
                                withAnimation(.snappy(duration: 0.16)) {
                                    browserTab = .upstream
                                }
                            }
                            .buttonStyle(OrpheusPrimaryButtonStyle())

                            Button("Full Sync") {
                                confirmFullSync = true
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredPlaylists.isEmpty {
                ContentUnavailableView.search(text: searchText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 165, maximum: 205), spacing: 22)],
                        spacing: 24
                    ) {
                        ForEach(filteredPlaylists) { playlist in
                            PlaylistTileCard(
                                playlist: playlist,
                                libraryPath: store.libraryPath,
                                upstreamCount: store.upstreamCount(for: playlist.name),
                                isSelected: selectedPlaylistNames.contains(playlist.name),
                                selectionActive: !selectedPlaylistNames.isEmpty,
                                selectedCount: selectedPlaylistNames.count,
                                isActivePlayback: store.player.sourceLabel == playlist.name && store.player.currentTrack != nil,
                                isPlayingNow: store.player.sourceLabel == playlist.name && store.player.isPlaying,
                                onToggleSelect: {
                                    if selectedPlaylistNames.contains(playlist.name) {
                                        selectedPlaylistNames.remove(playlist.name)
                                    } else {
                                        selectedPlaylistNames.insert(playlist.name)
                                    }
                                },
                                onOpen: {
                                    searchText = ""
                                    openedPlaylistName = playlist.name
                                },
                                onPlay: {
                                    store.player.playPlaylist(playlist, libraryPath: store.libraryPath, shuffle: false)
                                },
                                onShuffle: {
                                    store.player.playPlaylist(playlist, libraryPath: store.libraryPath, shuffle: true)
                                },
                                onSyncPlaylist: {
                                    Task { await store.runSync(all: false, titles: [playlist.name]) }
                                },
                                onUpdateBlend: {
                                    Task { await store.updateBlend(name: playlist.name) }
                                },
                                onDeduplicate: {
                                    dedupTarget = DedupTarget(playlists: [playlist.name])
                                },
                                onRemove: { deleteDownloads in
                                    pendingRemoval = (playlist.name, deleteDownloads)
                                },
                                onBatchDeleteSelected: {
                                    pendingBatchRemoval = Array(selectedPlaylistNames)
                                }
                            )
                        }
                    }
                    .padding(24)
                }
            }
        }
    }
}

private struct SyncStatusBadge: View {
    let status: PlaylistSyncStatus
    var compact: Bool = true

    private var symbolName: String {
        switch status {
        case .notSynced: "arrow.down.circle"
        case .partiallySynced: "circle.lefthalf.filled"
        case .fullSynced: "checkmark.circle.fill"
        }
    }

    private var tint: Color {
        switch status {
        case .notSynced: Color.white.opacity(0.75)
        case .partiallySynced: Color.orange
        case .fullSynced: OrpheusTheme.emerald
        }
    }

    private var helpText: String {
        switch status {
        case .notSynced(let total):
            "Not synced — 0/\(total) track(s) downloaded locally"
        case .partiallySynced(let synced, let total):
            "Partially synced — \(synced)/\(total) track(s) downloaded locally"
        case .fullSynced(let total):
            "Full synced — all \(total) track(s) downloaded locally"
        }
    }

    var body: some View {
        Group {
            if compact {
                Image(systemName: symbolName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 24, height: 24)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(
                        Circle()
                            .strokeBorder(tint.opacity(0.35), lineWidth: 0.75)
                    )
            } else {
                Label(status.label, systemImage: symbolName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(tint)
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(tint.opacity(0.14), in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(tint.opacity(0.30), lineWidth: 0.75)
                    )
                    .fixedSize()
            }
        }
        .help(helpText)
    }
}

private struct PlaylistTileCard: View {
    let playlist: LocalPlaylist
    let libraryPath: String
    let upstreamCount: Int?
    let isSelected: Bool
    let selectionActive: Bool
    let selectedCount: Int
    let isActivePlayback: Bool
    let isPlayingNow: Bool
    let onToggleSelect: () -> Void
    let onOpen: () -> Void
    let onPlay: () -> Void
    let onShuffle: () -> Void
    let onSyncPlaylist: () -> Void
    let onUpdateBlend: () -> Void
    let onDeduplicate: () -> Void
    let onRemove: (Bool) -> Void
    let onBatchDeleteSelected: () -> Void

    @State private var isHovered = false

    private var syncStatus: PlaylistSyncStatus {
        playlist.syncStatus(upstreamCount: upstreamCount)
    }

    private var subtitleText: String {
        let dur = playlist.formattedTotalDuration
        let prefix: String
        switch syncStatus {
        case .notSynced(let total):
            prefix = "0/\(total) synced"
        case .partiallySynced(let synced, let total):
            prefix = "\(synced)/\(total) synced"
        case .fullSynced(let total):
            prefix = "\(total) " + (total == 1 ? "track" : "tracks")
        }
        return dur.isEmpty ? prefix : "\(prefix) · \(dur)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topLeading) {
                Button(action: onOpen) {
                    ZStack(alignment: .topTrailing) {
                        PlaylistArtworkView(
                            playlist: playlist,
                            libraryPath: libraryPath,
                            cornerRadius: 12
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(
                                    isSelected
                                        ? AnyShapeStyle(OrpheusTheme.brandGradient)
                                        : AnyShapeStyle(Color.white.opacity(isHovered ? 0.16 : 0.08)),
                                    lineWidth: isSelected ? 2.5 : 0.75
                                )
                        )
                        .scaleEffect(isHovered ? 1.02 : 1.0)
                        .animation(.easeOut(duration: 0.15), value: isHovered)

                        HStack(spacing: 5) {
                            if playlist.is_blend {
                                Label("Blend", systemImage: "sparkles")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(OrpheusTheme.cyan)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(.ultraThinMaterial, in: Capsule())
                                    .overlay(
                                        Capsule()
                                            .strokeBorder(OrpheusTheme.cyan.opacity(0.35), lineWidth: 0.75)
                                    )
                            }
                            SyncStatusBadge(status: syncStatus, compact: true)
                        }
                        .padding(8)
                    }
                }
                .buttonStyle(.plain)

                if playlist.downloadedCount > 0 && (isHovered || isActivePlayback) {
                    HStack(spacing: 6) {
                        Button(action: onShuffle) {
                            Image(systemName: "shuffle")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 28, height: 28)
                                .background(.ultraThinMaterial, in: Circle())
                                .overlay(Circle().strokeBorder(Color.white.opacity(0.20), lineWidth: 0.75))
                        }
                        .buttonStyle(.plain)
                        .help("Smart Shuffle '\(playlist.name)'")

                        Button(action: onPlay) {
                            Image(systemName: isPlayingNow ? "waveform" : "play.fill")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(Color(red: 0.03, green: 0.08, blue: 0.10))
                                .frame(width: 30, height: 30)
                                .background(OrpheusTheme.brandGradient, in: Circle())
                                .shadow(color: OrpheusTheme.cyan.opacity(0.35), radius: 6, y: 2)
                        }
                        .buttonStyle(.plain)
                        .help("Play '\(playlist.name)'")
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                }

                if isSelected || selectionActive || isHovered {
                    Button(action: onToggleSelect) {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 20, weight: .semibold))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(
                                isSelected ? Color(red: 0.03, green: 0.08, blue: 0.10) : Color.white.opacity(0.9),
                                isSelected ? OrpheusTheme.cyan : Color.black.opacity(0.50)
                            )
                            .padding(8)
                    }
                    .buttonStyle(.plain)
                    .help(isSelected ? "Deselect \(playlist.name)" : "Select \(playlist.name) for download")
                }
            }

            Button(action: onOpen) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(playlist.name)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(subtitleText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if playlist.is_blend && !playlist.sources.isEmpty {
                        Text(playlist.sources.joined(separator: " + "))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .onHover { hovering in
            isHovered = hovering
        }
        .contextMenu {
            Button("Open Playlist") { onOpen() }
            if playlist.downloadedCount > 0 {
                Button("Play Playlist") { onPlay() }
                Button("Smart Shuffle Playlist") { onShuffle() }
            }
            Divider()
            Button(isSelected ? "Deselect" : "Select") { onToggleSelect() }
            if playlist.is_blend {
                Button("Update Blend") { onUpdateBlend() }
            } else {
                Button("Download / Sync Playlist") { onSyncPlaylist() }
            }
            Button("Remove Duplicates…") { onDeduplicate() }
            Divider()
            if isSelected && selectedCount > 1 {
                Button("Delete \(selectedCount) Selected Playlists…", role: .destructive) {
                    onBatchDeleteSelected()
                }
                Divider()
            }
            Button("Remove .m3u8 Only (Keep Audio)") { onRemove(false) }
            Button("Delete Audio & Playlist", role: .destructive) { onRemove(true) }
        }
        .help("\(playlist.name) (\(subtitleText)) — click to open")
    }
}

private struct PlaylistDetailView: View {
    @Bindable var store: AppStore
    let playlist: LocalPlaylist
    let trackFilter: String
    let onBack: () -> Void
    let onDeduplicate: () -> Void
    let onRemove: (Bool) -> Void

    private var filteredIndexedTracks: [(offset: Int, element: TrackItem)] {
        let q = trackFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let indexed = Array(playlist.tracks.enumerated())
        guard !q.isEmpty else { return indexed }
        return indexed.filter {
            $0.element.displayTitle.lowercased().contains(q)
                || ($0.element.videoId?.lowercased().contains(q) ?? false)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 22) {
                PlaylistArtworkView(
                    playlist: playlist,
                    libraryPath: store.libraryPath,
                    cornerRadius: 16
                )
                .frame(width: 132, height: 132)
                .shadow(color: .black.opacity(0.35), radius: 14, y: 6)

                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 8) {
                            Text(playlist.is_blend ? "BLEND" : "PLAYLIST")
                                .font(.caption2.weight(.bold))
                                .tracking(0.8)
                                .foregroundStyle(playlist.is_blend ? OrpheusTheme.cyan : .secondary)

                            SyncStatusBadge(
                                status: playlist.syncStatus(upstreamCount: store.upstreamCount(for: playlist.name)),
                                compact: false
                            )
                        }

                        Text(playlist.name)
                            .font(.title.weight(.bold))
                            .lineLimit(2)

                        let dur = playlist.formattedTotalDuration
                        HStack(spacing: 6) {
                            Text("\(playlist.tracks.count) tracks" + (dur.isEmpty ? "" : " · \(dur)"))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            if playlist.is_blend && !playlist.sources.isEmpty {
                                Text("· \(playlist.sources.joined(separator: ", "))")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                            }
                        }
                    }

                    HStack(spacing: 8) {
                        Button {
                            store.player.playPlaylist(playlist, libraryPath: store.libraryPath, shuffle: false)
                        } label: {
                            Label("Play", systemImage: "play.fill")
                        }
                        .buttonStyle(OrpheusPrimaryButtonStyle())
                        .fixedSize()
                        .disabled(playlist.downloadedCount == 0)
                        .help(
                            playlist.downloadedCount == 0
                                ? "No downloaded tracks in '\(playlist.name)' yet"
                                : "Play '\(playlist.name)'"
                        )

                        Button {
                            store.player.playPlaylist(playlist, libraryPath: store.libraryPath, shuffle: true)
                        } label: {
                            Label("Shuffle", systemImage: "shuffle")
                        }
                        .buttonStyle(.bordered)
                        .fixedSize()
                        .disabled(playlist.downloadedCount == 0)
                        .help(
                            playlist.downloadedCount == 0
                                ? "No downloaded tracks in '\(playlist.name)' yet"
                                : "Smart Shuffle '\(playlist.name)' (artist-balanced)"
                        )

                        if playlist.is_blend {
                            Button {
                                Task { await store.updateBlend(name: playlist.name) }
                            } label: {
                                Label("Update", systemImage: "arrow.triangle.2.circlepath")
                            }
                            .buttonStyle(.bordered)
                            .fixedSize()
                            .disabled(store.activeProgress != nil)
                            .help("Regenerate '\(playlist.name)' from its source playlists")
                        } else {
                            Button {
                                onDeduplicate()
                            } label: {
                                Label("Deduplicate", systemImage: "scissors")
                            }
                            .buttonStyle(.bordered)
                            .fixedSize()
                            .disabled(store.activeProgress != nil)
                            .help("Remove duplicate tracks locally and on YouTube Music")

                            Button {
                                Task { await store.runSync(all: false, titles: [playlist.name]) }
                            } label: {
                                Label("Download", systemImage: "arrow.down.circle")
                            }
                            .buttonStyle(.bordered)
                            .fixedSize()
                            .disabled(store.activeProgress != nil)
                            .help("Download & sync '\(playlist.name)' from YouTube Music")
                        }

                        Menu {
                            Button("Back to Grid") { onBack() }
                            Button("Remove Duplicates…") { onDeduplicate() }
                            Divider()
                            Button("Remove Playlist Files") { onRemove(false) }
                            Button("Delete Audio & Playlist", role: .destructive) { onRemove(true) }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .help("More playlist actions")
                    }
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 18)
            .background(OrpheusTheme.obsidian.opacity(0.24))
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(Color.white.opacity(0.07))
                    .frame(height: 1)
            }

            if filteredIndexedTracks.isEmpty {
                ContentUnavailableView.search(text: trackFilter)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(filteredIndexedTracks, id: \.offset) { offset, track in
                            PlaylistTrackRow(
                                store: store,
                                playlist: playlist,
                                trackNumber: offset + 1,
                                track: track
                            )
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .padding(.bottom, store.player.currentTrack != nil ? 86 : 16)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

private struct PlaylistTrackRow: View {
    @Bindable var store: AppStore
    let playlist: LocalPlaylist
    let trackNumber: Int
    let track: TrackItem

    @State private var isHovered = false
    @State private var metadata: TrackMetadata?

    private var isPlayingThisTrack: Bool {
        track.videoId != nil && store.player.currentTrack?.videoId == track.videoId
    }

    private var subtitleText: String? {
        if !track.isSynced {
            return "Not downloaded locally"
        }
        let artist = metadata?.artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let album = metadata?.album?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !artist.isEmpty && !album.isEmpty {
            return "\(artist) · \(album)"
        }
        if !artist.isEmpty { return artist }
        if !album.isEmpty { return album }
        return nil
    }

    private func toggleOrPlayTrack() {
        guard track.isSynced else { return }
        if isPlayingThisTrack {
            store.player.togglePlayPause()
        } else {
            store.player.playPlaylist(
                playlist,
                libraryPath: store.libraryPath,
                startingAtVideoId: track.videoId,
                shuffle: false
            )
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            Button(action: toggleOrPlayTrack) {
                Group {
                    if isPlayingThisTrack {
                        Image(systemName: store.player.isPlaying ? "waveform" : "play.fill")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(OrpheusTheme.brandGradient)
                    } else if isHovered && track.isSynced {
                        Image(systemName: "play.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.primary)
                    } else {
                        Text("\(trackNumber)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
                .frame(width: 26, alignment: .center)
            }
            .buttonStyle(.plain)
            .disabled(!track.isSynced)
            .help(track.isSynced ? (isPlayingThisTrack ? "Play/Pause" : "Play from here") : "Not downloaded locally")

            TrackThumbnailView(
                videoId: track.videoId,
                libraryPath: store.libraryPath
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(track.displayTitle)
                    .font(.body.weight(isPlayingThisTrack ? .semibold : .regular))
                    .foregroundStyle(
                        isPlayingThisTrack
                            ? AnyShapeStyle(OrpheusTheme.brandGradient)
                            : AnyShapeStyle(track.isSynced ? Color.primary : Color.secondary)
                    )
                    .lineLimit(1)

                if let sub = subtitleText {
                    Text(sub)
                        .font(.caption)
                        .foregroundStyle(track.isSynced ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.orange.opacity(0.85)))
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 10)

            if isHovered && track.isSynced {
                Button {
                    store.player.playNext(
                        track: track,
                        playlistName: playlist.name,
                        libraryPath: store.libraryPath
                    )
                } label: {
                    Image(systemName: "text.insert")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(5)
                        .background(Color.white.opacity(0.06), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Play Next")
            }

            Image(systemName: track.isSynced ? "checkmark.circle.fill" : "arrow.down.circle")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(track.isSynced ? OrpheusTheme.emerald.opacity(0.85) : Color.orange)
                .help(
                    track.isSynced
                        ? "Downloaded locally (\(track.videoId ?? "track").mp3)"
                        : "Not downloaded locally"
                )

            Text(track.formattedDuration)
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 42, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(
                    isPlayingThisTrack
                        ? OrpheusTheme.cyan.opacity(0.11)
                        : (isHovered ? Color.white.opacity(0.05) : .clear)
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    isPlayingThisTrack ? OrpheusTheme.cyan.opacity(0.28) : Color.clear,
                    lineWidth: 0.75
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onHover { hovering in
            isHovered = hovering
        }
        .onTapGesture(count: 2) {
            toggleOrPlayTrack()
        }
        .task(id: track.videoId) {
            guard track.isSynced, let vid = track.videoId, !vid.isEmpty else { return }
            metadata = await ArtworkCache.shared.metadata(for: vid, libraryPath: store.libraryPath)
        }
        .contextMenu {
            if track.isSynced {
                Button("Play Now") {
                    store.player.playPlaylist(
                        playlist,
                        libraryPath: store.libraryPath,
                        startingAtVideoId: track.videoId,
                        shuffle: false
                    )
                }
                Button("Play Next") {
                    store.player.playNext(
                        track: track,
                        playlistName: playlist.name,
                        libraryPath: store.libraryPath
                    )
                }
                Button("Add to Queue") {
                    store.player.enqueue(
                        track: track,
                        playlistName: playlist.name,
                        libraryPath: store.libraryPath
                    )
                }
                Divider()
            }
            if let vid = track.videoId {
                Button("Copy Video ID (\(vid))") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(vid, forType: .string)
                }
                let fileURL = URL(fileURLWithPath: store.libraryPath)
                    .appendingPathComponent("\(vid).mp3")
                Button("Reveal Audio in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                }
                .disabled(!FileManager.default.fileExists(atPath: fileURL.path))
            }
        }
    }
}

private struct UpstreamPlaylistsView: View {
    @Bindable var store: AppStore
    @Binding var searchText: String
    @Binding var selectedIDs: Set<String>
    @Binding var loading: Bool
    let onSyncStarted: () -> Void

    private var filteredUpstream: [UpstreamPlaylist] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.upstreamPlaylists }
        return store.upstreamPlaylists.filter { $0.title.lowercased().contains(q) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("\(filteredUpstream.count) YouTube Music playlist(s)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if !selectedIDs.isEmpty {
                    Text("· \(selectedIDs.count) selected")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(OrpheusTheme.cyan)
                }
                Spacer()
                if loading {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Select All") {
                        selectedIDs = Set(filteredUpstream.compactMap(\.playlistId))
                    }
                    .controlSize(.small)
                    .disabled(filteredUpstream.isEmpty)
                    .help("Select all visible upstream playlists")

                    Button("Clear") {
                        selectedIDs.removeAll()
                    }
                    .controlSize(.small)
                    .disabled(selectedIDs.isEmpty)
                    .help("Clear playlist selection")

                    Button {
                        let ids = Array(selectedIDs)
                        selectedIDs.removeAll()
                        onSyncStarted()
                        Task { await store.runSync(all: false, ids: ids) }
                    } label: {
                        Label("Download Selected (\(selectedIDs.count))", systemImage: "arrow.down.circle.fill")
                    }
                    .buttonStyle(OrpheusPrimaryButtonStyle())
                    .controlSize(.small)
                    .disabled(selectedIDs.isEmpty || store.activeProgress != nil)
                    .help("Download and sync the selected upstream playlists")
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 10)
            .overlay(alignment: .bottom) { Divider() }

            if loading && store.upstreamPlaylists.isEmpty {
                Spacer()
                ProgressView("Loading upstream playlists…")
                Spacer()
            } else if let err = store.upstreamError {
                Spacer()
                ContentUnavailableView {
                    Label("YouTube Music Unavailable", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(err)
                } actions: {
                    HStack(spacing: 12) {
                        Button("Retry") {
                            loading = true
                            Task {
                                _ = await store.fetchUpstreamPlaylists()
                                loading = false
                            }
                        }
                        SettingsLink {
                            Text("Open Settings (⌘,)")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                Spacer()
            } else if store.upstreamPlaylists.isEmpty {
                Spacer()
                ContentUnavailableView(
                    "No Upstream Playlists",
                    systemImage: "music.note.list",
                    description: Text("No playlists were returned from your YouTube Music library.")
                )
                Spacer()
            } else if filteredUpstream.isEmpty {
                Spacer()
                ContentUnavailableView.search(text: searchText)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(filteredUpstream) { pl in
                            let pid = pl.playlistId ?? ""
                            let isSelected = !pid.isEmpty && selectedIDs.contains(pid)
                            let localMatch = store.standardPlaylists.first {
                                let a = $0.name.lowercased()
                                let b = pl.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                                let bSafe = b.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "\\", with: "_")
                                return a == b || a == bSafe
                            }
                            let rowStatus: PlaylistSyncStatus = localMatch?.syncStatus(upstreamCount: pl.count)
                                ?? .notSynced(total: pl.count ?? 0)

                            Button {
                                guard !pid.isEmpty else { return }
                                if isSelected {
                                    selectedIDs.remove(pid)
                                } else {
                                    selectedIDs.insert(pid)
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundStyle(isSelected ? AnyShapeStyle(OrpheusTheme.brandGradient) : AnyShapeStyle(Color.secondary))
                                    Text(pl.title)
                                        .font(.body.weight(isSelected ? .semibold : .regular))
                                        .foregroundStyle(.primary)
                                    if pl.ignored {
                                        Text("ignored by full sync")
                                            .font(.caption2)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(.quaternary, in: Capsule())
                                    }
                                    Spacer()
                                    SyncStatusBadge(status: rowStatus, compact: false)
                                    if let count = pl.count {
                                        Text("\(count)")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                            .frame(minWidth: 32, alignment: .trailing)
                                    }
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9)
                                .background(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(isSelected ? OrpheusTheme.cyan.opacity(0.11) : OrpheusTheme.cardFill)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(isSelected ? OrpheusTheme.cyan.opacity(0.38) : OrpheusTheme.cardBorder, lineWidth: 0.75)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(pid.isEmpty)
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 16)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task {
            if store.upstreamPlaylists.isEmpty {
                loading = true
                _ = await store.fetchUpstreamPlaylists()
                loading = false
            }
        }
    }
}

private struct CreateBlendSheet: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var name: String = ""
    @State private var selectedSources: Set<String> = []

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("New Blend")
                    .font(.headline)
                Spacer()
            }
            .padding(16)
            .overlay(alignment: .bottom) { Divider() }

            Form {
                TextField("Blend Name", text: $name)
                Section("Source Playlists (pick 2 or more)") {
                    ForEach(store.standardPlaylists) { pl in
                        Toggle(pl.name, isOn: Binding(
                            get: { selectedSources.contains(pl.name) },
                            set: { on in
                                if on { selectedSources.insert(pl.name) } else { selectedSources.remove(pl.name) }
                            }
                        ))
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Create Blend") {
                    let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    let sources = store.standardPlaylists.map(\.name).filter { selectedSources.contains($0) }
                    dismiss()
                    Task { await store.createBlend(name: cleanName, sources: sources) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || selectedSources.count < 2)
            }
            .padding(16)
            .overlay(alignment: .top) { Divider() }
        }
        .frame(width: 440, height: 420)
    }
}

private struct DedupTarget: Identifiable {
    let id = UUID()
    let playlists: [String]?
}

private struct DeduplicateSheet: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let target: DedupTarget

    @State private var matchTitleArtist = true
    @State private var matchVersions = true
    @State private var expandedGroups: Set<String> = []
    @State private var scanning = true
    @State private var applying = false
    @State private var report: DeduplicateReport?

    private var playlistsWithDuplicates: [DeduplicateItem] {
        (report?.results ?? []).filter { $0.local_removed > 0 || $0.upstream_removed > 0 }
    }

    private var totalFound: Int {
        guard let report else { return 0 }
        return max(report.total_local_removed, report.total_upstream_removed)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Remove Duplicates")
                        .font(.headline)
                    Text(target.playlists?.joined(separator: ", ") ?? "All local playlists & YouTube Music")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if scanning || applying {
                    ProgressView().controlSize(.small)
                }
            }
            .padding(16)
            .overlay(alignment: .bottom) { Divider() }

            VStack(alignment: .leading, spacing: 6) {
                Toggle("Match identical title & artist across uploads", isOn: $matchTitleArtist)
                    .disabled(scanning || applying)
                Toggle("Match different versions & naming conventions (e.g. Remastered, Acoustic, Official Video)", isOn: $matchVersions)
                    .disabled(scanning || applying || !matchTitleArtist)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .overlay(alignment: .bottom) { Divider() }

            if scanning {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Scanning local and upstream playlists…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let report {
                if playlistsWithDuplicates.isEmpty {
                    ContentUnavailableView(
                        "No Duplicates Found",
                        systemImage: "checkmark.seal.fill",
                        description: Text("Scanned \(report.playlists_processed) playlist(s) locally and on YouTube Music.")
                    )
                } else {
                    List {
                        ForEach(playlistsWithDuplicates) { item in
                            Section {
                                ForEach(item.duplicate_groups) { group in
                                    let rowKey = "\(item.playlist)::\(group.group_id)"
                                    let isExpanded = expandedGroups.contains(rowKey)
                                    let hasVersionMatch = group.duplicates.contains { $0.reason.contains("version") }
                                    VStack(alignment: .leading, spacing: 8) {
                                        Button {
                                            withAnimation(.snappy(duration: 0.16)) {
                                                if isExpanded {
                                                    expandedGroups.remove(rowKey)
                                                } else {
                                                    expandedGroups.insert(rowKey)
                                                }
                                            }
                                        } label: {
                                            HStack(spacing: 10) {
                                                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundStyle(.secondary)
                                                    .frame(width: 14)

                                                TrackThumbnailView(
                                                    videoId: group.kept.videoId.isEmpty ? nil : group.kept.videoId,
                                                    libraryPath: store.libraryPath
                                                )

                                                VStack(alignment: .leading, spacing: 2) {
                                                    Text(group.kept.title)
                                                        .font(.body.weight(.medium))
                                                        .lineLimit(1)
                                                    HStack(spacing: 6) {
                                                        if !group.kept.artist.isEmpty {
                                                            Text(group.kept.artist)
                                                                .foregroundStyle(.secondary)
                                                        }
                                                        if !group.kept.duration.isEmpty && group.kept.duration != "—" {
                                                            Text("· \(group.kept.duration)")
                                                                .foregroundStyle(.secondary)
                                                        }
                                                        Text("· \(group.duplicates.count + 1) entries")
                                                            .foregroundStyle(.tertiary)
                                                    }
                                                    .font(.caption)
                                                    .lineLimit(1)
                                                }

                                                Spacer()

                                                if let firstReason = group.duplicates.first?.reason {
                                                    Text(firstReason)
                                                        .font(.caption2.weight(.medium))
                                                        .padding(.horizontal, 6)
                                                        .padding(.vertical, 2)
                                                        .background(
                                                            (hasVersionMatch || firstReason.contains("title") ? Color.orange : OrpheusTheme.cyan)
                                                                .opacity(0.16),
                                                            in: Capsule()
                                                        )
                                                        .foregroundStyle(
                                                            hasVersionMatch || firstReason.contains("title") ? .orange : OrpheusTheme.cyan
                                                        )
                                                }

                                                Text("-\(group.duplicates.count)")
                                                    .font(.caption2.weight(.bold).monospacedDigit())
                                                    .padding(.horizontal, 7)
                                                    .padding(.vertical, 2)
                                                    .background(Color.orange.opacity(0.18), in: Capsule())
                                                    .foregroundStyle(.orange)
                                            }
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .help(isExpanded ? "Click to collapse duplicate versions" : "Click to inspect kept vs duplicate tracks/versions")

                                        if isExpanded {
                                            VStack(alignment: .leading, spacing: 6) {
                                                // Kept track entry
                                                HStack(spacing: 8) {
                                                    Text("KEEP")
                                                        .font(.caption2.weight(.bold))
                                                        .padding(.horizontal, 6)
                                                        .padding(.vertical, 2)
                                                        .background(OrpheusTheme.emerald.opacity(0.18), in: Capsule())
                                                        .foregroundStyle(OrpheusTheme.emerald)
                                                    VStack(alignment: .leading, spacing: 1) {
                                                        Text(group.kept.title)
                                                            .font(.callout.weight(.medium))
                                                            .lineLimit(1)
                                                        HStack(spacing: 6) {
                                                            if !group.kept.artist.isEmpty {
                                                                Text(group.kept.artist)
                                                            }
                                                            if !group.kept.duration.isEmpty && group.kept.duration != "—" {
                                                                Text("· \(group.kept.duration)")
                                                            }
                                                            if !group.kept.videoId.isEmpty {
                                                                Text("· \(group.kept.videoId)")
                                                                    .font(.caption2.monospaced())
                                                            }
                                                        }
                                                        .font(.caption2)
                                                        .foregroundStyle(.secondary)
                                                    }
                                                    Spacer()
                                                    Text("Retained")
                                                        .font(.caption2)
                                                        .foregroundStyle(.secondary)
                                                }
                                                .padding(8)
                                                .background(
                                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                        .fill(OrpheusTheme.emerald.opacity(0.06))
                                                )

                                                // Nested duplicate / alternate version tracks
                                                ForEach(Array(group.duplicates.enumerated()), id: \.offset) { _, dup in
                                                    HStack(spacing: 8) {
                                                        Text("REMOVE")
                                                            .font(.caption2.weight(.bold))
                                                            .padding(.horizontal, 6)
                                                            .padding(.vertical, 2)
                                                            .background(Color.orange.opacity(0.18), in: Capsule())
                                                            .foregroundStyle(.orange)
                                                        VStack(alignment: .leading, spacing: 1) {
                                                            Text(dup.title)
                                                                .font(.callout)
                                                                .lineLimit(1)
                                                            HStack(spacing: 6) {
                                                                if !dup.artist.isEmpty {
                                                                    Text(dup.artist)
                                                                }
                                                                if !dup.duration.isEmpty && dup.duration != "—" {
                                                                    Text("· \(dup.duration)")
                                                                }
                                                                if !dup.videoId.isEmpty {
                                                                    Text("· \(dup.videoId)")
                                                                        .font(.caption2.monospaced())
                                                                }
                                                                Text("· \(dup.reason)")
                                                            }
                                                            .font(.caption2)
                                                            .foregroundStyle(.secondary)
                                                        }
                                                        Spacer()
                                                        Text(dup.scope)
                                                            .font(.caption2.weight(.medium))
                                                            .padding(.horizontal, 6)
                                                            .padding(.vertical, 2)
                                                            .background(OrpheusTheme.cyan.opacity(0.15), in: Capsule())
                                                            .foregroundStyle(OrpheusTheme.cyan)
                                                    }
                                                    .padding(8)
                                                    .background(
                                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                            .fill(Color.white.opacity(0.04))
                                                    )
                                                }
                                            }
                                            .padding(.leading, 24)
                                            .overlay(alignment: .leading) {
                                                Rectangle()
                                                    .fill(OrpheusTheme.cyan.opacity(0.35))
                                                    .frame(width: 2)
                                                    .padding(.leading, 10)
                                                    .padding(.vertical, 4)
                                            }
                                        }
                                    }
                                    .padding(.vertical, 3)
                                }
                            } header: {
                                HStack {
                                    Text(item.playlist)
                                        .font(.callout.weight(.semibold))
                                    Spacer()
                                    if item.upstream_removed > 0 {
                                        Text("-\(item.upstream_removed) YT Music")
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(OrpheusTheme.cyan)
                                    }
                                    if item.local_removed > 0 {
                                        Text("-\(item.local_removed) local")
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(OrpheusTheme.emerald)
                                    }
                                }
                            }
                        }
                    }
                    .listStyle(.inset)
                }
            } else {
                ContentUnavailableView(
                    "Scan Failed",
                    systemImage: "exclamationmark.triangle",
                    description: Text(store.errorMessage ?? "Could not scan playlists for duplicates.")
                )
            }

            HStack {
                if let report, totalFound > 0 {
                    Text("\(report.total_upstream_removed) upstream · \(report.total_local_removed) local duplicate(s)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(applying)
                if totalFound > 0 {
                    Button(applying ? "Removing…" : "Remove Duplicates") {
                        applying = true
                        Task {
                            _ = await store.applyDeduplicate(
                                playlists: target.playlists,
                                exactOnly: !matchTitleArtist,
                                matchVersions: matchTitleArtist && matchVersions
                            )
                            applying = false
                            dismiss()
                        }
                    }
                    .buttonStyle(OrpheusPrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .disabled(scanning || applying)
                }
            }
            .padding(16)
            .overlay(alignment: .top) { Divider() }
        }
        .frame(width: 680, height: 540)
        .task {
            await runScan()
        }
        .onChange(of: matchTitleArtist) {
            Task { await runScan() }
        }
        .onChange(of: matchVersions) {
            Task { await runScan() }
        }
    }

    private func runScan() async {
        scanning = true
        report = await store.previewDeduplicate(
            playlists: target.playlists,
            exactOnly: !matchTitleArtist,
            matchVersions: matchTitleArtist && matchVersions
        )
        scanning = false
    }
}

private struct OrphanAudioCleanupSheet: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss

    @State private var scanning = true
    @State private var cleaning = false
    @State private var report: AppStore.OrphanAudioReport?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Clean Up Orphaned Audio")
                        .font(.headline)
                    Text("Finds .mp3 files in \(store.libraryPath) not used by any local playlist")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if scanning || cleaning {
                    ProgressView().controlSize(.small)
                }
            }
            .padding(16)
            .overlay(alignment: .bottom) { Divider() }

            if scanning {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Scanning local library folder…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let report {
                if report.orphaned_count == 0 {
                    ContentUnavailableView(
                        "Library is Clean",
                        systemImage: "checkmark.seal.fill",
                        description: Text("All local .mp3 files are referenced by your active playlists or blends.")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(spacing: 14) {
                            Image(systemName: "externaldrive.badge.minus")
                                .font(.system(size: 28, weight: .semibold))
                                .foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 3) {
                                Text("\(report.orphaned_count) unreferenced .mp3 file(s)")
                                    .font(.title3.weight(.semibold))
                                Text("\(report.formattedSize) will be freed from \(store.libraryPath)")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .padding(14)
                        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Color.orange.opacity(0.28), lineWidth: 0.75)
                        )

                        if !report.sample.isEmpty {
                            Text("Sample track IDs (also removed from download_archive.txt):")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)

                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 4) {
                                    ForEach(report.sample, id: \.self) { vid in
                                        Text("\(vid).mp3")
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                    }
                                    if report.orphaned_count > report.sample.count {
                                        Text("…and \(report.orphaned_count - report.sample.count) more")
                                            .font(.caption)
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10)
                            }
                            .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            } else {
                ContentUnavailableView(
                    "Scan Failed",
                    systemImage: "exclamationmark.triangle",
                    description: Text(store.errorMessage ?? "Could not scan library directory.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            HStack {
                Spacer()
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(cleaning)
                if let report, report.orphaned_count > 0 {
                    Button(cleaning ? "Cleaning…" : "Delete \(report.orphaned_count) File(s)", role: .destructive) {
                        cleaning = true
                        Task {
                            _ = await store.pruneOrphanedAudio()
                            cleaning = false
                            dismiss()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .disabled(scanning || cleaning)
                }
            }
            .padding(16)
            .overlay(alignment: .top) { Divider() }
        }
        .frame(width: 480, height: 390)
        .task {
            report = await store.previewOrphanedAudio()
            scanning = false
        }
    }
}
