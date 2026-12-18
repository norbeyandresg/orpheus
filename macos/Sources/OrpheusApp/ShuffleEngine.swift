import Foundation

enum RepeatMode: String, CaseIterable, Sendable {
    case off
    case all
    case one

    var next: RepeatMode {
        switch self {
        case .off: .all
        case .all: .one
        case .one: .off
        }
    }

    var systemImage: String {
        switch self {
        case .off: "repeat"
        case .all: "repeat"
        case .one: "repeat.1"
        }
    }

    var helpText: String {
        switch self {
        case .off: "Repeat Off — click to repeat queue"
        case .all: "Repeat Queue — click to repeat current track"
        case .one: "Repeat Current Track — click to turn repeat off"
        }
    }
}

struct QueueTrack: Identifiable, Hashable, Sendable {
    let queueItemID: UUID
    let videoId: String
    var title: String
    var artist: String
    var album: String
    var durationSeconds: Double
    let playlistName: String
    let fileURL: URL

    var id: UUID { queueItemID }

    init(
        queueItemID: UUID = UUID(),
        videoId: String,
        title: String,
        artist: String = "",
        album: String = "",
        durationSeconds: Double = 0,
        playlistName: String,
        fileURL: URL
    ) {
        self.queueItemID = queueItemID
        self.videoId = videoId
        self.title = title
        self.artist = artist
        self.album = album
        self.durationSeconds = durationSeconds
        self.playlistName = playlistName
        self.fileURL = fileURL
    }

    var subtitleText: String {
        if !artist.isEmpty && !playlistName.isEmpty {
            return "\(artist) · \(playlistName)"
        }
        return artist.isEmpty ? playlistName : artist
    }
}

enum ShuffleEngine {
    /// Extract a grouping key used to space out tracks by the same artist or title stem.
    static func spreadKey(for track: QueueTrack) -> String {
        let rawArtist = track.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rawArtist.isEmpty {
            return "artist:" + primaryArtistToken(rawArtist)
        }

        // Heuristic fallback for YT titles formatted as "Artist - Song Title".
        if let range = track.title.range(of: " - ") {
            let prefix = String(track.title[..<range.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !prefix.isEmpty {
                return "artist:" + primaryArtistToken(prefix)
            }
        }

        // Normalized stem fallback keeps different uploads/versions of the same song apart.
        let stem = normalizedStem(track.title)
        return stem.isEmpty ? "id:\(track.videoId)" : "stem:\(stem)"
    }

    /// Reorder `items` using circular interval spacing per artist/stem plus an anti-clump pass.
    static func smartShuffle(
        _ items: [QueueTrack],
        pinnedFirst: QueueTrack? = nil,
        avoidLeadingVideoId: String? = nil,
        avoidLeadingKey: String? = nil
    ) -> [QueueTrack] {
        var pool = items
        if let pinnedFirst {
            pool.removeAll { $0.queueItemID == pinnedFirst.queueItemID }
        }
        guard !pool.isEmpty else {
            return pinnedFirst.map { [$0] } ?? []
        }

        // Group items by spreadKey, randomizing order inside each group.
        var groups: [String: [QueueTrack]] = [:]
        for item in pool {
            groups[spreadKey(for: item), default: []].append(item)
        }

        var scored: [(pos: Double, tie: Double, item: QueueTrack)] = []
        scored.reserveCapacity(pool.count)

        for (_, groupItems) in groups {
            let shuffledGroup = groupItems.shuffled()
            let count = shuffledGroup.count
            if count == 1, let single = shuffledGroup.first {
                scored.append((Double.random(in: 0.0..<1.0), Double.random(in: 0.0..<1.0), single))
                continue
            }

            let step = 1.0 / Double(count)
            let phase = Double.random(in: 0.0..<step)
            for (idx, item) in shuffledGroup.enumerated() {
                let jitter = Double.random(in: 0.18...0.82)
                let rawPos = (Double(idx) + jitter) * step + phase
                let wrapped = rawPos >= 1.0 ? rawPos - 1.0 : rawPos
                scored.append((wrapped, Double.random(in: 0.0..<1.0), item))
            }
        }

        scored.sort {
            if $0.pos != $1.pos { return $0.pos < $1.pos }
            return $0.tie < $1.tie
        }

        var arranged = scored.map(\.item)
        preventAdjacentClumps(
            &arranged,
            leadingKey: pinnedFirst.map(spreadKey) ?? avoidLeadingKey,
            avoidLeadingVideoId: pinnedFirst == nil ? avoidLeadingVideoId : nil
        )

        if let pinnedFirst {
            return [pinnedFirst] + arranged
        }
        return arranged
    }

    private static func preventAdjacentClumps(
        _ tracks: inout [QueueTrack],
        leadingKey: String?,
        avoidLeadingVideoId: String?
    ) {
        guard tracks.count > 1 else { return }

        var prevKey = leadingKey
        for idx in tracks.indices {
            let current = tracks[idx]
            let key = spreadKey(for: current)
            let hitsPrevKey = (prevKey != nil && key == prevKey)
            let hitsLeadingVideo = (idx == 0 && avoidLeadingVideoId != nil && current.videoId == avoidLeadingVideoId)

            if hitsPrevKey || hitsLeadingVideo {
                let nextKey = (idx + 1 < tracks.count) ? spreadKey(for: tracks[idx + 1]) : nil
                if let candidateIdx = ((idx + 1)..<tracks.count).first(where: { j in
                    let cand = tracks[j]
                    let candKey = spreadKey(for: cand)
                    if candKey == prevKey { return false }
                    if idx == 0, let avoidVid = avoidLeadingVideoId, cand.videoId == avoidVid { return false }
                    // Prefer a candidate that also avoids colliding right after swapping.
                    return nextKey == nil || candKey != nextKey
                }) ?? ((idx + 1)..<tracks.count).first(where: { j in
                    let cand = tracks[j]
                    return spreadKey(for: cand) != prevKey
                        && (idx > 0 || cand.videoId != avoidLeadingVideoId)
                }) {
                    tracks.swapAt(idx, candidateIdx)
                }
            }
            prevKey = spreadKey(for: tracks[idx])
        }
    }

    private static func primaryArtistToken(_ artist: String) -> String {
        let lower = artist.lowercased()
        let separators = [",", "&", " feat. ", " feat ", " ft. ", " ft ", " x "]
        var first = lower
        for sep in separators {
            if let range = first.range(of: sep) {
                first = String(first[..<range.lowerBound])
            }
        }
        return first
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    private static func normalizedStem(_ title: String) -> String {
        var s = title.lowercased()
        for pair in [("(", ")"), ("[", "]")] {
            while let start = s.firstIndex(of: Character(pair.0)),
                  let end = s[start...].firstIndex(of: Character(pair.1)) {
                s.removeSubrange(start...end)
            }
        }
        return s
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
