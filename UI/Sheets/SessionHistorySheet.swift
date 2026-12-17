import SwiftUI

// MARK: - 会话历史弹层

struct SessionHistorySheet: View {
    @Environment(\.dismiss) private var dismiss

    var engine: AgentEngine
    var onOpenSettings: (() -> Void)? = nil
    @State private var showSettings = false

    private var dateFormatter: RelativeDateTimeFormatter {
        SessionRelativeDateFormatterCache.shared.formatter()
    }

    var body: some View {
        ZStack(alignment: .top) {
            Theme.bg.ignoresSafeArea()

            VStack(spacing: 0) {
                historyTopBar

                Group {
                    if sessions.isEmpty {
                        emptyState
                    } else {
                        historyList
                    }
                }
                .padding(.top, 46)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .fullScreenCover(isPresented: $showSettings) {
            ConfigurationsView(engine: engine)
        }
    }

    private var sessions: [ChatSessionSummary] {
        engine.sessionStore.sessionSummaries
    }

    private var historyTopBar: some View {
        HStack(spacing: 0) {
            Button {
                dismiss()
            } label: {
                ZStack {
                    Circle()
                        .fill(Theme.bgHover.opacity(UIScale.topStatusChipBgOpacity))
                        .frame(
                            width: UIScale.topStatusChipDiameter,
                            height: UIScale.topStatusChipDiameter
                        )
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(Theme.textSecondary)
                        .opacity(0.58)
                }
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("pc.history.close")

            Spacer()

            Text(tr("历史记录", "History", "履歴"))
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Theme.textSecondary)
                .opacity(0.72)
                .accessibilityIdentifier("pc.history.title")

            Spacer()

            Button {
                if let onOpenSettings {
                    dismiss()
                    onOpenSettings()
                } else {
                    showSettings = true
                }
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: UIScale.gearIconSize, weight: .regular))
                    .foregroundStyle(Theme.textSecondary)
                    .opacity(UIScale.gearIconOpacity)
                    .frame(
                        width: UIScale.topStatusChipDiameter,
                        height: UIScale.topStatusChipDiameter
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(tr("设置", "Settings", "設定")))
            .accessibilityIdentifier("pc.history.settings")
        }
        .padding(.horizontal, Theme.inputPadH)
        .padding(.vertical, 10)
    }

    private var historyList: some View {
        List {
            ForEach(Array(sessions.enumerated()), id: \.element.id) { index, session in
                VStack(spacing: 0) {
                    sessionRow(session, index: index)

                    if index < sessions.count - 1 {
                        Rectangle()
                            .fill(Theme.borderSubtle)
                            .frame(height: 1)
                            .opacity(0.9)
                            .padding(.vertical, 18)
                    }
                }
                .listRowInsets(EdgeInsets(top: 0, leading: 34, bottom: 0, trailing: 34))
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive) {
                        engine.deleteSession(id: session.id)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .accessibilityLabel(Text(tr("删除", "Delete", "削除")))
                    .tint(Theme.accentMuted)
                }
                .contextMenu {
                    Button(role: .destructive) {
                        engine.deleteSession(id: session.id)
                    } label: {
                        Label(tr("删除", "Delete", "削除"), systemImage: "trash")
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Theme.bg)
        .scrollIndicators(.hidden)
        .environment(\.defaultMinListRowHeight, 0)
    }

    private func sessionRow(_ session: ChatSessionSummary, index: Int) -> some View {
        Button {
            engine.loadSession(id: session.id)
            dismiss()
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(session.title)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)

                    if session.id == engine.sessionStore.currentSessionID {
                        Circle()
                            .fill(Theme.accentMuted)
                            .frame(width: 5, height: 5)
                            .opacity(0.72)
                    }

                    Spacer(minLength: 0)
                }

                Text(session.preview)
                    .font(.system(size: 14, weight: .regular))
                    .lineSpacing(3)
                    .foregroundStyle(Theme.textSecondary)
                    .opacity(0.9)
                    .lineLimit(2)

                Text(dateFormatter.localizedString(for: session.updatedAt, relativeTo: Date()))
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(Theme.textTertiary)
                    .padding(.top, 2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 2)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("pc.history.row.\(index)")
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(tr("暂无历史", "No History", "履歴なし"))
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)

            Button {
                engine.startNewSession()
                dismiss()
            } label: {
                Text(tr("新会话", "New Chat", "新しいチャット"))
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Theme.accentMuted)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("pc.history.emptyNewChat")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 34)
    }
}
