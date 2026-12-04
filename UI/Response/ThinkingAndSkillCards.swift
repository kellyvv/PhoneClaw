import SwiftUI
import Foundation

// MARK: - 思考卡片

struct ThinkingCardView: View {
    let text: String
    let isExpanded: Bool
    let onToggle: () -> Void

    private var lineCount: Int {
        max(1, text.components(separatedBy: .newlines).count)
    }

    private var previewText: String {
        let compact = text
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !compact.isEmpty else { return tr("已捕获思考内容", "Captured thinking content", "思考内容を取得しました") }
        return String(compact.prefix(72)) + (compact.count > 72 ? "…" : "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text("T")
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 26, height: 26)
                    .background(Theme.accentSubtle, in: RoundedRectangle(cornerRadius: 7))

                VStack(alignment: .leading, spacing: 2) {
                    Text(tr("思考", "Think", "思考"))
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(Theme.textPrimary)
                    if !isExpanded {
                        Text(previewText)
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.textTertiary)
                            .lineLimit(1)
                    }
                }

                Spacer()

                Text(tr("\(lineCount) 行", "\(lineCount) lines", "\(lineCount) 行"))
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(Theme.textTertiary)

                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.textTertiary)
                    .rotationEffect(.degrees(isExpanded ? -180 : 0))
                    .animation(.easeInOut(duration: 0.25), value: isExpanded)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
            .onTapGesture { onToggle() }

            if isExpanded {
                Rectangle().fill(Theme.borderSubtle).frame(height: 1)

                Text(text)
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.textSecondary)
                    .textSelection(.enabled)
                    .lineSpacing(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
            }
        }
        .background(Theme.bgElevated, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.border, lineWidth: 1))
    }
}

// MARK: - 技能卡片

struct SkillCardView: View {
    let card: SkillCard
    let isExpanded: Bool
    let onToggle: () -> Void

    private var isSkillDone: Bool { card.skillStatus == "done" }

    private var toolKey: String {
        (card.toolName ?? "").lowercased()
    }

    private func toolNameContains(_ fragments: String...) -> Bool {
        fragments.contains { toolKey.contains($0) }
    }

    private enum SkillKind {
        case calendar
        case reminders
        case contacts
        case health
        case clipboard
        case translate
        case generic
    }

    private var skillKind: SkillKind {
        let key = "\(card.skillName) \(card.toolName ?? "")".lowercased()
        if key.contains("health") || key.contains("健康") || key.contains("步数") {
            return .health
        }
        if key.contains("calendar") || key.contains("日历") || key.contains("日程") {
            return .calendar
        }
        if key.contains("reminder") || key.contains("提醒") || key.contains("待办") {
            return .reminders
        }
        if key.contains("contact") || key.contains("通讯录") || key.contains("联系人") {
            return .contacts
        }
        if key.contains("clipboard") || key.contains("剪贴板") {
            return .clipboard
        }
        if key.contains("translate") || key.contains("翻译") {
            return .translate
        }
        return .generic
    }

    private var iconName: String {
        if toolNameContains("contacts-search") {
            return "magnifyingglass"
        }
        if toolNameContains("contacts-upsert") {
            return "person.badge.plus"
        }
        if toolNameContains("contacts-delete") {
            return "trash"
        }
        if toolNameContains("health-report") {
            return "doc.text.magnifyingglass"
        }
        if toolNameContains("health-sleep") {
            return "moon"
        }
        if toolNameContains("health-workout") {
            return "figure.run"
        }
        if toolNameContains("health-weight") {
            return "scalemass"
        }
        if toolNameContains("health-active-energy") {
            return "flame"
        }
        if toolNameContains("health-heart") {
            return "heart"
        }

        switch skillKind {
        case .calendar: return "calendar"
        case .reminders: return "bell"
        case .contacts: return "person.crop.circle"
        case .health: return "figure.walk"
        case .clipboard: return "doc.on.clipboard"
        case .translate: return "character.bubble"
        case .generic: return "sparkles"
        }
    }

