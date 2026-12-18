import Foundation

struct ScrobbleTrackPayload: Codable, Sendable, Equatable {
    let listenedAt: Int?
    let artistName: String
    let trackName: String
    let releaseName: String?
    let durationMs: Int?
}

@MainActor
@Observable
final class ListenBrainzScrobbler {
    var token: String = ""
    var isEnabled: Bool = true
    var statusText: String = ""
    var verifiedUser: String?
    var pendingCount: Int = 0
    var scrobbledCountSession: Int = 0
    var lastScrobbledTrack: String?

    var onLog: (@MainActor (String, String) -> Void)?

    private let endpointURL = URL(string: "https://api.listenbrainz.org/1/submit-listens")!
    private let validateURL = URL(string: "https://api.listenbrainz.org/1/validate-token")!
    private let queueFileURL: URL
    private var pendingListens: [ScrobbleTrackPayload] = []
    private var isFlushing = false

    var isConfigured: Bool {
        isEnabled && !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    init(queueFileURL: URL? = nil) {
        if let queueFileURL {
            self.queueFileURL = queueFileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            let dir = appSupport.appendingPathComponent("Orpheus", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.queueFileURL = dir.appendingPathComponent("pending_scrobbles.json")
        }
        loadPendingQueue()
    }

    func applyConfig(_ config: [ConfigField]) {
        if let t = config.first(where: { $0.key == "LISTENBRAINZ_TOKEN" })?.value {
            let clean = t.trimmingCharacters(in: .whitespacesAndNewlines)
            if clean != token {
                token = clean
                verifiedUser = nil
            }
        }
        if let enabledRaw = config.first(where: { $0.key == "LISTENBRAINZ_SCROBBLE" })?.value {
            let normalized = enabledRaw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            isEnabled = !["0", "false", "no", "off", "disabled"].contains(normalized)
        }
        if isConfigured && !pendingListens.isEmpty {
            Task { await flushPending() }
        }
    }

    static func resolveMetadata(title: String, artist: String, album: String) -> (artist: String, track: String, album: String?) {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAlbum = album.trimmingCharacters(in: .whitespacesAndNewlines)
        let release = cleanAlbum.isEmpty ? nil : cleanAlbum

        if !cleanArtist.isEmpty {
            return (cleanArtist, cleanTitle.isEmpty ? "Unknown Track" : cleanTitle, release)
        }

        // Parse "Artist - Track Title" if ID3 artist tag is missing.
        if let sepRange = cleanTitle.range(of: " - ") {
            let lhs = String(cleanTitle[..<sepRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let rhs = String(cleanTitle[sepRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !lhs.isEmpty && !rhs.isEmpty {
                return (lhs, rhs, release)
            }
        }

        return ("Unknown Artist", cleanTitle.isEmpty ? "Unknown Track" : cleanTitle, release)
    }

    static func scrobbleThreshold(durationSeconds: Double) -> Double {
        if durationSeconds > 0 {
            return min(240.0, max(12.0, durationSeconds * 0.5))
        }
        return 30.0
    }

    func verifyToken(_ candidate: String? = nil) async -> (valid: Bool, username: String?, message: String) {
        let clean = (candidate ?? token).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            verifiedUser = nil
            statusText = "No ListenBrainz token configured"
            return (false, nil, statusText)
        }

        var req = URLRequest(url: validateURL)
        req.httpMethod = "GET"
        req.setValue("Token \(clean)", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 15

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let valid = obj["valid"] as? Bool {
                let user = obj["user_name"] as? String
                if valid {
                    verifiedUser = user
                    statusText = user.map { "Connected as \($0)" } ?? "Token valid"
                    return (true, user, statusText)
                }
                verifiedUser = nil
                statusText = obj["message"] as? String ?? "Invalid ListenBrainz token (\(code))"
                return (false, nil, statusText)
            }
            statusText = "Unexpected ListenBrainz response (HTTP \(code))"
            return (false, nil, statusText)
        } catch {
            statusText = "Verification failed: \(error.localizedDescription)"
            return (false, nil, statusText)
        }
    }

    func submitPlayingNow(track: QueueTrack, durationSeconds: Double) {
        guard isConfigured else { return }
        let resolved = Self.resolveMetadata(title: track.title, artist: track.artist, album: track.album)
        let durMs = durationSeconds > 0 ? Int(durationSeconds * 1000.0) : nil
        let payload = ScrobbleTrackPayload(
            listenedAt: nil,
            artistName: resolved.artist,
            trackName: resolved.track,
            releaseName: resolved.album,
            durationMs: durMs
        )
        let authToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            do {
                try await postListens(listenType: "playing_now", items: [payload], authToken: authToken)
            } catch {
                onLog?("WARNING", "ListenBrainz playing_now failed: \(error.localizedDescription)")
            }
        }
    }

    func scrobble(track: QueueTrack, listenedAt: Int, durationSeconds: Double) {
        guard isConfigured else { return }
        let resolved = Self.resolveMetadata(title: track.title, artist: track.artist, album: track.album)
        let durMs = durationSeconds > 0 ? Int(durationSeconds * 1000.0) : nil
        let item = ScrobbleTrackPayload(
            listenedAt: listenedAt,
            artistName: resolved.artist,
            trackName: resolved.track,
            releaseName: resolved.album,
            durationMs: durMs
        )
        let authToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = "\(resolved.artist) — \(resolved.track)"

        Task {
            do {
                try await postListens(listenType: "single", items: [item], authToken: authToken)
                scrobbledCountSession += 1
                lastScrobbledTrack = summary
                statusText = "Scrobbled \(summary)"
                onLog?("INFO", "Scrobbled to ListenBrainz: \(summary)")
                if !pendingListens.isEmpty {
                    await flushPending()
                }
            } catch {
                enqueuePending(item)
                statusText = "Queued offline scrobble (\(pendingListens.count) pending)"
                onLog?("WARNING", "ListenBrainz scrobble queued offline (\(error.localizedDescription))")
            }
        }
    }

    func flushPending() async {
        guard isConfigured, !pendingListens.isEmpty, !isFlushing else { return }
        isFlushing = true
        defer { isFlushing = false }

        let authToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let batch = pendingListens.sorted { ($0.listenedAt ?? 0) < ($1.listenedAt ?? 0) }
        let listenType = batch.count == 1 ? "single" : "import"

        do {
            try await postListens(listenType: listenType, items: batch, authToken: authToken)
            let count = batch.count
            pendingListens.removeAll()
            savePendingQueue()
            pendingCount = 0
            scrobbledCountSession += count
            statusText = "Flushed \(count) queued scrobble(s)"
            onLog?("INFO", "Flushed \(count) pending ListenBrainz scrobble(s)")
        } catch {
            statusText = "Pending flush failed: \(error.localizedDescription)"
            onLog?("WARNING", "Could not flush pending scrobbles: \(error.localizedDescription)")
        }
    }

    // MARK: - Networking & Persistence

    private func postListens(
        listenType: String,
        items: [ScrobbleTrackPayload],
        authToken: String
    ) async throws {
        var payloadDicts: [[String: Any]] = []
        payloadDicts.reserveCapacity(items.count)

        for item in items {
            var addInfo: [String: Any] = [
                "media_player": "Orpheus",
                "submission_client": "Orpheus",
                "submission_client_version": "1.0",
            ]
            if let durMs = item.durationMs, durMs > 0 {
                addInfo["duration_ms"] = durMs
            }

            var trackMeta: [String: Any] = [
                "artist_name": item.artistName,
                "track_name": item.trackName,
                "additional_info": addInfo,
            ]
            if let release = item.releaseName, !release.isEmpty {
                trackMeta["release_name"] = release
            }

            var entry: [String: Any] = ["track_metadata": trackMeta]
            if let ts = item.listenedAt {
                entry["listened_at"] = ts
            }
            payloadDicts.append(entry)
        }

        let bodyObj: [String: Any] = [
            "listen_type": listenType,
            "payload": payloadDicts,
        ]
        let bodyData = try JSONSerialization.data(withJSONObject: bodyObj)

        var req = URLRequest(url: endpointURL)
        req.httpMethod = "POST"
        req.setValue("Token \(authToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = bodyData
        req.timeoutInterval = 15

        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else {
            let detail = String(data: data, encoding: .utf8) ?? "HTTP \(status)"
            throw NSError(
                domain: "ListenBrainz",
                code: status,
                userInfo: [NSLocalizedDescriptionKey: "HTTP \(status): \(detail)"]
            )
        }
    }

    private func enqueuePending(_ item: ScrobbleTrackPayload) {
        pendingListens.append(item)
        if pendingListens.count > 1000 {
            pendingListens.removeFirst(pendingListens.count - 1000)
        }
        pendingCount = pendingListens.count
        savePendingQueue()
    }

    private func loadPendingQueue() {
        guard FileManager.default.fileExists(atPath: queueFileURL.path),
              let data = try? Data(contentsOf: queueFileURL),
              let decoded = try? JSONDecoder().decode([ScrobbleTrackPayload].self, from: data)
        else { return }
        pendingListens = decoded
        pendingCount = decoded.count
    }

    private func savePendingQueue() {
        if pendingListens.isEmpty {
            try? FileManager.default.removeItem(at: queueFileURL)
            return
        }
        if let data = try? JSONEncoder().encode(pendingListens) {
            try? data.write(to: queueFileURL, options: .atomic)
        }
    }
}
