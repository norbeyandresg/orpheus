import AppKit
@preconcurrency import AVFoundation
import Foundation
import MediaPlayer
import Observation

@MainActor
@Observable
final class AudioPlayer {
    var queue: [QueueTrack] = []
    var canonicalQueue: [QueueTrack] = []
    var currentIndex: Int?
    var isPlaying: Bool = false
    var isShuffleEnabled: Bool = false {
        didSet { UserDefaults.standard.set(isShuffleEnabled, forKey: "orpheus.player.shuffle") }
    }
    var repeatMode: RepeatMode = .all {
        didSet { UserDefaults.standard.set(repeatMode.rawValue, forKey: "orpheus.player.repeat") }
    }
    var volume: Double = 0.85 {
        didSet {
            UserDefaults.standard.set(volume, forKey: "orpheus.player.volume")
            applyAudioVolume()
        }
    }
    var isMuted: Bool = false {
        didSet { applyAudioVolume() }
    }
    var currentTime: Double = 0
    var duration: Double = 0
    var sourceLabel: String = ""
    var currentArtwork: NSImage?
    var playerNotice: String?
    var showingNowPlaying: Bool = false
    var onRequestDefaultPlayback: (() -> Void)?

    let scrobbler = ListenBrainzScrobbler()
    private(set) var currentTrackScrobbled: Bool = false

    private let player = AVPlayer()
    private var timeObserverToken: Any?
    private var endObserver: NSObjectProtocol?
    private var mediaKeyMonitor: Any?
    private var lastRemoteCommandUptime: TimeInterval = 0
    private var lastSystemMediaKeyUptime: TimeInterval = 0
    private var isSeeking = false
    private var activeLibraryPath: String = ""
    private var remoteCommandsConfigured = false
    private var accumulatedListenSeconds: Double = 0
    private var lastObservedTime: Double?
    private var currentTrackStartTimestamp: Int = Int(Date().timeIntervalSince1970)
    private var sentPlayingNowForCurrent: Bool = false

    var currentTrack: QueueTrack? {
        guard let idx = currentIndex, queue.indices.contains(idx) else { return nil }
        return queue[idx]
    }

    var upNextTracks: [QueueTrack] {
        guard let idx = currentIndex, idx + 1 < queue.count else { return [] }
        return Array(queue[(idx + 1)...])
    }

    var previousTracks: [QueueTrack] {
        guard let idx = currentIndex, idx > 0 else { return [] }
        return Array(queue[..<idx])
    }

    var progressFraction: Double {
        guard duration > 0 else { return 0 }
        return min(1.0, max(0.0, currentTime / duration))
    }

    init() {
        if let savedVol = UserDefaults.standard.object(forKey: "orpheus.player.volume") as? Double {
            self.volume = min(1.0, max(0.0, savedVol))
        }
        if let savedRepeat = UserDefaults.standard.string(forKey: "orpheus.player.repeat"),
           let mode = RepeatMode(rawValue: savedRepeat) {
            self.repeatMode = mode
        }
        self.isShuffleEnabled = UserDefaults.standard.bool(forKey: "orpheus.player.shuffle")
        applyAudioVolume()
        setupTimeObserver()
        setupRemoteCommands()
        mediaKeyMonitor = Self.installInputMonitor(owner: self)
    }

    // MARK: - Starting Playback

    func playPlaylist(
        _ playlist: LocalPlaylist,
        libraryPath: String,
        startingAtVideoId: String? = nil,
        shuffle: Bool? = nil
    ) {
        let items = buildQueueTracks(from: [playlist], libraryPath: libraryPath, deduplicateVideoIDs: false)
        guard !items.isEmpty else {
            playerNotice = "No downloaded tracks in '\(playlist.name)' yet."
            return
        }
        playerNotice = nil
        activeLibraryPath = libraryPath
        sourceLabel = playlist.name

        let targetShuffle = shuffle ?? isShuffleEnabled
        Task {
            let enriched = await enrichMetadata(items, libraryPath: libraryPath)
            startQueue(
                enriched,
                startingAtVideoId: startingAtVideoId,
                shuffle: targetShuffle,
                sourceLabel: playlist.name
            )
        }
    }