    private var statusTitle: String {
        if isSkillDone {
            if toolNameContains("calendar-create") {
                return tr("创建了日程", "Created Event", "予定を作成しました")
            }
            if toolNameContains("reminders-create") {
                return tr("创建了提醒", "Created Reminder", "リマインダーを作成しました")
            }
            if toolNameContains("contacts-search") {
                return tr("查找了联系人", "Searched Contacts", "連絡先を検索しました")
            }
            if toolNameContains("contacts-upsert") {
                return tr("保存了联系人", "Saved Contact", "連絡先を保存しました")
            }
            if toolNameContains("contacts-delete") {
                return tr("删除了联系人", "Deleted Contact", "連絡先を削除しました")
            }
            if toolNameContains("clipboard-write") {
                return tr("写入了剪贴板", "Updated Clipboard", "クリップボードを更新しました")
            }
            if toolNameContains("clipboard-read") {
                return tr("读取了剪贴板", "Read Clipboard", "クリップボードを読み取りました")
            }
            if toolNameContains("health-report") {
                return tr("生成了健康报告", "Generated Health Report", "ヘルスレポートを作成しました")
            }
            if toolNameContains("health-sleep") {
                return tr("读取了睡眠", "Read Sleep", "睡眠データを読み取りました")
            }
            if toolNameContains("health-workout") {
                return tr("读取了运动记录", "Read Workouts", "ワークアウトを読み取りました")
            }
            if toolNameContains("health-weight") {
                return tr("读取了体重", "Read Weight", "体重を読み取りました")
            }
            if toolNameContains("health-distance") {
                return tr("读取了距离", "Read Distance", "距離を読み取りました")
            }
            if toolNameContains("health-active-energy") {
                return tr("读取了活动消耗", "Read Active Energy", "アクティブエネルギーを読み取りました")
            }
            if toolNameContains("health-heart") {
                return tr("读取了心率", "Read Heart Rate", "心拍数を読み取りました")
            }
            if toolNameContains("health-steps") {
                return tr("读取了步数", "Read Steps", "歩数を読み取りました")
            }
            if skillKind == .translate {
                return tr("翻译完成", "Translation Ready", "翻訳が完了しました")
            }

            switch skillKind {
            case .calendar: return tr("处理了日程", "Used Calendar", "カレンダーを操作しました")
            case .reminders: return tr("处理了提醒", "Used Reminders", "リマインダーを操作しました")
            case .contacts: return tr("处理了联系人", "Used Contacts", "連絡先を操作しました")
            case .health: return tr("读取了健康数据", "Read Health Data", "ヘルスデータを読み取りました")
            case .clipboard: return tr("读取了剪贴板", "Read Clipboard", "クリップボードを読み取りました")
            case .translate: return tr("翻译完成", "Translation Ready", "翻訳が完了しました")
            case .generic: return tr("使用了\(card.skillName)", "Used \(card.skillName)", "\(card.skillName) を使用しました")
            }
        }

        if toolNameContains("calendar-create") {
            return tr("正在创建日程…", "Creating Event…", "予定を作成中…")
        }
        if toolNameContains("reminders-create") {
            return tr("正在创建提醒…", "Creating Reminder…", "リマインダーを作成中…")
        }
        if toolNameContains("contacts-search") {
            return tr("正在查找联系人…", "Searching Contacts…", "連絡先を検索中…")
        }
        if toolNameContains("contacts-upsert") {
            return tr("正在保存联系人…", "Saving Contact…", "連絡先を保存中…")
        }
        if toolNameContains("contacts-delete") {
            return tr("正在删除联系人…", "Deleting Contact…", "連絡先を削除中…")
        }
        if toolNameContains("clipboard-write") {
            return tr("正在写入剪贴板…", "Updating Clipboard…", "クリップボードを更新中…")
        }
        if toolNameContains("clipboard-read") {
            return tr("正在读取剪贴板…", "Reading Clipboard…", "クリップボードを読み取り中…")
        }
        if toolNameContains("health-report") {
            return tr("正在生成健康报告…", "Generating Health Report…", "ヘルスレポートを作成中…")
        }
        if toolNameContains("health-sleep") {
            return tr("正在读取睡眠…", "Reading Sleep…", "睡眠データを読み取り中…")
        }
        if toolNameContains("health-workout") {
            return tr("正在读取运动记录…", "Reading Workouts…", "ワークアウトを読み取り中…")
        }
        if toolNameContains("health-weight") {
            return tr("正在读取体重…", "Reading Weight…", "体重を読み取り中…")
        }
        if toolNameContains("health-distance") {
            return tr("正在读取距离…", "Reading Distance…", "距離を読み取り中…")
        }
        if toolNameContains("health-active-energy") {
            return tr("正在读取活动消耗…", "Reading Active Energy…", "アクティブエネルギーを読み取り中…")
        }
        if toolNameContains("health-heart") {
            return tr("正在读取心率…", "Reading Heart Rate…", "心拍数を読み取り中…")
        }
        if toolNameContains("health-steps") {
            return tr("正在读取步数…", "Reading Steps…", "歩数を読み取り中…")
        }

        switch skillKind {
        case .calendar: return tr("正在处理日程…", "Using Calendar…", "カレンダーを操作中…")
        case .reminders: return tr("正在处理提醒…", "Using Reminders…", "リマインダーを操作中…")
        case .contacts: return tr("正在处理联系人…", "Using Contacts…", "連絡先を操作中…")
        case .health: return tr("正在读取健康数据…", "Reading Health Data…", "ヘルスデータを読み取り中…")
        case .clipboard: return tr("正在读取剪贴板…", "Reading Clipboard…", "クリップボードを読み取り中…")
        case .translate: return tr("正在翻译…", "Translating…", "翻訳中…")
        case .generic: return tr("正在使用\(card.skillName)…", "Using \(card.skillName)…", "\(card.skillName) を使用中…")
        }
    }

