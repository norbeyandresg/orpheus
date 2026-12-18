import AppKit
import SwiftUI

func formatTrackTime(_ seconds: Double) -> String {
    guard seconds.isFinite && seconds >= 0 else { return "0:00" }
    let total = Int(seconds)
    let hours = total / 3600
    let mins = (total % 3600) / 60
    let secs = total % 60
    if hours > 0 {
        return String(format: "%d:%02d:%02d", hours, mins, secs)
    }
    return String(format: "%d:%02d", mins, secs)
}

struct MiniPlayerBar: View {
    @Bindable var player: AudioPlayer
    @Bindable var store: AppStore

    @State private var showingQueuePopover = false
    @State private var showingVolumePopover = false
    @State private var hoverSeekFraction: Double?

    var body: some View {
        if let track = player.currentTrack {
            VStack(spacing: 0) {
                scrubberStrip

                HStack(spacing: 12) {
                    // Artwork & Track Info (click expands Now Playing stage)
                    Button {
                        withAnimation(.snappy(duration: 0.22)) {
                            player.showingNowPlaying.toggle()
                        }
                    } label: {
                        HStack(spacing: 10) {
                            TrackArtworkSquare(
                                image: player.currentArtwork,
                                size: 36,
                                cornerRadius: 8
                            )

                            VStack(alignment: .leading, spacing: 1) {
                                Text(track.title)
                                    .font(.callout.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(track.subtitleText)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .frame(minWidth: 110, maxWidth: 210, alignment: .leading)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(player.showingNowPlaying ? "Hide Now Playing stage" : "Expand Now Playing stage & queue")

                    Spacer(minLength: 8)

                    // Core Transport Controls
                    HStack(spacing: 10) {
                        Button {
                            withAnimation(.snappy(duration: 0.16)) {
                                player.toggleShuffle()
                            }
                        } label: {
                            Image(systemName: "shuffle")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(
                                    player.isShuffleEnabled
                                        ? AnyShapeStyle(OrpheusTheme.brandGradient)
                                        : AnyShapeStyle(.secondary)
                                )
                                .frame(width: 24, height: 24)
                                .background(
                                    Circle()
                                        .fill(player.isShuffleEnabled ? OrpheusTheme.cyan.opacity(0.14) : .clear)
                                )
                        }
                        .buttonStyle(.plain)
                        .help(
                            player.isShuffleEnabled
                                ? "Smart Shuffle On (artist-balanced) — click for playlist order"
                                : "Smart Shuffle Off — click for artist-balanced shuffle"
                        )

                        Button {
                            player.previousTrack()
                        } label: {
                            Image(systemName: "backward.fill")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.primary)
                                .frame(width: 24, height: 24)
                        }
                        .buttonStyle(.plain)
                        .help("Previous track")

                        Button {
                            player.togglePlayPause()
                        } label: {
                            Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(Color(red: 0.03, green: 0.08, blue: 0.10))
                                .frame(width: 30, height: 30)
                                .background(OrpheusTheme.brandGradient, in: Circle())
                                .shadow(color: OrpheusTheme.cyan.opacity(0.32), radius: 6, y: 1)
                        }
                        .buttonStyle(.plain)
                        .help(player.isPlaying ? "Pause" : "Play")

                        Button {
                            player.nextTrack()
                        } label: {
                            Image(systemName: "forward.fill")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.primary)
                                .frame(width: 24, height: 24)
                        }
                        .buttonStyle(.plain)
                        .help("Next track")

                        Button {
                            player.cycleRepeatMode()
                        } label: {
                            Image(systemName: player.repeatMode.systemImage)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(
                                    player.repeatMode == .off
                                        ? AnyShapeStyle(.secondary)
                                        : AnyShapeStyle(OrpheusTheme.brandGradient)
                                )
                                .frame(width: 24, height: 24)
                                .background(
                                    Circle()
                                        .fill(player.repeatMode == .off ? .clear : OrpheusTheme.emerald.opacity(0.14))
                                )
                        }
                        .buttonStyle(.plain)
                        .help(player.repeatMode.helpText)
                    }

                    Spacer(minLength: 8)

                    // Time + Queue + Volume + Expand
                    HStack(spacing: 8) {
                        Text("\(formatTrackTime(player.currentTime)) / \(formatTrackTime(player.duration))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .fixedSize()

                        if player.isShuffleEnabled {
                            Button {
                                withAnimation(.snappy(duration: 0.18)) {
                                    player.reshuffleUpNext()
                                }
                            } label: {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(OrpheusTheme.cyan)
                                    .frame(width: 24, height: 24)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("Reshuffle Up Next while keeping current track")
                        }

                        Button {
                            showingVolumePopover.toggle()
                        } label: {
                            Image(systemName: volumeSymbol)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Volume (\(Int(player.volume * 100))%)")
                        .popover(isPresented: $showingVolumePopover, arrowEdge: .top) {
                            volumePopoverContent
                        }

                        Button {
                            showingQueuePopover.toggle()
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "list.bullet")
                                    .font(.system(size: 12, weight: .medium))
                                if !player.upNextTracks.isEmpty {
                                    Text("\(player.upNextTracks.count)")
                                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                }
                            }
                            .foregroundStyle(showingQueuePopover ? OrpheusTheme.cyan : .secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Color.white.opacity(showingQueuePopover ? 0.10 : 0.04), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("Show Up Next Queue")
                        .popover(isPresented: $showingQueuePopover, arrowEdge: .top) {
                            QueuePopoverView(player: player, store: store)
                        }

                        Button {
                            withAnimation(.snappy(duration: 0.22)) {
                                player.showingNowPlaying.toggle()
                            }
                        } label: {
                            Image(systemName: player.showingNowPlaying ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(player.showingNowPlaying ? OrpheusTheme.cyan : .secondary)
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(player.showingNowPlaying ? "Minimize Now Playing (⌘⇧N)" : "Expand Now Playing (⌘⇧N)")

                        Button {
                            withAnimation(.snappy(duration: 0.18)) {
                                player.stop()
                            }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.tertiary)
                                .frame(width: 20, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Stop playback and close mini-player")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
            }
            .frame(maxWidth: 740)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .background(
                OrpheusTheme.obsidian.opacity(0.62),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                OrpheusTheme.emerald.opacity(0.32),
                                OrpheusTheme.cyan.opacity(0.32),
                                Color.white.opacity(0.08),
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        ),
                        lineWidth: 0.9
                    )
            )
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .shadow(color: .black.opacity(0.40), radius: 16, x: 0, y: 6)
        }
    }

    private var volumeSymbol: String {
        if player.isMuted || player.volume == 0 {
            return "speaker.slash.fill"
        }
        if player.volume < 0.35 {
            return "speaker.wave.1.fill"
        }
        if player.volume < 0.7 {
            return "speaker.wave.2.fill"
        }
        return "speaker.wave.3.fill"
    }

    private var scrubberStrip: some View {
        GeometryReader { geo in
            let frac = hoverSeekFraction ?? player.progressFraction
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(Color.white.opacity(0.09))
                Rectangle()
                    .fill(OrpheusTheme.brandGradient)
                    .frame(width: max(0, geo.size.width * frac))
            }
            .frame(height: hoverSeekFraction != nil ? 5 : 3)
            .frame(maxHeight: .infinity, alignment: .top)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let f = min(1.0, max(0.0, value.location.x / max(1, geo.size.width)))
                        hoverSeekFraction = f
                    }
                    .onEnded { value in
                        let f = min(1.0, max(0.0, value.location.x / max(1, geo.size.width)))
                        hoverSeekFraction = nil
                        if player.duration > 0 {
                            player.seek(to: f * player.duration)
                        }
                    }
            )
        }
        .frame(height: 8)
    }

    private var volumePopoverContent: some View {
        HStack(spacing: 8) {
            Button {
                player.isMuted.toggle()
            } label: {
                Image(systemName: volumeSymbol)
                    .foregroundStyle(player.isMuted ? .orange : OrpheusTheme.cyan)
            }
            .buttonStyle(.plain)
            .help(player.isMuted ? "Unmute" : "Mute")

            Slider(value: $player.volume, in: 0...1)
                .frame(width: 130)
                .tint(OrpheusTheme.cyan)
        }
        .padding(12)
    }
}

struct TrackArtworkSquare: View {
    let image: NSImage?
    let size: CGFloat
    var cornerRadius: CGFloat = 10

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    LinearGradient(
                        colors: [
                            OrpheusTheme.emerald.opacity(0.24),
                            OrpheusTheme.cyan.opacity(0.24),
                            OrpheusTheme.midnight,
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    Image(systemName: "music.note")
                        .font(.system(size: size * 0.36, weight: .semibold))
                        .foregroundStyle(OrpheusTheme.brandGradient)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.75)
        )
    }
}

private struct QueuePopoverView: View {
    @Bindable var player: AudioPlayer
    @Bindable var store: AppStore

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Up Next")
                        .font(.headline)
                    Text(
                        player.isShuffleEnabled
                            ? "Smart Shuffle active · \(player.upNextTracks.count) remaining"
                            : "\(player.upNextTracks.count) track(s) remaining"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                if player.isShuffleEnabled && player.upNextTracks.count > 1 {
                    Button {
                        withAnimation(.snappy(duration: 0.18)) {
                            player.reshuffleUpNext()
                        }
                    } label: {
                        Label("Reshuffle", systemImage: "shuffle")
                    }
                    .controlSize(.small)
                }
                if !player.upNextTracks.isEmpty {
                    Button("Clear") {
                        player.clearUpNext()
                    }
                    .controlSize(.small)
                }
            }
            .padding(12)
            .overlay(alignment: .bottom) { Divider() }

            if player.upNextTracks.isEmpty {
                ContentUnavailableView(
                    "Queue Ends After Current Track",
                    systemImage: "music.note.list",
                    description: Text("Add songs from any playlist or toggle Repeat.")
                )
                .frame(height: 220)
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        let startIdx = (player.currentIndex ?? -1) + 1
                        ForEach(Array(player.upNextTracks.enumerated()), id: \.element.queueItemID) { offset, track in
                            let queueIdx = startIdx + offset
                            QueueTrackRow(
                                track: track,
                                libraryPath: store.libraryPath,
                                isPlayingRow: false,
                                onPlay: { player.jumpToQueueIndex(queueIdx) },
                                onPlayNext: queueIdx > startIdx ? { player.moveQueueItemToPlayNext(from: queueIdx) } : nil,
                                onRemove: { player.removeFromQueue(at: queueIdx) }
                            )
                        }
                    }
                    .padding(8)
                }
                .frame(maxHeight: 320)
            }
        }
        .frame(width: 360)
    }
}

