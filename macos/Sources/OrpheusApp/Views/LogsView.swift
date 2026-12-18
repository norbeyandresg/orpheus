import SwiftUI

struct LogsView: View {
    @Bindable var store: AppStore
    @State private var warningsOnly = false
    @State private var searchText = ""

    private var visibleLogs: [LogEntry] {
        let base = warningsOnly
            ? store.logs.filter { $0.level == "WARNING" || $0.level == "ERROR" }
            : store.logs
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return base.reversed() }
        return base.filter { $0.message.lowercased().contains(q) }.reversed()
    }

    var body: some View {
        VStack(spacing: 0) {
            OrpheusPageHeader(
                "Activity",
                subtitle: "\(store.logs.count) log entry(s)",
                actions: {
                    OrpheusSearchField(text: $searchText, prompt: "Filter logs")

                    Toggle("Warnings & Errors", isOn: $warningsOnly)
                        .toggleStyle(.checkbox)
                        .font(.callout)
                        .help("Show only warnings and errors")

                    OrpheusHeaderIconButton(
                        systemImage: "trash",
                        helpText: "Clear activity log",
                        isDisabled: store.logs.isEmpty
                    ) {
                        store.logs.removeAll()
                    }
                }
            )

            if visibleLogs.isEmpty {
                Spacer()
                ContentUnavailableView(
                    "No Activity Logs",
                    systemImage: "text.alignleft",
                    description: Text("Syncs, ListenBrainz lookups, and device transfers will log here.")
                )
                Spacer()
            } else {
                List(visibleLogs) { entry in
                    HStack(alignment: .top, spacing: 10) {
                        Text(entry.timestamp, style: .time)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 68, alignment: .leading)
                        Text(entry.level)
                            .font(.caption2.monospaced().weight(.semibold))
                            .foregroundStyle(color(for: entry.level))
                            .frame(width: 58, alignment: .leading)
                        Text(entry.message)
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 2)
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
            }
        }
    }

    private func color(for level: String) -> Color {
        switch level {
        case "ERROR": .red
        case "WARNING": .orange
        default: .secondary
        }
    }
}