    func playPlaylists(
        _ playlists: [LocalPlaylist],
        libraryPath: String,
        shuffle: Bool = true,
        label: String? = nil
    ) {
        let items = buildQueueTracks(from: playlists, libraryPath: libraryPath, deduplicateVideoIDs: true)
        guard !items.isEmpty else {
            playerNotice = "No downloaded tracks available to play."
            return
        }
        playerNotice = nil
        activeLibraryPath = libraryPath
        let resolvedLabel = label ?? (playlists.count == 1 ? playlists[0].name : "\(playlists.count) Playlists")
        sourceLabel = resolvedLabel

        Task {
            let enriched = await enrichMetadata(items, libraryPath: libraryPath)
            startQueue(
                enriched,
                startingAtVideoId: nil,
                shuffle: shuffle,
                sourceLabel: resolvedLabel
            )
        }
    }

    func playNext(track: TrackItem, playlistName: String, libraryPath: String) {
        guard let item = makeQueueTrack(from: track, playlistName: playlistName, libraryPath: libraryPath) else {
            playerNotice = "'\(track.displayTitle)' is not downloaded locally yet."
            return
        }
        insertIntoQueue(item, atFront: true, libraryPath: libraryPath)
    }

    func enqueue(track: TrackItem, playlistName: String, libraryPath: String) {
        guard let item = makeQueueTrack(from: track, playlistName: playlistName, libraryPath: libraryPath) else {
            playerNotice = "'\(track.displayTitle)' is not downloaded locally yet."
            return
        }
        insertIntoQueue(item, atFront: false, libraryPath: libraryPath)
    }

    // MARK: - Transport & Queue Controls

