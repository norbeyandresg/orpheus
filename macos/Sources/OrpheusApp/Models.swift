import Foundation

struct TrackItem: Codable, Identifiable, Hashable, Sendable {
    let videoId: String?
    let title: String?
    let duration_seconds: String?
    let downloaded: Bool?

    var id: String { videoId ?? (title ?? UUID().uuidString) }

    var isSynced: Bool {
        downloaded ?? false
    }

    var displayTitle: String {
        let t = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return t.isEmpty ? (videoId ?? "Unknown Track") : t
    }

    var formattedDuration: String {
        guard let raw = duration_seconds, let secs = Int(raw), secs >= 0 else {
            return "—"
        }
        let mins = secs / 60
        let rem = secs % 60
        return String(format: "%d:%02d", mins, rem)
    }
}

enum PlaylistSyncStatus: Equatable, Sendable {
    case notSynced(total: Int)
    case partiallySynced(synced: Int, total: Int)
    case fullSynced(total: Int)

    var label: String {
        switch self {
        case .notSynced:
            "Not Synced"
        case .partiallySynced(let synced, let total):
            "Partially Synced (\(synced)/\(total))"
        case .fullSynced(let total):
            "Full Synced (\(total))"
        }
    }
}

struct LocalPlaylist: Codable, Identifiable, Hashable, Sendable {
    let name: String
    let is_blend: Bool
    let sources: [String]
    let tracks: [TrackItem]

    var id: String { name }

    var downloadedCount: Int {
        tracks.filter(\.isSynced).count
    }

    func syncStatus(upstreamCount: Int?) -> PlaylistSyncStatus {
        let dl = downloadedCount
        let localTotal = tracks.count
        let up = is_blend ? nil : upstreamCount
        let effectiveTotal = up.map { max(localTotal, $0) } ?? localTotal

        if dl == 0 {
            return .notSynced(total: effectiveTotal)
        }
        if dl == localTotal && localTotal > 0 && (up == nil || up == localTotal) {
            return .fullSynced(total: localTotal)
        }
        return .partiallySynced(synced: dl, total: effectiveTotal)
    }

    var formattedTotalDuration: String {
        let totalSecs = tracks.reduce(0) { sum, t in
            guard let raw = t.duration_seconds, let s = Int(raw), s > 0 else { return sum }
            return sum + s
        }
        guard totalSecs > 0 else { return "" }
        let hours = totalSecs / 3600
        let mins = (totalSecs % 3600) / 60
        if hours > 0 {
            return "\(hours)h \(mins)m"
        }
        return "\(max(1, mins))m"
    }
}

struct ConfigField: Codable, Identifiable, Hashable, Sendable {
    let key: String
    let label: String
    let desc: String
    let value: String
    let `default`: String
    let source: String
    let is_path: Bool

    var id: String { key }
}

struct DeviceTransferStatus: Equatable, Sendable {
    let total: Int
    let uploaded: Int
    let uploading: Int
    let errors: Int
    let checkedAt: Date

    var fraction: Double {
        guard total > 0 else { return 0 }
        return min(1.0, Double(uploaded) / Double(total))
    }

    var isTransferring: Bool { uploading > 0 }
}

struct DeviceProfile: Codable, Identifiable, Hashable, Sendable {
    let name: String
    let mount_path: String
    let music_dir: String
    let playlists_dir: String
    let audio_prefix: String
    let delete_removed: Bool
    let playlists: [String]?
    let mounted: Bool

    var id: String { name }

    var selectedPlaylists: [String] { playlists ?? [] }
    var isMacDroidCloudStorage: Bool { mount_path.contains("/Library/CloudStorage/MacDroid-") }
}

struct MountedVolume: Codable, Identifiable, Hashable, Sendable {
    let name: String
    let path: String

    var id: String { path }
}

struct PackageInfo: Codable, Identifiable, Hashable, Sendable {
    let name: String
    let version: String

    var id: String { name }
}

struct BridgeState: Codable, Sendable {
    let playlists: [LocalPlaylist]
    let config: [ConfigField]
    let devices: [DeviceProfile]
    let volumes: [MountedVolume]
    let packages: [PackageInfo]
    let env_path: String
}