struct QueueTrackRow: View {
    let track: QueueTrack
    let libraryPath: String
    let isPlayingRow: Bool
    let onPlay: () -> Void
    let onPlayNext: (() -> Void)?
    let onRemove: (() -> Void)?

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onPlay) {
                HStack(spacing: 10) {
                    TrackThumbnailView(videoId: track.videoId, libraryPath: libraryPath)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(track.title)
                            .font(.callout.weight(isPlayingRow ? .semibold : .regular))
                            .foregroundStyle(isPlayingRow ? AnyShapeStyle(OrpheusTheme.brandGradient) : AnyShapeStyle(.primary))
                            .lineLimit(1)
                        Text(track.subtitleText)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 6)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isHovered {
                HStack(spacing: 4) {
                    if let onPlayNext {
                        Button(action: onPlayNext) {
                            Image(systemName: "text.insert")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Move to Play Next")
                    }
                    if let onRemove {
                        Button(action: onRemove) {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Remove from queue")
                    }
                }
            } else if track.durationSeconds > 0 {
                Text(formatTrackTime(track.durationSeconds))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isPlayingRow ? OrpheusTheme.cyan.opacity(0.10) : (isHovered ? Color.white.opacity(0.05) : .clear))
        )
        .onHover { hovering in
            isHovered = hovering
        }
    }
}