    func togglePlayPause() {
        if currentTrack == nil {
            if !queue.isEmpty {
                loadAndPlay(index: 0)
            } else {
                onRequestDefaultPlayback?()
            }
            return
        }
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            if duration > 0 && currentTime >= duration - 0.25 {
                player.seek(to: .zero)
                currentTime = 0
            }
            player.play()
            isPlaying = true
        }
        updateNowPlayingInfo()
    }

    func nextTrack(userInitiated: Bool = true) {
        guard !queue.isEmpty else { return }
        let endedTrack = currentTrack

        if !userInitiated && repeatMode == .one, currentIndex != nil {
            seek(to: 0)
            accumulatedListenSeconds = 0
            lastObservedTime = 0
            currentTrackScrobbled = false
            sentPlayingNowForCurrent = false
            currentTrackStartTimestamp = Int(Date().timeIntervalSince1970)
            player.play()
            isPlaying = true
            updateNowPlayingInfo()
            if let track = currentTrack {
                scrobbler.submitPlayingNow(track: track, durationSeconds: duration)
                sentPlayingNowForCurrent = true
            }
            return
        }

        if let idx = currentIndex, idx + 1 < queue.count {
            loadAndPlay(index: idx + 1)
            return
        }

        switch repeatMode {
        case .off:
            if userInitiated {
                loadAndPlay(index: 0)
            } else {
                player.pause()
                isPlaying = false
                currentTime = 0
                player.seek(to: .zero)
                updateNowPlayingInfo()
            }
        case .all:
            if isShuffleEnabled {
                queue = ShuffleEngine.smartShuffle(
                    queue,
                    avoidLeadingVideoId: endedTrack?.videoId,
                    avoidLeadingKey: endedTrack.map(ShuffleEngine.spreadKey)
                )
            }
            loadAndPlay(index: 0)
        case .one:
            if userInitiated, let idx = currentIndex {
                loadAndPlay(index: (idx + 1) % queue.count)
            } else if let idx = currentIndex {
                loadAndPlay(index: idx)
            }
        }
    }

    func previousTrack() {
        guard !queue.isEmpty else { return }
        if currentTime > 3.5 {
            seek(to: 0)
            return
        }
        guard let idx = currentIndex else {
            loadAndPlay(index: 0)
            return
        }
        if idx > 0 {
            loadAndPlay(index: idx - 1)
        } else if repeatMode == .all {
            loadAndPlay(index: queue.count - 1)
        } else {
            seek(to: 0)
        }
    }

    func jumpToQueueIndex(_ index: Int) {
        guard queue.indices.contains(index) else { return }
        loadAndPlay(index: index)
    }

    func removeFromQueue(at index: Int) {
        guard queue.indices.contains(index) else { return }
        if index == currentIndex { return }
        let removed = queue.remove(at: index)
        canonicalQueue.removeAll { $0.queueItemID == removed.queueItemID }
        if let current = currentIndex, index < current {
            currentIndex = current - 1
        }
    }

    func moveQueueItemToPlayNext(from index: Int) {
        guard let current = currentIndex,
              queue.indices.contains(index),
              index > current + 1 else { return }
        let item = queue.remove(at: index)
        queue.insert(item, at: current + 1)
    }

    func clearUpNext() {
        guard let current = currentIndex, current + 1 < queue.count else { return }
        let removedIDs = Set(queue[(current + 1)...].map(\.queueItemID))
        queue.removeSubrange((current + 1)...)
        canonicalQueue.removeAll { removedIDs.contains($0.queueItemID) }
    }

    func toggleShuffle() {
        setShuffle(!isShuffleEnabled)
    }

    func setShuffle(_ enabled: Bool) {
        guard isShuffleEnabled != enabled else { return }
        isShuffleEnabled = enabled
        guard !queue.isEmpty else { return }

        let active = currentTrack
        if enabled {
            queue = ShuffleEngine.smartShuffle(queue, pinnedFirst: active)
            currentIndex = active != nil ? 0 : nil
        } else if !canonicalQueue.isEmpty {
            queue = canonicalQueue
            if let active {
                currentIndex = queue.firstIndex(where: { $0.queueItemID == active.queueItemID })
                    ?? queue.firstIndex(where: { $0.videoId == active.videoId })
                    ?? 0
            }
        }
    }

    func reshuffleUpNext() {
        guard !queue.isEmpty else { return }
        if !isShuffleEnabled {
            isShuffleEnabled = true
        }
        let active = currentTrack
        if let idx = currentIndex, let active {
            let playedPrefix = Array(queue[...idx])
            let remaining = Array(queue[(idx + 1)...])
            let reshuffled = ShuffleEngine.smartShuffle(
                remaining,
                avoidLeadingVideoId: active.videoId,
                avoidLeadingKey: ShuffleEngine.spreadKey(for: active)
            )
            queue = playedPrefix + reshuffled
        } else {
            queue = ShuffleEngine.smartShuffle(queue)
            currentIndex = 0
        }
    }

    func cycleRepeatMode() {
        repeatMode = repeatMode.next
    }

    func seek(to seconds: Double) {
        let clamped = max(0, duration > 0 ? min(seconds, duration) : seconds)
        isSeeking = true
        currentTime = clamped
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        Self.seekPlayer(player, to: target, owner: self)
    }

    func stop() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        removeEndObserver()
        queue = []
        canonicalQueue = []
        currentIndex = nil
        isPlaying = false
        currentTime = 0
        duration = 0
        sourceLabel = ""
        currentArtwork = nil
        showingNowPlaying = false
        accumulatedListenSeconds = 0
        lastObservedTime = nil
        currentTrackScrobbled = false
        sentPlayingNowForCurrent = false
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = nil
        center.playbackState = .stopped
    }

    // MARK: - Helpers

    private func insertIntoQueue(_ item: QueueTrack, atFront: Bool, libraryPath: String) {
        activeLibraryPath = libraryPath
        Task {
            let meta = await ArtworkCache.shared.metadata(for: item.videoId, libraryPath: libraryPath)
            var enriched = item
            if let t = meta.title { enriched.title = t }
            if let a = meta.artist { enriched.artist = a }
            if let al = meta.album { enriched.album = al }

            if queue.isEmpty || currentIndex == nil {
                startQueue([enriched], startingAtVideoId: nil, shuffle: false, sourceLabel: item.playlistName)
            } else if let idx = currentIndex {
                let insertIdx = atFront ? min(idx + 1, queue.count) : queue.count
                queue.insert(enriched, at: insertIdx)
                canonicalQueue.append(enriched)
            }
        }
    }

    private func startQueue(
        _ items: [QueueTrack],
        startingAtVideoId: String?,
        shuffle: Bool,
        sourceLabel: String
    ) {
        self.sourceLabel = sourceLabel
        canonicalQueue = items
        isShuffleEnabled = shuffle

        if shuffle {
            let pinned = startingAtVideoId.flatMap { vid in items.first(where: { $0.videoId == vid }) }
            queue = ShuffleEngine.smartShuffle(items, pinnedFirst: pinned)
            loadAndPlay(index: 0)
        } else {
            queue = items
            let startIdx = startingAtVideoId.flatMap { vid in
                items.firstIndex(where: { $0.videoId == vid })
            } ?? 0
            loadAndPlay(index: startIdx)
        }
    }

    private func buildQueueTracks(
        from playlists: [LocalPlaylist],
        libraryPath: String,
        deduplicateVideoIDs: Bool
    ) -> [QueueTrack] {
        var result: [QueueTrack] = []
        var seen: Set<String> = []
        for pl in playlists {
            for track in pl.tracks {
                guard let item = makeQueueTrack(from: track, playlistName: pl.name, libraryPath: libraryPath) else {
                    continue
                }
                if deduplicateVideoIDs && !seen.insert(item.videoId).inserted {
                    continue
                }
                result.append(item)
            }
        }
        return result
    }

    private func makeQueueTrack(from track: TrackItem, playlistName: String, libraryPath: String) -> QueueTrack? {
        guard let vid = track.videoId, !vid.isEmpty else { return nil }
        let fileURL = URL(fileURLWithPath: libraryPath).appendingPathComponent("\(vid).mp3")
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        let secs = Double(track.duration_seconds ?? "") ?? 0
        return QueueTrack(
            videoId: vid,
            title: track.displayTitle,
            durationSeconds: max(0, secs),
            playlistName: playlistName,
            fileURL: fileURL
        )
    }

    private func enrichMetadata(_ items: [QueueTrack], libraryPath: String) async -> [QueueTrack] {
        await withTaskGroup(of: (Int, TrackMetadata).self) { group in
            for (idx, item) in items.enumerated() {
                group.addTask {
                    let meta = await ArtworkCache.shared.metadata(for: item.videoId, libraryPath: libraryPath)
                    return (idx, meta)
                }
            }
            var updated = items
            for await (idx, meta) in group {
                if let a = meta.artist, !a.isEmpty {
                    updated[idx].artist = a
                }
                if let al = meta.album, !al.isEmpty {
                    updated[idx].album = al
                }
                if let t = meta.title, !t.isEmpty, updated[idx].title == updated[idx].videoId {
                    updated[idx].title = t
                }
            }
            return updated
        }
    }

    private func loadAndPlay(index: Int) {
        guard queue.indices.contains(index) else { return }
        let track = queue[index]

        guard FileManager.default.fileExists(atPath: track.fileURL.path) else {
            playerNotice = "Skipped missing file: \(track.title)"
            if index + 1 < queue.count {
                loadAndPlay(index: index + 1)
            } else {
                isPlaying = false
            }
            return
        }

        currentIndex = index
        currentTime = 0
        duration = track.durationSeconds
        playerNotice = nil
        accumulatedListenSeconds = 0
        lastObservedTime = 0
        currentTrackScrobbled = false
        sentPlayingNowForCurrent = false
        currentTrackStartTimestamp = Int(Date().timeIntervalSince1970)

        removeEndObserver()
        let item = AVPlayerItem(url: track.fileURL)
        player.replaceCurrentItem(with: item)
        applyAudioVolume()

        endObserver = Self.observeEndOfPlayback(for: item, owner: self)

        player.play()
        isPlaying = true

        let targetID = track.queueItemID
        let vid = track.videoId
        let libPath = activeLibraryPath
        Task {
            async let artTask = ArtworkCache.shared.artwork(for: vid, libraryPath: libPath)
            async let metaTask = ArtworkCache.shared.metadata(for: vid, libraryPath: libPath)
            async let durTask = try? item.asset.load(.duration)

            let (art, meta, loadedDur) = await (artTask, metaTask, durTask)
            guard currentTrack?.queueItemID == targetID else { return }

            currentArtwork = art?.image
            if let idx = currentIndex, queue.indices.contains(idx) {
                if let a = meta.artist, !a.isEmpty { queue[idx].artist = a }
                if let al = meta.album, !al.isEmpty { queue[idx].album = al }
            }
            if let loadedDur, loadedDur.isNumeric, loadedDur.seconds > 0 {
                duration = loadedDur.seconds
            }
            updateNowPlayingInfo()
            if isPlaying && !sentPlayingNowForCurrent, let updatedTrack = currentTrack {
                sentPlayingNowForCurrent = true
                scrobbler.submitPlayingNow(track: updatedTrack, durationSeconds: duration)
            }
        }

        updateNowPlayingInfo()
    }

    private func applyAudioVolume() {
        player.isMuted = isMuted
        player.volume = Float(volume)
    }

    private func setupTimeObserver() {
        timeObserverToken = Self.addTimeObserver(to: player, owner: self)
    }

    private func removeEndObserver() {
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
    }

    private func setupRemoteCommands() {
        guard !remoteCommandsConfigured else { return }
        remoteCommandsConfigured = true
        Self.configureRemoteCommands(on: MPRemoteCommandCenter.shared(), owner: self)
    }

    private func updateNowPlayingInfo() {
        let center = MPNowPlayingInfoCenter.default()
        guard let track = currentTrack else {
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyMediaType: MPMediaType.music.rawValue,
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist.isEmpty ? track.playlistName : track.artist,
            MPMediaItemPropertyAlbumTitle: track.album.isEmpty ? track.playlistName : track.album,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
        ]
        if let art = currentArtwork {
            let box = CachedArtwork(image: art)
            info[MPMediaItemPropertyArtwork] = Self.makeMediaArtwork(size: art.size, box: box)
        }
        center.nowPlayingInfo = info
        center.playbackState = isPlaying ? .playing : .paused
    }

    // MARK: - Nonisolated ObjC Callback Bridges (avoids Swift 6 MainActor queue assertions on XPC/AVFoundation queues)

    private func handleSystemMediaKey(_ keyCode: Int) {
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastRemoteCommandUptime < 0.12 {
            return
        }
        lastSystemMediaKeyUptime = now
        switch keyCode {
        case 16: // NX_KEYTYPE_PLAY
            togglePlayPause()
        case 17, 19: // NX_KEYTYPE_NEXT, NX_KEYTYPE_FAST
            nextTrack()
        case 18, 20: // NX_KEYTYPE_PREVIOUS, NX_KEYTYPE_REWIND
            previousTrack()
        default:
            break
        }
    }

    private func shouldIgnoreRemoteCommandDueToRecentSystemKey() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastSystemMediaKeyUptime < 0.12 {
            return true
        }
        lastRemoteCommandUptime = now
        return false
    }

    private nonisolated static func installInputMonitor(owner: AudioPlayer) -> Any? {
        NSEvent.addLocalMonitorForEvents(matching: [.systemDefined, .keyDown]) { [weak owner] event in
            if event.type == .keyDown {
                // Spacebar (keyCode 49) toggles play/pause unless focus is inside a text input or button.
                let unsupportedMods: NSEvent.ModifierFlags = [.command, .control, .option, .shift, .function]
                guard event.keyCode == 49,
                      !event.isARepeat,
                      event.modifierFlags.intersection(unsupportedMods).isEmpty
                else {
                    return event
                }
                let shouldPassThrough = MainActor.assumeIsolated {
                    if let responder = NSApp.keyWindow?.firstResponder,
                       responder is NSText || responder is NSTextField || responder is NSButton {
                        return true
                    }
                    owner?.togglePlayPause()
                    return false
                }
                return shouldPassThrough ? event : nil
            }

            guard event.type == .systemDefined, event.subtype.rawValue == 8 else { return event }
            let data1 = event.data1
            let keyCode = (data1 & 0xFFFF0000) >> 16
            let keyFlags = data1 & 0x0000FFFF
            let keyState = (keyFlags & 0xFF00) >> 8
            let isRepeat = (keyFlags & 0x1) != 0
            // 0xA = key down
            guard keyState == 0xA && !isRepeat else { return event }

            switch keyCode {
            case 16, 17, 18, 19, 20:
                Task { @MainActor [weak owner] in owner?.handleSystemMediaKey(keyCode) }
                return nil
            default:
                return event
            }
        }
    }

    private nonisolated static func makeMediaArtwork(
        size: CGSize,
        box: CachedArtwork
    ) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: size) { _ in box.image }
    }

    private nonisolated static func seekPlayer(
        _ avPlayer: AVPlayer,
        to target: CMTime,
        owner: AudioPlayer
    ) {
        avPlayer.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak owner] _ in
            Task { @MainActor [weak owner] in
                owner?.isSeeking = false
                owner?.updateNowPlayingInfo()
            }
        }
    }

    private nonisolated static func observeEndOfPlayback(
        for item: AVPlayerItem,
        owner: AudioPlayer
    ) -> NSObjectProtocol {
        NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak owner] _ in
            Task { @MainActor [weak owner] in
                owner?.nextTrack(userInitiated: false)
            }
        }
    }

    private nonisolated static func addTimeObserver(
        to avPlayer: AVPlayer,
        owner: AudioPlayer
    ) -> Any {
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        return avPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak owner] time in
            Task { @MainActor [weak owner] in
                guard let owner, !owner.isSeeking else { return }
                let secs = time.seconds
                if secs.isFinite && secs >= 0 {
                    if let prev = owner.lastObservedTime,
                       owner.player.timeControlStatus == .playing {
                        let delta = secs - prev
                        if delta > 0 && delta < 1.5 {
                            owner.accumulatedListenSeconds += delta
                        }
                    }
                    owner.lastObservedTime = secs
                    owner.currentTime = secs
                }
                if let itemDur = owner.player.currentItem?.duration,
                   itemDur.isNumeric && itemDur.seconds > 0 {
                    owner.duration = itemDur.seconds
                }
                // Only sync play/pause from explicit .playing or .paused; ignore .waitingToPlayAtSpecifiedRate
                // during track load so mediaremoted doesn't flip to Paused/0.0 right as playback starts.
                let status = owner.player.timeControlStatus
                if owner.player.currentItem != nil {
                    if status == .playing && !owner.isPlaying {
                        owner.isPlaying = true
                        owner.updateNowPlayingInfo()
                    } else if status == .paused && owner.isPlaying {
                        owner.isPlaying = false
                        owner.updateNowPlayingInfo()
                    }
                }
                if !owner.currentTrackScrobbled,
                   owner.isPlaying,
                   let track = owner.currentTrack,
                   owner.accumulatedListenSeconds >= ListenBrainzScrobbler.scrobbleThreshold(durationSeconds: owner.duration) {
                    owner.currentTrackScrobbled = true
                    owner.scrobbler.scrobble(
                        track: track,
                        listenedAt: owner.currentTrackStartTimestamp,
                        durationSeconds: owner.duration
                    )
                }
            }
        }
    }

    private nonisolated static func configureRemoteCommands(
        on center: MPRemoteCommandCenter,
        owner: AudioPlayer
    ) {
        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak owner] _ in
            Task { @MainActor [weak owner] in
                guard let owner, !owner.shouldIgnoreRemoteCommandDueToRecentSystemKey(), !owner.isPlaying else {
                    return
                }
                owner.togglePlayPause()
            }
            return .success
        }

        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak owner] _ in
            Task { @MainActor [weak owner] in
                guard let owner, !owner.shouldIgnoreRemoteCommandDueToRecentSystemKey(), owner.isPlaying else {
                    return
                }
                owner.togglePlayPause()
            }
            return .success
        }

        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak owner] _ in
            Task { @MainActor [weak owner] in
                guard let owner, !owner.shouldIgnoreRemoteCommandDueToRecentSystemKey() else { return }
                owner.togglePlayPause()
            }
            return .success
        }

        center.nextTrackCommand.isEnabled = true
        center.nextTrackCommand.addTarget { [weak owner] _ in
            Task { @MainActor [weak owner] in
                guard let owner, !owner.shouldIgnoreRemoteCommandDueToRecentSystemKey() else { return }
                owner.nextTrack()
            }
            return .success
        }

        center.previousTrackCommand.isEnabled = true
        center.previousTrackCommand.addTarget { [weak owner] _ in
            Task { @MainActor [weak owner] in
                guard let owner, !owner.shouldIgnoreRemoteCommandDueToRecentSystemKey() else { return }
                owner.previousTrack()
            }
            return .success
        }

        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { [weak owner] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            let target = posEvent.positionTime
            Task { @MainActor [weak owner] in
                owner?.seek(to: target)
            }
            return .success
        }
    }
}
