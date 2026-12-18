import AppKit
import SwiftUI

struct ContentView: View {
    @Bindable var store: AppStore
    @State private var section: SidebarSection = .library
    @State private var showingQuickActions = false
    @State private var isFabHovered = false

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
                integratedTopHeader

                if let err = store.errorMessage {
                    errorBanner(err)
                } else if let notice = store.player.playerNotice {
                    noticeBanner(notice)
                }

                Group {
                    if store.player.showingNowPlaying && store.player.currentTrack != nil {
                        NowPlayingView(player: store.player, store: store)
                            .transition(.opacity)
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
            .ignoresSafeArea(.container, edges: .top)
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
                .padding(.horizontal, 24)
                .padding(.bottom, 14)
                .padding(.top, 4)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            let bottomOffset: CGFloat = (store.player.currentTrack != nil ? 82 : 16)
                + (store.activeProgress != nil ? 58 : 0)
            orpheusFloatingButton
                .padding(.trailing, 20)
                .padding(.bottom, bottomOffset)
                .animation(.snappy(duration: 0.18), value: bottomOffset)
        }
        .onChange(of: section) {
            showingQuickActions = false
            if section != .library && section != .blends {
                store.quickActions = []
            }
        }
    }

    private var integratedTopHeader: some View {
        HStack(spacing: 12) {
            Text("Orpheus")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize()
                .padding(.leading, 82)

            Spacer(minLength: 12)

            HStack(spacing: 4) {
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
            }

            Spacer(minLength: 12)

            HStack(spacing: 8) {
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
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .background(Color.white.opacity(0.06), in: Circle())
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.09), lineWidth: 0.75))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Settings (⌘,)")
            }
            .padding(.trailing, 18)
        }
        .frame(height: 46)
        .background(OrpheusTheme.obsidian.opacity(0.45))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.white.opacity(0.07))
                .frame(height: 1)
        }
    }

    private var orpheusFloatingButton: some View {
        Button {
            showingQuickActions.toggle()
        } label: {
            ZStack {
                Circle()
                    .fill(.ultraThinMaterial)
                Circle()
                    .fill(OrpheusTheme.obsidian.opacity(0.65))
                if let url = Bundle.main.url(forResource: "logo", withExtension: "png"),
                   let img = NSImage(contentsOf: url) {
                    Image(nsImage: img)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 28, height: 28)
                } else {
                    Image(systemName: "music.quarternote.3")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(OrpheusTheme.brandGradient)
                }
            }
            .frame(width: 46, height: 46)
            .overlay(
                Circle()
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                OrpheusTheme.emerald.opacity(showingQuickActions || isFabHovered ? 0.65 : 0.35),
                                OrpheusTheme.cyan.opacity(showingQuickActions || isFabHovered ? 0.65 : 0.35),
                                Color.white.opacity(0.10),
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1.0
                    )
            )
            .shadow(color: OrpheusTheme.cyan.opacity(isFabHovered ? 0.28 : 0.14), radius: 14, y: 4)
            .scaleEffect(isFabHovered ? 1.06 : 1.0)
            .animation(.spring(response: 0.22, dampingFraction: 0.72), value: isFabHovered)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isFabHovered = hovering
        }
        .help("Orpheus Actions & Quick Menu")
        .popover(isPresented: $showingQuickActions, arrowEdge: .top) {
            quickActionsPopover
        }
    }

    private var quickActionsPopover: some View {
        let items = effectiveQuickActions
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Orpheus Actions")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if store.activeProgress != nil {
                    ProgressView().controlSize(.mini)
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 4)
            .padding(.bottom, 4)

            Divider().opacity(0.6)

            ForEach(items) { item in
                Button {
                    showingQuickActions = false
                    item.action()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: item.systemImage)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(
                                item.isAccent
                                    ? AnyShapeStyle(OrpheusTheme.brandGradient)
                                    : AnyShapeStyle(Color.primary.opacity(0.85))
                            )
                            .frame(width: 22)

                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.title)
                                .font(.callout.weight(.medium))
                                .foregroundStyle(.primary)
                            if let subtitle = item.subtitle, !subtitle.isEmpty {
                                Text(subtitle)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }

                        Spacer(minLength: 10)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(item.isAccent ? OrpheusTheme.cyan.opacity(0.10) : Color.white.opacity(0.04))
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(item.isDisabled)
                .opacity(item.isDisabled ? 0.45 : 1.0)
            }
        }
        .padding(10)
        .frame(minWidth: 250, maxWidth: 290)
    }

    private var effectiveQuickActions: [OrpheusQuickAction] {
        if !store.quickActions.isEmpty {
            return store.quickActions
        }
        let playable = store.playlists.filter { $0.downloadedCount > 0 }
        return [
            OrpheusQuickAction(
                id: "global-refresh",
                title: "Refresh Everything",
                subtitle: "Reload playlists, devices & counts (⌘R)",
                systemImage: "arrow.clockwise",
                isDisabled: store.isLoading || store.activeProgress != nil
            ) {
                Task { await store.refreshState(includeUpstream: true) }
            },
            OrpheusQuickAction(
                id: "global-shuffle",
                title: "Smart Shuffle Library",
                subtitle: playable.isEmpty ? "No downloaded tracks yet" : "\(playable.count) playlist(s)",
                systemImage: "shuffle",
                isAccent: true,
                isDisabled: playable.isEmpty
            ) {
                store.player.playPlaylists(
                    playable,
                    libraryPath: store.libraryPath,
                    shuffle: true,
                    label: "Library Mix"
                )
            },
        ]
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
                Image(systemName: section.systemImage)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(
                        isSelected
                            ? AnyShapeStyle(OrpheusTheme.brandGradient)
                            : AnyShapeStyle(Color.primary.opacity(0.75))
                    )

                Text(section.title)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .lineLimit(1)
                    .fixedSize()

                if badgeCount > 0 {
                    Text("\(min(badgeCount, 99))")
                        .font(.system(size: 9, weight: .bold).monospacedDigit())
                        .foregroundStyle(Color(red: 0.04, green: 0.07, blue: 0.09))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(badgeIsAlert ? Color.orange : OrpheusTheme.emerald, in: Capsule())
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        isSelected
                            ? Color.white.opacity(0.10)
                            : (isHovered ? Color.white.opacity(0.05) : Color.clear)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        isSelected ? OrpheusTheme.cyan.opacity(0.30) : Color.clear,
                        lineWidth: 0.75
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .keyboardShortcut(KeyEquivalent(Character("\(shortcutNumber)")), modifiers: .command)
        .onHover { hovering in
            isHovered = hovering
        }
        .help("\(section.title) (⌘\(shortcutNumber))")
    }
}
