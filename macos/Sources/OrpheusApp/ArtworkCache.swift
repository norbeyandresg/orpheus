import AppKit
import AVFoundation
import Foundation

struct CachedArtwork: @unchecked Sendable {
    let image: NSImage
}

struct TrackMetadata: Sendable, Hashable {
    let title: String?
    let artist: String?
    let album: String?
}

actor ArtworkCache {
    static let shared = ArtworkCache()

    private var cache: [String: CachedArtwork] = [:]
    private var missing: Set<String> = []
    private var inFlight: [String: Task<CachedArtwork?, Never>] = [:]
    private var metadataCache: [String: TrackMetadata] = [:]
    private var metadataInFlight: [String: Task<TrackMetadata, Never>] = [:]

    func artwork(for videoId: String, libraryPath: String) async -> CachedArtwork? {
        let key = "\(libraryPath)::\(videoId)"
        if let art = cache[key] {
            return art
        }
        if missing.contains(key) {
            return nil
        }
        if let existing = inFlight[key] {
            return await existing.value
        }

        let task = Task<CachedArtwork?, Never> {
            await Self.extractArtwork(videoId: videoId, libraryPath: libraryPath)
        }
        inFlight[key] = task
        let result = await task.value
        inFlight.removeValue(forKey: key)

        if let result {
            if cache.count >= 400, let firstKey = cache.keys.first {
                cache.removeValue(forKey: firstKey)
            }
            cache[key] = result
        } else {
            missing.insert(key)
        }
        return result
    }

    func playlistCovers(
        for tracks: [TrackItem],
        libraryPath: String,
        maxCount: Int = 4
    ) async -> [CachedArtwork] {
        var images: [CachedArtwork] = []
        var seen: Set<String> = []
        for track in tracks {
            guard let vid = track.videoId, !vid.isEmpty, seen.insert(vid).inserted else {
                continue
            }
            if let art = await artwork(for: vid, libraryPath: libraryPath) {
                images.append(art)
                if images.count >= maxCount {
                    break
                }
            }
        }
        return images
    }

    func metadata(for videoId: String, libraryPath: String) async -> TrackMetadata {
        let key = "\(libraryPath)::\(videoId)"
        if let cached = metadataCache[key] {
            return cached
        }
        if let existing = metadataInFlight[key] {
            return await existing.value
        }

        let task = Task<TrackMetadata, Never> {
            await Self.extractMetadata(videoId: videoId, libraryPath: libraryPath)
        }
        metadataInFlight[key] = task
        let result = await task.value
        metadataInFlight.removeValue(forKey: key)

        if metadataCache.count >= 1200, let firstKey = metadataCache.keys.first {
            metadataCache.removeValue(forKey: firstKey)
        }
        metadataCache[key] = result
        return result
    }

    private static func extractMetadata(videoId: String, libraryPath: String) async -> TrackMetadata {
        let mp3URL = URL(fileURLWithPath: libraryPath).appendingPathComponent("\(videoId).mp3")
        guard FileManager.default.fileExists(atPath: mp3URL.path) else {
            return TrackMetadata(title: nil, artist: nil, album: nil)
        }
        let asset = AVURLAsset(url: mp3URL)
        guard let meta = try? await asset.load(.commonMetadata) else {
            return TrackMetadata(title: nil, artist: nil, album: nil)
        }

        func firstString(_ identifier: AVMetadataIdentifier) async -> String? {
            let items = AVMetadataItem.metadataItems(from: meta, filteredByIdentifier: identifier)
            for item in items {
                if let str = try? await item.load(.stringValue) {
                    let clean = str.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty {
                        return clean
                    }
                }
            }
            return nil
        }

        let title = await firstString(.commonIdentifierTitle)
        let artist = await firstString(.commonIdentifierArtist)
        let album = await firstString(.commonIdentifierAlbumName)
        return TrackMetadata(title: title, artist: artist, album: album)
    }

    private static func extractArtwork(videoId: String, libraryPath: String) async -> CachedArtwork? {
        let mp3URL = URL(fileURLWithPath: libraryPath).appendingPathComponent("\(videoId).mp3")
        if FileManager.default.fileExists(atPath: mp3URL.path) {
            let asset = AVURLAsset(url: mp3URL)
            if let meta = try? await asset.load(.commonMetadata) {
                let items = AVMetadataItem.metadataItems(
                    from: meta,
                    filteredByIdentifier: .commonIdentifierArtwork
                )
                for item in items {
                    if let data = try? await item.load(.dataValue), let img = NSImage(data: data) {
                        return CachedArtwork(image: img)
                    }
                }
            }
        }

        for ext in ["webp", "jpg", "jpeg", "png"] {
            let imgURL = URL(fileURLWithPath: libraryPath).appendingPathComponent("\(videoId).\(ext)")
            if FileManager.default.fileExists(atPath: imgURL.path),
               let img = NSImage(contentsOf: imgURL) {
                return CachedArtwork(image: img)
            }
        }
        return nil
    }
}