struct UpstreamPlaylist: Codable, Identifiable, Hashable, Sendable {
    let playlistId: String?
    let title: String
    let count: Int?
    let ignored: Bool

    var id: String { playlistId ?? title }
}

struct DiscoveryTrack: Codable, Identifiable, Hashable, Sendable {
    let title: String
    let artist: String
    let album: String?
    let duration_ms: Int?

    var id: String { "\(artist)—\(title)" }

    var formattedDuration: String {
        guard let ms = duration_ms, ms > 0 else { return "—" }
        let secs = ms / 1000
        return String(format: "%d:%02d", secs / 60, secs % 60)
    }
}

struct WeeklyDiscovery: Codable, Sendable {
    let title: String
    let week: String
    let current_week: String
    let is_current: Bool
    let playlist_mbid: String
    let tracks: [DiscoveryTrack]
}

struct DeduplicateTrackItem: Codable, Identifiable, Hashable, Sendable {
    let videoId: String
    let title: String
    let artist: String
    let duration: String
    let reason: String
    let kept_videoId: String
    let scope: String

    var id: String { "\(videoId)-\(scope)-\(reason)-\(title)" }
}

struct DeduplicateKeptTrack: Codable, Hashable, Sendable {
    let videoId: String
    let title: String
    let artist: String
    let duration: String
    let scope: String
}

struct DeduplicateGroup: Codable, Identifiable, Hashable, Sendable {
    let group_id: String
    let kept: DeduplicateKeptTrack
    let duplicates: [DeduplicateTrackItem]

    var id: String { group_id }
}

struct DeduplicateItem: Codable, Identifiable, Hashable, Sendable {
    let playlist: String
    let local_before: Int
    let local_after: Int
    let local_removed: Int
    let upstream_found: Bool
    let upstream_before: Int
    let upstream_after: Int
    let upstream_removed: Int
    let upstream_unremovable: Int
    let deleted_audio: Int
    let duplicate_titles: [String]
    let duplicates: [DeduplicateTrackItem]
    let duplicate_groups: [DeduplicateGroup]

    var id: String { playlist }
}

struct DeduplicateReport: Codable, Identifiable, Sendable {
    var id: String { results.map(\.playlist).joined(separator: "|") }
    let results: [DeduplicateItem]
    let playlists_processed: Int
    let total_local_removed: Int
    let total_upstream_removed: Int
    let total_deleted_audio: Int
    let dry_run: Bool
}

struct LogEntry: Identifiable, Hashable, Sendable {
    let id = UUID()
    let timestamp: Date
    let level: String
    let message: String
}

struct JobProgress: Equatable, Sendable {
    var phase: String
    var current: String
    var done: Int
    var total: Int
    var itemDone: Int
    var itemTotal: Int

    var overallFraction: Double {
        guard total > 0 else { return 0 }
        let itemFrac = itemTotal > 0 ? Double(itemDone) / Double(itemTotal) : 0
        if total == 1 && itemTotal > 0 {
            return min(1.0, itemFrac)
        }
        return min(1.0, (Double(done) + itemFrac) / Double(total))
    }
}

enum SidebarSection: Hashable, Identifiable {
    case library
    case blends
    case discovery
    case devices
    case logs

    var id: Self { self }

    var title: String {
        switch self {
        case .library: "Library"
        case .blends: "Blends"
        case .discovery: "Discovery"
        case .devices: "Devices"
        case .logs: "Activity"
        }
    }

    var systemImage: String {
        switch self {
        case .library: "music.note.list"
        case .blends: "sparkles.rectangle.stack"
        case .discovery: "waveform.path.ecg"
        case .devices: "externaldrive.connected.to.line.below"
        case .logs: "text.alignleft"
        }
    }
}

struct OrpheusQuickAction: Identifiable {
    let id: String
    let title: String
    let subtitle: String?
    let systemImage: String
    let isAccent: Bool
    let isDisabled: Bool
    let action: @MainActor () -> Void

    init(
        id: String,
        title: String,
        subtitle: String? = nil,
        systemImage: String,
        isAccent: Bool = false,
        isDisabled: Bool = false,
        action: @escaping @MainActor () -> Void
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.isAccent = isAccent
        self.isDisabled = isDisabled
        self.action = action
    }
}
