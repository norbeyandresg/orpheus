import SwiftUI

enum OrpheusTheme {
    static let obsidian = Color(red: 0.043, green: 0.063, blue: 0.086)   // #0B1016
    static let midnight = Color(red: 0.086, green: 0.125, blue: 0.169)   // #16202B
    static let emerald = Color(red: 0.290, green: 0.871, blue: 0.502)    // #4ADE80
    static let cyan = Color(red: 0.133, green: 0.827, blue: 0.933)       // #22D3EE

    static let brandGradient = LinearGradient(
        colors: [emerald, cyan],
        startPoint: .leading,
        endPoint: .trailing
    )

    static let brandDiagonal = LinearGradient(
        colors: [emerald, cyan],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    static var canvasBackground: some View {
        ZStack {
            LinearGradient(
                colors: [obsidian, midnight],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            RadialGradient(
                colors: [cyan.opacity(0.08), .clear],
                center: .topTrailing,
                startRadius: 20,
                endRadius: 520
            )
            RadialGradient(
                colors: [emerald.opacity(0.06), .clear],
                center: .bottomLeading,
                startRadius: 20,
                endRadius: 480
            )
        }
    }

    static let cardFill = Color.white.opacity(0.045)
    static let cardBorder = Color.white.opacity(0.10)
}

struct OrpheusPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.semibold))
            .foregroundStyle(Color(red: 0.03, green: 0.08, blue: 0.10))
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(
                OrpheusTheme.brandGradient
                    .opacity(isEnabled ? (configuration.isPressed ? 0.82 : 1.0) : 0.35),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .shadow(color: OrpheusTheme.cyan.opacity(isEnabled ? 0.25 : 0), radius: 8, y: 2)
    }
}

struct OrpheusPageHeader<Leading: View, Actions: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder var leading: () -> Leading
    @ViewBuilder var actions: () -> Actions

    init(
        _ title: String,
        subtitle: String? = nil,
        @ViewBuilder leading: @escaping () -> Leading = { EmptyView() },
        @ViewBuilder actions: @escaping () -> Actions = { EmptyView() }
    ) {
        self.title = title
        self.subtitle = subtitle
        self.leading = leading
        self.actions = actions
    }

    var body: some View {
        HStack(spacing: 12) {
            leading()

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 12)

            HStack(spacing: 8) {
                actions()
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 10)
        .padding(.bottom, 10)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.white.opacity(0.07))
                .frame(height: 1)
        }
    }
}

struct OrpheusHeaderIconButton: View {
    let systemImage: String
    let helpText: String
    var isDisabled: Bool = false
    var isAccent: Bool = false
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(
                    isAccent
                        ? AnyShapeStyle(OrpheusTheme.brandGradient)
                        : AnyShapeStyle(isHovered ? Color.primary : Color.secondary)
                )
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.white.opacity(isHovered && !isDisabled ? 0.11 : 0.05))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(
                            isAccent ? OrpheusTheme.cyan.opacity(0.35) : Color.white.opacity(0.09),
                            lineWidth: 0.75
                        )
                )
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.45 : 1.0)
        .onHover { hovering in
            isHovered = hovering
        }
        .help(helpText)
    }
}

struct OrpheusSearchField: View {
    @Binding var text: String
    let prompt: String
    var width: CGFloat? = 210
    var maxWidth: CGFloat? = nil

    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isFocused ? OrpheusTheme.cyan : .secondary)

            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .font(.callout)
                .focused($isFocused)

            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear search")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(width: width)
        .frame(maxWidth: maxWidth)
        .background(
            Capsule()
                .fill(Color.white.opacity(isFocused ? 0.08 : 0.05))
        )
        .overlay(
            Capsule()
                .strokeBorder(
                    isFocused
                        ? AnyShapeStyle(OrpheusTheme.brandGradient.opacity(0.75))
                        : AnyShapeStyle(Color.white.opacity(0.10)),
                    lineWidth: isFocused ? 1.1 : 0.75
                )
        )
    }
}
