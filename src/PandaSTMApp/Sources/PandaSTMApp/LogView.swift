import SwiftUI

struct LogView: View {
    let store: STMStore
    @State private var level: LogLevel?
    @State private var search = ""

    var body: some View {
        let counts = Dictionary(grouping: store.systemLogs, by: \.level).mapValues(\.count)
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let entries = store.systemLogs.reversed().filter { entry in
            (level == nil || entry.level == level) &&
                (query.isEmpty || entry.message.localizedStandardContains(query) ||
                    entry.category.localizedStandardContains(query))
        }

        VStack(spacing: 12) {
            CleanCard(padding: 12) {
                HStack(spacing: 10) {
                    HStack(spacing: 4) {
                        filterPill(nil, count: store.systemLogs.count)
                        ForEach(LogLevel.allCases) { level in
                            filterPill(level, count: counts[level, default: 0])
                        }
                    }

                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(AppTheme.textMuted)
                        TextField("搜索消息或类别", text: $search)
                            .textFieldStyle(.plain)
                            .foregroundStyle(AppTheme.textPrimary)
                    }
                    .font(.system(size: 12))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(AppTheme.well, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(AppTheme.border))

                    PillActionButton(
                        title: "清空", systemImage: "trash", style: .subtle,
                        isDisabled: store.systemLogs.isEmpty, action: store.clearSystemLogs
                    )
                    PillActionButton(
                        title: "导出", systemImage: "square.and.arrow.up", style: .subtle,
                        isDisabled: store.systemLogs.isEmpty, action: store.exportSystemLogs
                    )
                }
            }

            CleanCard(padding: 12) {
                if entries.isEmpty {
                    Text(store.systemLogs.isEmpty ? "暂无日志" : "没有匹配的日志")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(AppTheme.textSecondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(entries) { entry in
                                logRow(entry)
                            }
                        }
                        .textSelection(.enabled)
                    }
                }
            }
            .frame(maxHeight: .infinity)
        }
        .padding(.horizontal, 28)
        .padding(.top, 6)
        .padding(.bottom, 24)
    }

    private func filterPill(_ filter: LogLevel?, count: Int) -> some View {
        let selected = level == filter
        return Button {
            level = filter
        } label: {
            HStack(spacing: 6) {
                Text(filter?.rawValue ?? "全部")
                Text("\(count)")
                    .monospacedDigit()
                    .foregroundStyle(AppTheme.textSecondary)
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(selected ? AppTheme.accent : AppTheme.textPrimary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(selected ? AppTheme.accentSoft : AppTheme.surfaceElevated, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func logRow(_ entry: SystemLogEntry) -> some View {
        let color = badgeColor(entry.level)
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("[\(entry.clockTime)]")
                .foregroundStyle(AppTheme.textSecondary)
            Text(entry.level.rawValue)
                .fontWeight(.semibold)
                .foregroundStyle(color)
                .frame(width: 52)
                .padding(.vertical, 3)
                .background(color.opacity(0.13), in: Capsule())
            Text(entry.category)
                .foregroundStyle(AppTheme.textSecondary)
                .frame(minWidth: 76, alignment: .leading)
            Text(entry.message)
                .foregroundStyle(AppTheme.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 12, design: .monospaced))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .overlay(alignment: .bottom) {
            Rectangle().fill(AppTheme.border).frame(height: 1)
        }
    }

    private func badgeColor(_ level: LogLevel) -> Color {
        switch level {
        case .info: return AppTheme.accent
        case .debug: return AppTheme.textSecondary
        case .error: return AppTheme.danger
        }
    }
}
