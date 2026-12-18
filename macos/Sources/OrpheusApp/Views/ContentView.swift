import AppKit
import SwiftUI

struct ContentView: View {
    @Bindable var store: AppStore
    @State private var section: SidebarSection = .library

    private let sections: [SidebarSection] = [
        .library,
        .blends,
        .discovery,
        .devices,
        .logs,
    ]

    var body: some View {
        ZStack {
            OrpheusTheme.canvasBackground
                .ignoresSafeArea()

            VStack(spacing: 0) {
                if let err = store.errorMessage {
                    errorBanner(err)
                } else if let notice = store.player.playerNotice {
                    noticeBanner(notice)
                }

                Group {
                    if store.player.showingNowPlaying && store.player.currentTrack != nil {
                        NowPlayingView(player: store.player, store: store)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    } else {
                        switch section {
                        case .library:
                            LibraryView(store: store, blendsOnly: false)
                        case .blends:
                            LibraryView(store: store, blendsOnly: true)
                        case .discovery:
                            DiscoveryView(store: store)
                        case .devices:
                            DevicesView(store: store)
                        case .logs:
                            LogsView(store: store)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            HStack {
                Spacer(minLength: 76)
                topNavDock
                Spacer(minLength: 76)
            }
            .padding(.top, 6)
            .padding(.bottom, 6)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if store.activeProgress != nil || store.player.currentTrack != nil {
                VStack(spacing: 8) {
                    if let prog = store.activeProgress {
                        floatingProgressCard(prog)
                    }
                    if store.player.currentTrack != nil {
                        MiniPlayerBar(player: store.player, store: store)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 14)
                .padding(.top, 4)
            }
        }
    }

    private var topNavDock: some View {
        HStack(spacing: 4) {
            dockBrandIcon
                .padding(.leading, 3)

            Divider()
                .frame(height: 16)
                .padding(.horizontal, 3)

            ForEach(Array(sections.enumerated()), id: \.element) { idx, item in
                DockItemButton(
                    section: item,
                    isSelected: !store.player.showingNowPlaying && section == item,
                    badgeCount: badgeCount(for: item),
                    badgeIsAlert: item == .logs,
                    shortcutNumber: idx + 1,
                    action: {
                        withAnimation(.snappy(duration: 0.18)) {
                            store.player.showingNowPlaying = false
                            section = item
                        }
                    }
                )
            }

            Divider()
                .frame(height: 16)
                .padding(.horizontal, 3)

            HStack(spacing: 6) {
                Group {
                    if store.isLoading || store.activeProgress != nil {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Circle()
                            .fill(store.errorMessage == nil ? OrpheusTheme.emerald : Color.orange)
                            .frame(width: 7, height: 7)
                            .shadow(
                                color: (store.errorMessage == nil ? OrpheusTheme.emerald : Color.orange)
                                    .opacity(0.6),
                                radius: 4
                            )
                    }
                }
                .help(store.statusMessage)

                SettingsLink {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Settings (⌘,)")
            }
            .padding(.trailing, 4)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.ultraThinMaterial, in: Capsule())
        .background(
            OrpheusTheme.obsidian.opacity(0.60),
            in: Capsule()
        )
        .overlay(
            Capsule()
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            OrpheusTheme.emerald.opacity(0.28),
                            OrpheusTheme.cyan.opacity(0.28),
                            .white.opacity(0.10),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.85
                )
        )
        .shadow(color: .black.opacity(0.35), radius: 14, x: 0, y: 4)
    }

    private var dockBrandIcon: some View {
        Group {
            if let url = Bundle.main.url(forResource: "logo", withExtension: "png"),
               let img = NSImage(contentsOf: url) {
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 24, height: 24)
                    .shadow(color: OrpheusTheme.cyan.opacity(0.25), radius: 6)
            } else {
                Image(systemName: "music.quarternote.3")
                    .font(.body)
                    .foregroundStyle(OrpheusTheme.brandGradient)
                    .frame(width: 24, height: 24)
            }
        }
        .help("Orpheus — \(store.statusMessage)")
    }

    private func badgeCount(for item: SidebarSection) -> Int {
        switch item {
        case .library, .blends, .discovery:
            return 0
        case .devices:
            return store.devices.filter(\.mounted).count
        case .logs:
            return store.logs.filter { $0.level == "ERROR" || $0.level == "WARNING" }.count
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.callout)
                .lineLimit(2)
            Spacer()
            Button("Dismiss") {
                store.errorMessage = nil
            }
            .buttonStyle(.borderless)
            .help("Dismiss error message")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(Color.orange.opacity(0.12))
        .overlay(alignment: .bottom) { Divider() }
    }

    private func noticeBanner(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "music.note")
                .foregroundStyle(OrpheusTheme.cyan)
            Text(message)
                .font(.callout)
                .lineLimit(2)
            Spacer()
            Button("Dismiss") {
                store.player.playerNotice = nil
            }
            .buttonStyle(.borderless)
            .help("Dismiss player notice")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(OrpheusTheme.cyan.opacity(0.10))
        .overlay(alignment: .bottom) { Divider() }
    }

    private func floatingProgressCard(_ prog: JobProgress) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text(prog.current.isEmpty ? prog.phase.capitalized : prog.current)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                Spacer()
                if prog.itemTotal > 0 {
                    Text("\(prog.itemDone)/\(prog.itemTotal)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if prog.total > 1 {
                    Text("(\(prog.done)/\(prog.total) playlists)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Button("Cancel") {
                    store.cancelActiveJob()
                }
                .controlSize(.small)
                .help("Stop the running task")
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.10))
                    Capsule()
                        .fill(OrpheusTheme.brandGradient)
                        .frame(width: max(8, geo.size.width * prog.overallFraction))
                }
            }
            .frame(height: 5)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(maxWidth: 500)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(OrpheusTheme.cyan.opacity(0.25), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.30), radius: 12, x: 0, y: 4)
    }
}

private struct DockItemButton: View {
    let section: SidebarSection
    let isSelected: Bool
    let badgeCount: Int
    let badgeIsAlert: Bool
    let shortcutNumber: Int
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: section.systemImage)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(
                            isSelected
                                ? Color(red: 0.03, green: 0.08, blue: 0.10)
                                : Color.primary.opacity(0.75)
                        )

                    if badgeCount > 0 {
                        Text("\(min(badgeCount, 99))")
                            .font(.system(size: 8, weight: .bold).monospacedDigit())
                            .foregroundStyle(Color(red: 0.04, green: 0.07, blue: 0.09))
                            .padding(.horizontal, 3.5)
                            .padding(.vertical, 0.5)
                            .background(badgeIsAlert ? Color.orange : OrpheusTheme.emerald, in: Capsule())
                            .offset(x: 6, y: -5)
                    }
                }

                Text(section.title)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(
                        isSelected
                            ? Color(red: 0.03, green: 0.08, blue: 0.10)
                            : .secondary
                    )
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                Capsule()
                    .fill(
                        isSelected
                            ? AnyShapeStyle(OrpheusTheme.brandGradient)
                            : AnyShapeStyle(
                                isHovered ? Color.white.opacity(0.08) : Color.clear
                            )
                    )
            )
            .scaleEffect(isHovered ? 1.03 : 1.0)
            .animation(.spring(response: 0.2, dampingFraction: 0.75), value: isHovered)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(KeyEquivalent(Character("\(shortcutNumber)")), modifiers: .command)
        .onHover { hovering in
            isHovered = hovering
        }
        .help("\(section.title) (⌘\(shortcutNumber))")
    }
}
