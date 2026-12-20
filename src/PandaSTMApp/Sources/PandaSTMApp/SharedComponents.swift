import SwiftUI

// MARK: - ClickClack-Inspired Black / White / Blue Design Tokens

enum AppTheme {
    static let canvas = Color(red: 0.055, green: 0.059, blue: 0.071)           // #0E0F12
    static let surface = Color(red: 0.094, green: 0.102, blue: 0.122)          // #181A1F
    static let surfaceElevated = Color(red: 0.133, green: 0.145, blue: 0.173)  // #22252C
    static let well = Color(red: 0.071, green: 0.078, blue: 0.094)             // #121418
    static let border = Color.white.opacity(0.08)
    static let borderStrong = Color.white.opacity(0.14)
    static let textPrimary = Color.white.opacity(0.94)
    static let textSecondary = Color.white.opacity(0.48)
    static let textMuted = Color.white.opacity(0.32)
    static let accent = Color(red: 0.039, green: 0.518, blue: 1.0)             // #0A84FF
    static let accentSoft = Color(red: 0.039, green: 0.518, blue: 1.0).opacity(0.16)
    static let danger = Color(red: 0.94, green: 0.27, blue: 0.27)
}

// MARK: - Floating Surface Card

struct CleanCard<Content: View>: View {
    let title: String?
    let trailing: AnyView?
    let padding: CGFloat
    @ViewBuilder let content: () -> Content

    init(
        title: String? = nil,
        padding: CGFloat = 18,
        @ViewBuilder content: @escaping () -> Content,
        @ViewBuilder trailing: () -> some View = { EmptyView() }
    ) {
        self.title = title
        self.padding = padding
        self.content = content
        self.trailing = AnyView(trailing())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let title {
                HStack(alignment: .center, spacing: 10) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(AppTheme.textPrimary)
                    Spacer()
                    if let trailing {
                        trailing
                    }
                }
            }
            content()
        }
        .padding(padding)
        .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(AppTheme.border, lineWidth: 1)
        )
    }
}

// MARK: - ClickClack-Style Pill Segmented Control

struct PillSegmentBar<Item: Identifiable & Hashable>: View {
    let items: [Item]
    @Binding var selection: Item
    let title: (Item) -> String

    var body: some View {
        HStack(spacing: 4) {
            ForEach(items) { item in
                let isSelected = item == selection
                Button {
                    withAnimation(.snappy(duration: 0.18)) {
                        selection = item
                    }
                } label: {
                    Text(title(item))
                        .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? AppTheme.accent : AppTheme.textSecondary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 7)
                        .background(
                            Capsule()
                                .fill(isSelected ? AppTheme.accentSoft : Color.clear)
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(AppTheme.surface, in: Capsule())
        .overlay(Capsule().strokeBorder(AppTheme.border, lineWidth: 1))
    }
}

// MARK: - KPI Tile (ClickClack 4-Up Style)

struct KPITile: View {
    let label: String
    let value: String
    var detail: String? = nil
    var highlighted: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(AppTheme.textSecondary)
            Text(value)
                .font(.system(size: 22, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(highlighted ? AppTheme.accent : AppTheme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            if let detail {
                Text(detail)
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(AppTheme.textMuted)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(AppTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(highlighted ? AppTheme.accent.opacity(0.45) : AppTheme.border, lineWidth: 1)
        )
    }
}

// MARK: - Minimal Status Pill (White / Black / Blue Only)

struct CleanBadge: View {
    enum Tone {
        case accent, neutral, fault

        var fg: Color {
            switch self {
            case .accent: return AppTheme.accent
            case .neutral: return AppTheme.textSecondary
            case .fault: return AppTheme.danger
            }
        }

        var bg: Color {
            switch self {
            case .accent: return AppTheme.accentSoft
            case .neutral: return Color.white.opacity(0.06)
            case .fault: return AppTheme.danger.opacity(0.16)
            }
        }
    }

    let text: String
    let tone: Tone

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(tone.fg)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(tone.bg, in: Capsule())
    }
}

// MARK: - Clean Dark Numeric Field

struct DarkField<V>: View {
    let label: String
    @Binding var value: V
    let format: FloatingPointFormatStyle<Double>?
    let isInt: Bool

    init(label: String, intValue: Binding<Int>) where V == Int {
        self.label = label
        self._value = intValue
        self.format = nil
        self.isInt = true
    }

    init(label: String, doubleValue: Binding<Double>) where V == Double {
        self.label = label
        self._value = doubleValue
        self.format = .number
        self.isInt = false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(AppTheme.textSecondary)
            if isInt, let intBinding = Binding<Int>(get: { value as! Int }, set: { value = $0 as! V }) as Binding<Int>? {
                TextField("", value: intBinding, format: .number)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13, weight: .medium).monospacedDigit())
                    .foregroundStyle(AppTheme.textPrimary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(AppTheme.well, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(AppTheme.border, lineWidth: 1))
            } else if let dblBinding = Binding<Double>(get: { value as! Double }, set: { value = $0 as! V }) as Binding<Double>? {
                TextField("", value: dblBinding, format: .number)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13, weight: .medium).monospacedDigit())
                    .foregroundStyle(AppTheme.textPrimary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(AppTheme.well, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(AppTheme.border, lineWidth: 1))
            }
        }
    }
}

// MARK: - Clean Pill Action Button

struct PillActionButton: View {
    enum Style { case primary, secondary, subtle, danger }

    let title: String
    var systemImage: String? = nil
    var style: Style = .primary
    var isDisabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 12, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
            }
            .foregroundStyle(fgColor)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(maxWidth: style == .subtle ? nil : .infinity)
            .background(bgColor, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 1)
            )
            .opacity(isDisabled ? 0.38 : 1.0)
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
    }

    private var fgColor: Color {
        switch style {
        case .primary: return .white
        case .secondary: return AppTheme.accent
        case .subtle: return AppTheme.textPrimary
        case .danger: return .white
        }
    }

    private var bgColor: Color {
        switch style {
        case .primary: return AppTheme.accent
        case .secondary: return AppTheme.accentSoft
        case .subtle: return AppTheme.surfaceElevated
        case .danger: return AppTheme.danger
        }
    }

    private var borderColor: Color {
        switch style {
        case .primary, .danger: return .clear
        case .secondary: return AppTheme.accent.opacity(0.32)
        case .subtle: return AppTheme.border
        }
    }
}

// MARK: - Key-Value Row

struct KeyValueRow: View {
    let label: String
    let value: String
    var accent: Bool = false

    var body: some View {
        HStack {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(AppTheme.textSecondary)
            Spacer()
            Text(value)
                .font(.system(size: 13, weight: .medium).monospacedDigit())
                .foregroundStyle(accent ? AppTheme.accent : AppTheme.textPrimary)
        }
    }
}

struct ReadinessHint: View {
    let store: STMStore

    var body: some View {
        if store.connectionState.isConnected && !store.isSystemReady {
            Text(message)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(AppTheme.accent)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(message)
        }
    }

    private var message: String {
        switch store.readiness {
        case .locked: return "点击右上角 START 完成自检后解锁"
        case .testing: return "启动自检中…"
        case .failed(let reason): return "启动自检未通过 · \(reason)"
        case .ready: return ""
        }
    }
}
