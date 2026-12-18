import SwiftUI

struct DiscoveryView: View {
    @Bindable var store: AppStore
    @State private var confirmOverwrite = false

    var body: some View {
        VStack(spacing: 0) {
            OrpheusPageHeader(
                "Weekly Discovery",
                subtitle: store.discovery.map { "\($0.tracks.count) tracks · week of \($0.week)" },
                actions: {
                    OrpheusHeaderIconButton(
                        systemImage: "arrow.clockwise",
                        helpText: "Fetch latest Weekly Exploration from ListenBrainz",
                        isDisabled: store.isLoading || store.activeProgress != nil
                    ) {
                        Task { await store.fetchDiscovery() }
                    }

                    if let data = store.discovery, !data.tracks.isEmpty {
                        Button("Overwrite YT Music") {
                            confirmOverwrite = true
                        }
                        .buttonStyle(OrpheusPrimaryButtonStyle())
                        .disabled(store.activeProgress != nil)
                        .help("Replace your YouTube Music discovery playlist with these tracks")
                    }
                }
            )

            if let data = store.discovery {
                VStack(spacing: 0) {
                    HStack(spacing: 10) {
                        Text(data.title)
                            .font(.headline)
                        Text(data.is_current ? "Current Week" : "Outdated (\(data.week))")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                (data.is_current ? OrpheusTheme.emerald : Color.orange).opacity(0.16),
                                in: Capsule()
                            )
                            .foregroundStyle(data.is_current ? OrpheusTheme.emerald : .orange)
                        Spacer()
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 10)
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1)
                    }

                    Table(data.tracks) {
                        TableColumn("Artist") { track in
                            Text(track.artist).lineLimit(1)
                        }
                        TableColumn("Title") { track in
                            Text(track.title).lineLimit(1)
                        }
                        TableColumn("Album") { track in
                            Text(track.album ?? "—")
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        TableColumn("Duration") { track in
                            Text(track.formattedDuration)
                                .font(.body.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .width(min: 65, ideal: 75, max: 90)
                    }
                    .scrollContentBackground(.hidden)
                }
            } else {
                Spacer()
                ContentUnavailableView {
                    Label("Weekly Discovery", systemImage: "waveform.path.ecg")
                } description: {
                    Text("Fetch your latest ListenBrainz Weekly Exploration playlist and optionally push it to YouTube Music.")
                } actions: {
                    Button("Fetch Weekly Discovery") {
                        Task { await store.fetchDiscovery() }
                    }
                    .buttonStyle(OrpheusPrimaryButtonStyle())
                    .disabled(store.isLoading)
                    .help("Fetch your latest ListenBrainz Weekly Exploration playlist")
                }
                Spacer()
            }
        }
        .confirmationDialog(
            "Overwrite YouTube Music discovery playlist?",
            isPresented: $confirmOverwrite,
            titleVisibility: .visible
        ) {
            Button("Overwrite Playlist", role: .destructive) {
                Task { await store.overwriteDiscovery() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes existing tracks in your configured discovery playlist and replaces them with these \(store.discovery?.tracks.count ?? 0) tracks.")
        }
    }
}