    private var currentStep: Int {
        switch card.skillStatus {
        case "identified": return 0
        case "loaded":     return 1
        case let s where s?.hasPrefix("executing") == true: return 2
        case "done":       return 3
        default:           return 0
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                ZStack {
                    Image(systemName: iconName)
                        .font(.system(size: 11.5, weight: .regular))
                        .foregroundStyle(Theme.textTertiary.opacity(0.76))
                        .frame(width: 16, height: 16)
                        .opacity(isSkillDone ? 1 : 0)

                    SpinnerIcon()
                        .frame(width: 16, height: 16)
                        .opacity(isSkillDone ? 0 : 1)
                }
                .animation(.easeInOut(duration: 0.3), value: isSkillDone)

                Text(statusTitle)
                    .font(.system(size: 12.5, weight: .regular, design: .rounded))
                    .foregroundStyle(Theme.textSecondary.opacity(0.78))
                    .lineLimit(1)
                    .contentTransition(.opacity)
                    .animation(.easeInOut(duration: 0.2), value: isSkillDone)

                Text(isExpanded ? tr("收起", "Hide", "閉じる") : tr("查看", "View", "表示"))
                    .font(.system(size: 11, weight: .regular, design: .rounded))
                    .foregroundStyle(Theme.textTertiary.opacity(0.52))
                    .lineLimit(1)

                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(Theme.textTertiary.opacity(0.52))
                    .rotationEffect(.degrees(isExpanded ? -180 : 0))
                    .animation(.easeInOut(duration: 0.25), value: isExpanded)
            }
            .padding(.horizontal, isExpanded ? 12 : 0)
            .padding(.vertical, isExpanded ? 10 : 2)
            .contentShape(Rectangle())
            .onTapGesture { onToggle() }

            if isExpanded {
                Rectangle().fill(Theme.borderSubtle).frame(height: 1)

                VStack(alignment: .leading, spacing: 6) {
                    stepRow(label: tr("理解需求", "Understand request", "要望を理解"),
                            done: currentStep > 0,
                            active: currentStep == 0)
                    stepRow(label: tr("准备能力", "Prepare skill", "スキルを準備"),
                            done: currentStep > 1,
                            active: currentStep == 1)
                    stepRow(label: tr("执行能力", "Run skill", "スキルを実行"),
                            done: currentStep > 2,
                            active: currentStep == 2)
                    stepRow(label: tr("整理回复", "Compose reply", "返信をまとめる"),
                            done: isSkillDone,
                            active: false)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .animation(.easeInOut(duration: 0.2), value: currentStep)
            }
        }
        .frame(maxWidth: isExpanded ? 322 : nil, alignment: .leading)
        .background(
            isExpanded ? Theme.bgHover.opacity(0.24) : Color.clear,
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay {
            if isExpanded {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Theme.borderSubtle.opacity(0.9), lineWidth: 1)
            }
        }
    }

    private func stepRow(label: String, done: Bool, active: Bool = false) -> some View {
        HStack(spacing: 7) {
            Group {
                if done {
                    Circle()
                        .fill(Theme.accentMuted.opacity(0.58))
                        .frame(width: 5, height: 5)
                } else if active {
                    ProgressView().controlSize(.mini).tint(Theme.textTertiary)
                } else {
                    Circle()
                        .fill(Theme.textTertiary.opacity(0.24))
                        .frame(width: 5, height: 5)
                }
            }
            .frame(width: 12, height: 12)

            Text(label)
                .font(.system(size: 11.5, weight: .regular, design: .rounded))
                .foregroundStyle(done ? Theme.textSecondary.opacity(0.74) : Theme.textTertiary.opacity(0.72))
        }
    }
}

// MARK: - 思考指示器

struct ThinkingIndicator: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
            let time = context.date.timeIntervalSinceReferenceDate

            HStack(spacing: 5) {
                ForEach(0..<3, id: \.self) { index in
                    let phase = (time * 1.35 + Double(index) * 0.22)
                        .truncatingRemainder(dividingBy: 1.0)
                    let wave = (sin(phase * .pi * 2.0) + 1.0) / 2.0

                    Circle()
                        .fill(Theme.textTertiary)
                        .frame(width: 6, height: 6)
                        .opacity(0.28 + wave * 0.52)
                        .scaleEffect(0.72 + wave * 0.28)
                }
            }
            .frame(height: 20)
        }
    }
}
