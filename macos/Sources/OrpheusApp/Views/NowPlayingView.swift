import SwiftUI

struct NowPlayingView: View {
    @Bindable var player: AudioPlayer
    @Bindable var store: AppStore

    @State private var isDraggingScrubber = false
    @State private var dragSeconds: Double = 0
    @State private var queueFilter: String = ""

    private var filteredQueueEntries: [(index: Int, track: QueueTrack)] {
        let q = queueFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return player.queue.enumerated().compactMap { idx, track in
            guard q.isEmpty
                    || track.title.lowercased().contains(q)
                    || track.artist.lowercased().contains(q)
                    || track.playlistName.lowercased().contains(q)
            else { return nil }
            return (idx, track)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            OrpheusPageHeader(
                "Now Playing",
                subtitle: player.sourceLabel.isEmpty
                    ? "Local Player"
                    : "Playing from \(player.sourceLabel)",
                leading: {
                    OrpheusHeaderIconButton(
                        systemImage: "chevron.down",
                        helpText: "Minimize Now Playing stage (⌘⇧N)"
                    ) {
                        withAnimation(.easeOut(duration: 0.12)) {
                            player.showingNowPlaying = false
                        }
                    }
                },
                actions: {
                    if player.currentTrackScrobbled {
                        Label("Scrobbled", systemImage: "checkmark.circle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(OrpheusTheme.cyan)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(OrpheusTheme.cyan.opacity(0.14), in: Capsule())
                            .overlay(
                                Capsule()
                                    .strokeBorder(OrpheusTheme.cyan.opacity(0.32), lineWidth: 0.75)
                            )
                            .lineLimit(1)
                            .fixedSize()
                            .help("Submitted listen to ListenBrainz")
                    }

                    if player.isShuffleEnabled {
                        Label("Artist-Balanced Shuffle", systemImage: "sparkles")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(OrpheusTheme.emerald)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(OrpheusTheme.emerald.opacity(0.14), in: Capsule())
                            .overlay(
                                Capsule()
                                    .strokeBorder(OrpheusTheme.emerald.opacity(0.32), lineWidth: 0.75)
                            )
                            .lineLimit(1)
                            .fixedSize()
                    }

                    OrpheusHeaderIconButton(
                        systemImage: "arrow.triangle.2.circlepath",
                        helpText: "Reshuffle Up Next while preserving current song",
                        isDisabled: player.queue.count < 2,
                        isAccent: player.isShuffleEnabled
                    ) {
                        withAnimation(.snappy(duration: 0.2)) {
                            player.reshuffleUpNext()
                        }
                    }
                }
            )

            GeometryReader { geo in
                let queueWidth = min(400.0, max(280.0, geo.size.width * 0.39))
                let leftAvail = max(240.0, geo.size.width - queueWidth - 72.0)
                HStack(spacing: 24) {
                    leftDeckColumn(availableWidth: leftAvail, availableHeight: geo.size.height - 40)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    rightQueueColumn
                        .frame(width: queueWidth)
                        .frame(maxHeight: .infinity)
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            ambientBackdrop
                .ignoresSafeArea()
        }
    }

    private var ambientBackdrop: some View {
        GeometryReader { geo in
            ZStack {
                OrpheusTheme.canvasBackground
                if let art = player.currentArtwork {
                    Image(nsImage: art)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                        .blur(radius: 64)
                        .opacity(0.18)
                        .saturation(1.25)
                }
                LinearGradient(
                    colors: [
                        OrpheusTheme.obsidian.opacity(0.70),
                        OrpheusTheme.obsidian.opacity(0.86),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .drawingGroup()
        }
    }

    private func leftDeckColumn(availableWidth: CGFloat, availableHeight: CGFloat) -> some View {
        let artSize = min(260.0, max(150.0, min(availableWidth * 0.62, availableHeight * 0.42)))
        let displayElapsed = isDraggingScrubber ? dragSeconds : player.currentTime

        return VStack(spacing: 16) {
            Spacer(minLength: 4)

            TrackArtworkSquare(
                image: player.currentArtwork,
                size: artSize,
                cornerRadius: 20
            )
            .shadow(color: OrpheusTheme.cyan.opacity(player.isPlaying ? 0.22 : 0.08), radius: 28, y: 10)
            .animation(.easeOut(duration: 0.25), value: player.isPlaying)

            VStack(spacing: 4) {
                if let track = player.currentTrack {
                    Text(track.title)
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Text(track.artist.isEmpty ? track.playlistName : track.artist)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Text(track.album.isEmpty ? track.playlistName : "\(track.album) · \(track.playlistName)")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: 420)
            .frame(height: 68, alignment: .top)

            // Interactive Scrubber
            VStack(spacing: 4) {
                Slider(
                    value: Binding(
                        get: { displayElapsed },
                        set: { val in
                            isDraggingScrubber = true
                            dragSeconds = val
                        }
                    ),
                    in: 0...max(1, player.duration),
                    onEditingChanged: { editing in
                        if !editing {
                            player.seek(to: dragSeconds)
                            isDraggingScrubber = false
                        }
                    }
                )
                .tint(OrpheusTheme.cyan)
                .disabled(player.duration <= 0)

                HStack {
                    Text(formatTrackTime(displayElapsed))
                    Spacer()
                    Text("-" + formatTrackTime(max(0, player.duration - displayElapsed)))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: 420)

            // Main Transport Cluster
            HStack(spacing: 18) {
                Button {
                    withAnimation(.snappy(duration: 0.16)) {
                        player.toggleShuffle()
                    }
                } label: {
                    Image(systemName: "shuffle")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(
                            player.isShuffleEnabled
                                ? AnyShapeStyle(OrpheusTheme.brandGradient)
                                : AnyShapeStyle(.secondary)
                        )
                        .frame(width: 36, height: 36)
                        .background(
                            Circle()
                                .fill(player.isShuffleEnabled ? OrpheusTheme.cyan.opacity(0.16) : Color.white.opacity(0.05))
                        )
                }
                .buttonStyle(.plain)
                .help("Toggle Smart Shuffle (⌘⇧S)")

                Button {
                    player.previousTrack()
                } label: {
                    Image(systemName: "backward.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 40, height: 40)
                }
                .buttonStyle(.plain)
                .help("Previous track (⌘[)")

                Button {
                    player.togglePlayPause()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 22, weight: .bold))
                        .foregroundStyle(Color(red: 0.03, green: 0.08, blue: 0.10))
                        .frame(width: 54, height: 54)
                        .background(OrpheusTheme.brandGradient, in: Circle())
                        .shadow(color: OrpheusTheme.cyan.opacity(0.38), radius: 14, y: 4)
                }
                .buttonStyle(.plain)
                .help(player.isPlaying ? "Pause" : "Play")

                Button {
                    player.nextTrack()
                } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 40, height: 40)
                }
                .buttonStyle(.plain)
                .help("Next track (⌘])")

                Button {
                    player.cycleRepeatMode()
                } label: {
                    Image(systemName: player.repeatMode.systemImage)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(
                            player.repeatMode == .off
                                ? AnyShapeStyle(.secondary)
                                : AnyShapeStyle(OrpheusTheme.brandGradient)
                        )
                        .frame(width: 36, height: 36)
                        .background(
                            Circle()
                                .fill(player.repeatMode == .off ? Color.white.opacity(0.05) : OrpheusTheme.emerald.opacity(0.16))
                        )
                }
                .buttonStyle(.plain)
                .help(player.repeatMode.helpText)
            }

            // Volume Control
            HStack(spacing: 10) {
                Button {
                    player.isMuted.toggle()
                } label: {
                    Image(systemName: player.isMuted || player.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.caption)
                        .foregroundStyle(player.isMuted ? .orange : .secondary)
                }
                .buttonStyle(.plain)

                Slider(value: $player.volume, in: 0...1)
                    .frame(width: 170)
                    .tint(OrpheusTheme.cyan)
            }

            // Quick Playlist Switcher Bar
            let playablePlaylists = store.playlists.filter { $0.downloadedCount > 0 }
            if !playablePlaylists.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Switch Playlist")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            Button {
                                player.playPlaylists(
                                    playablePlaylists,
                                    libraryPath: store.libraryPath,
                                    shuffle: true,
                                    label: "All Playlists (\(playablePlaylists.count))"
                                )
                            } label: {
                                Label("Shuffle All", systemImage: "shuffle")
                                    .font(.caption.weight(.medium))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(OrpheusTheme.emerald.opacity(0.14), in: Capsule())
                                    .overlay(
                                        Capsule().strokeBorder(OrpheusTheme.emerald.opacity(0.32), lineWidth: 0.75)
                                    )
                            }
                            .buttonStyle(.plain)

                            ForEach(playablePlaylists) { pl in
                                let active = player.sourceLabel == pl.name
                                Button {
                                    player.playPlaylist(pl, libraryPath: store.libraryPath, shuffle: player.isShuffleEnabled)
                                } label: {
                                    HStack(spacing: 4) {
                                        if pl.is_blend {
                                            Image(systemName: "sparkles")
                                                .font(.caption2)
                                        }
                                        Text(pl.name)
                                            .lineLimit(1)
                                    }
                                    .font(.caption.weight(active ? .semibold : .regular))
                                    .foregroundStyle(active ? Color(red: 0.03, green: 0.08, blue: 0.10) : .primary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(
                                        active
                                            ? AnyShapeStyle(OrpheusTheme.brandGradient)
                                            : AnyShapeStyle(Color.white.opacity(0.06)),
                                        in: Capsule()
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .frame(maxWidth: 440)
            }

            Spacer(minLength: 4)
        }
    }

    private var rightQueueColumn: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Queue")
                        .font(.headline)
                    let pos = (player.currentIndex ?? 0) + 1
                    Text("\(player.queue.isEmpty ? 0 : pos) of \(player.queue.count) tracks")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                OrpheusSearchField(text: $queueFilter, prompt: "Filter queue", width: 140)
            }
            .padding(14)
            .overlay(alignment: .bottom) { Divider() }

            if filteredQueueEntries.isEmpty {
                ContentUnavailableView(
                    player.queue.isEmpty ? "Queue is Empty" : "No Matching Tracks",
                    systemImage: "music.note.list",
                    description: Text(
                        player.queue.isEmpty
                            ? "Pick any playlist or track to start listening."
                            : "Try clearing the queue filter."
                    )
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(filteredQueueEntries, id: \.track.queueItemID) { entry in
                            let isCurrent = entry.index == player.currentIndex
                            let canMoveNext = player.currentIndex.map { entry.index > $0 + 1 } ?? false
                            QueueTrackRow(
                                track: entry.track,
                                libraryPath: store.libraryPath,
                                isPlayingRow: isCurrent,
                                onPlay: { player.jumpToQueueIndex(entry.index) },
                                onPlayNext: canMoveNext ? { player.moveQueueItemToPlayNext(from: entry.index) } : nil,
                                onRemove: isCurrent ? nil : { player.removeFromQueue(at: entry.index) }
                            )
                        }
                    }
                    .padding(10)
                }
            }
        }
        .background(OrpheusTheme.cardFill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(OrpheusTheme.cardBorder, lineWidth: 0.75)
        )
    }
}
