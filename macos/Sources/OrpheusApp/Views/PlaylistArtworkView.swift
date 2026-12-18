import SwiftUI

struct PlaylistArtworkView: View {
    let playlist: LocalPlaylist
    let libraryPath: String
    var cornerRadius: CGFloat = 12

    @State private var covers: [CachedArtwork] = []

    private var trackSignature: String {
        let head = playlist.tracks.prefix(8).compactMap(\.videoId).joined(separator: ",")
        return "\(playlist.name)|\(playlist.tracks.count)|\(libraryPath)|\(head)"
    }

    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            ZStack {
                if covers.count >= 4 {
                    mosaicGrid(side: side)
                } else if let first = covers.first {
                    Image(nsImage: first.image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: side, height: side)
                        .clipped()
                } else {
                    placeholderTile
                }
            }
            .frame(width: side, height: side)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(.primary.opacity(0.08), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.14), radius: 8, x: 0, y: 4)
        }
        .aspectRatio(1, contentMode: .fit)
        .task(id: trackSignature) {
            covers = await ArtworkCache.shared.playlistCovers(
                for: playlist.tracks,
                libraryPath: libraryPath,
                maxCount: 4
            )
        }
    }

    private func mosaicGrid(side: CGFloat) -> some View {
        let half = side / 2
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                tileCell(covers[0].image, size: half)
                tileCell(covers[1].image, size: half)
            }
            HStack(spacing: 0) {
                tileCell(covers[2].image, size: half)
                tileCell(covers[3].image, size: half)
            }
        }
    }

    private func tileCell(_ image: NSImage, size: CGFloat) -> some View {
        Image(nsImage: image)
            .resizable()
            .scaledToFill()
            .frame(width: size, height: size)
            .clipped()
    }

    private var placeholderTile: some View {
        let hue = Double(abs(playlist.name.hashValue) % 360) / 360.0
        let c1 = Color(hue: hue, saturation: 0.42, brightness: 0.62)
        let c2 = Color(hue: (hue + 0.12).truncatingRemainder(dividingBy: 1.0), saturation: 0.55, brightness: 0.34)
        return LinearGradient(colors: [c1, c2], startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay {
                Image(systemName: playlist.is_blend ? "sparkles.rectangle.stack" : "music.note.list")
                    .font(.system(size: 34, weight: .light))
                    .foregroundStyle(.white.opacity(0.85))
            }
    }
}

struct TrackThumbnailView: View {
    let videoId: String?
    let libraryPath: String
    var size: CGFloat = 34

    @State private var art: CachedArtwork?

    var body: some View {
        ZStack {
            if let art {
                Image(nsImage: art.image)
                    .resizable()
                    .scaledToFill()
            } else {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(.quaternary)
                    .overlay {
                        Image(systemName: "music.note")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
        )
        .task(id: "\(libraryPath)::\(videoId ?? "")") {
            guard let vid = videoId, !vid.isEmpty else {
                art = nil
                return
            }
            art = await ArtworkCache.shared.artwork(for: vid, libraryPath: libraryPath)
        }
    }
}
