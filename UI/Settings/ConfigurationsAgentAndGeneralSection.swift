import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 设置页：智能体、权限与通用分组

extension ConfigurationsView {
    var agentGroupContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                systemPromptSection
                navRow(tr("技能", "Skills", "スキル"), icon: "puzzlepiece.extension") { showSkillsManager = true }
                    .accessibilityIdentifier("pc.settings.skillsRow")
            }
            .padding(.horizontal, 22)
            .padding(.top, 18)
            .padding(.bottom, 40)
        }
        .scrollIndicators(.hidden)
    }

    var permissionsGroupContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                permissionsSection
            }
            .padding(.horizontal, 22)
            .padding(.top, 18)
            .padding(.bottom, 40)
        }
        .scrollIndicators(.hidden)
    }

    var generalGroupContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                languageSection
                navRow(tr("隐私政策", "Privacy Policy", "プライバシー"), icon: "hand.raised") { showPrivacyPolicy = true }
                    .accessibilityIdentifier("pc.settings.privacyRow")
                aboutRow
            }
            .padding(.horizontal, 22)
            .padding(.top, 18)
            .padding(.bottom, 40)
        }
        .scrollIndicators(.hidden)
    }

    // MARK: - 导航与关于行

    private func navRow(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .regular))
                    .foregroundStyle(SettingsStyle.secondary)
                    .frame(width: 24)
                Text(title)
                    .font(.system(size: 16, weight: .regular))
                    .foregroundStyle(SettingsStyle.ink)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(SettingsStyle.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var aboutRow: some View {
        HStack(spacing: 12) {
            Image(systemName: "info.circle")
                .font(.system(size: 16, weight: .regular))
                .foregroundStyle(SettingsStyle.secondary)
                .frame(width: 24)
            Text(tr("关于", "About", "情報"))
                .font(.system(size: 16, weight: .regular))
                .foregroundStyle(SettingsStyle.ink)
            Spacer()
            Text(appVersionString)
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(SettingsStyle.secondary)
        }
    }

    private var appVersionString: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        return b.isEmpty ? v : "\(v) (\(b))"
    }

    // MARK: - 系统提示词

    /// 系统提示词段：默认只读预览（占位符渲染成标签且限高滚动），点击编辑才进原始编辑框。
    private var systemPromptSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                sectionLabel(tr("系统提示词", "System Prompt", "システムプロンプト"))
                Spacer()
                Button(editingPrompt ? tr("完成", "Done", "完了") : tr("编辑", "Edit", "編集")) {
                    withAnimation(.easeInOut(duration: 0.18)) { editingPrompt.toggle() }
                }
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(SettingsStyle.secondary)
            }

            if editingPrompt {
                TextEditor(text: $systemPrompt)
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(SettingsStyle.ink)
                    .scrollContentBackground(.hidden)
                    .lineSpacing(5)
                    .padding(16)
                    .frame(minHeight: 300)
                    .background(SettingsStyle.selectedFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(SettingsStyle.hairline.opacity(0.62), lineWidth: 1)
                            .allowsHitTesting(false)
                    )

                HStack {
                    Spacer()
                    Button(tr("恢复默认", "Restore Default", "デフォルトに戻す")) {
                        systemPrompt = engine.defaultSystemPrompt
                    }
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(SettingsStyle.secondary)
                    .opacity(0.72)
                }
            } else {
                promptPreview
            }
        }
    }

    private var promptPreview: some View {
        ScrollView {
            Text(promptPreviewAttributed)
                .font(.system(size: 13, weight: .regular))
                .lineSpacing(4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .padding(16)
        }
        .frame(maxHeight: 300)
        .background(SettingsStyle.selectedFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(SettingsStyle.hairline.opacity(0.62), lineWidth: 1)
                .allowsHitTesting(false)
        )
    }

    private var promptPreviewAttributed: AttributedString {
        var out = AttributedString()
        let ns = systemPrompt as NSString
        var cursor = 0
        if let regex = try? NSRegularExpression(pattern: "___[A-Za-z0-9_]+?___") {
            for m in regex.matches(in: systemPrompt, range: NSRange(location: 0, length: ns.length)) {
                if m.range.location > cursor {
                    var plain = AttributedString(ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor)))
                    plain.foregroundColor = SettingsStyle.ink
                    out += plain
                }
                let token = ns.substring(with: m.range)
                let label = token.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespaces)
                var chip = AttributedString(" \(label) ")
                chip.foregroundColor = SettingsStyle.secondary
                chip.backgroundColor = SettingsStyle.controlFill
                out += chip
                cursor = m.range.location + m.range.length
            }
        }
        if cursor < ns.length {
            var tail = AttributedString(ns.substring(from: cursor))
            tail.foregroundColor = SettingsStyle.ink
            out += tail
        }
        return out
    }

    // MARK: - 语言切换

    private var languageSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            sectionLabel(tr("语言", "Language", "言語"))

            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(tr("界面语言", "Interface Language", "表示言語"))
                            .font(.system(size: 16, weight: .regular))
                            .foregroundStyle(SettingsStyle.ink)

                        Text(languageStatusLine)
                            .font(.system(size: 12, weight: .regular))
                            .foregroundStyle(SettingsStyle.tertiary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 12)
                }

                // 同步写 LanguageService 使界面立即响应，重载技能与提示词异步调度防卡顿。
                CustomSegmentedPicker(
                    selection: Binding(
                        get: { LanguageService.shared.selected },
                        set: { newValue in
                            guard newValue != LanguageService.shared.selected else { return }
                            LanguageService.shared.selected = newValue

                            Task { @MainActor in
                                engine.reloadSkills()
                                engine.loadSystemPrompt()
                                systemPrompt = engine.config.systemPrompt
                                liveDownloader.refreshState()
                            }
                        }
                    ),
                    options: AppLanguage.allCases.map { (value: $0, label: $0.displayName) }
                )
            }

            Text(L10n.Config.languageFooter)
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(SettingsStyle.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var languageStatusLine: String {
        let selected = LanguageService.shared.selected
        let resolved = LanguageService.shared.current.resolved

        switch selected {
        case .auto:
            return tr(
                "跟随系统 · 当前为 \(localizedLanguageName(resolved))",
                "Follows system · Currently \(localizedLanguageName(resolved))",
                "システムに従う · 現在は \(localizedLanguageName(resolved))"
            )
        case .zhHans:
            return tr("已选择中文", "Chinese selected", "中国語を選択中")
        case .en:
            return tr("已选择英文", "English selected", "英語を選択中")
        case .ja:
            return tr("已选择日语", "Japanese selected", "日本語を選択中")
        }
    }

    private func localizedLanguageName(_ language: AppLanguage) -> String {
        switch language {
        case .auto:
            return tr("自动", "Auto", "自動")
        case .zhHans:
            return tr("中文", "Chinese", "中国語")
        case .en:
            return tr("英文", "English", "英語")
        case .ja:
            return tr("日语", "Japanese", "日本語")
        }
    }

    // MARK: - 权限管理

    private var permissionsSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(AppPermissionKind.allCases.enumerated()), id: \.element.id) { index, kind in
                permissionRow(for: kind)

                if index < AppPermissionKind.allCases.count - 1 {
                    Rectangle()
                        .fill(SettingsStyle.hairline)
                        .frame(height: 1)
                        .padding(.vertical, 16)
                }
            }
        }
    }

    private func permissionRow(for kind: AppPermissionKind) -> some View {
        let status = permissionStatuses[kind] ?? .notDetermined

        return HStack(alignment: .center, spacing: 12) {
            Image(systemName: kind.icon)
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(SettingsStyle.secondary)
                .opacity(0.76)
                .frame(width: 24, height: 24)

            sectionLabel(permissionTitle(kind), compact: true)

            Spacer(minLength: 10)

            permissionAction(for: kind, status: status)

            Text(permissionStatusLabel(status))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(status.isGranted ? SettingsStyle.ink : SettingsStyle.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    SettingsStyle.controlFill,
                    in: Capsule()
                )
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func permissionAction(for kind: AppPermissionKind, status: AppPermissionStatus) -> some View {
        switch status {
        case .notDetermined:
            Button(requestingPermission == kind ? tr("请求中", "Requesting", "リクエスト中") : tr("请求", "Request", "リクエスト")) {
                requestPermission(kind)
            }
            .disabled(requestingPermission != nil)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(SettingsStyle.ink)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(SettingsStyle.selectedFill, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(SettingsStyle.hairline, lineWidth: 1)
                    .allowsHitTesting(false)
            )
        case .denied, .restricted:
            Button(tr("设置", "Settings", "設定")) {
                openAppSettings()
            }
            .font(.system(size: 12, weight: .regular))
            .foregroundStyle(SettingsStyle.secondary)
            .opacity(0.76)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
        case .granted:
            EmptyView()
        }
    }

    private func permissionTitle(_ kind: AppPermissionKind) -> String {
        switch kind {
        case .microphone:
            return tr("麦克风", "Microphone", "マイク")
        case .camera:
            return tr("摄像头", "Camera", "カメラ")
        case .calendar:
            return tr("日历写入", "Calendar Write", "カレンダー書き込み")
        case .calendarRead:
            return tr("日历读取", "Calendar Read", "カレンダー読み取り")
        case .reminders:
            return tr("提醒事项", "Reminders", "リマインダー")
        case .contacts:
            return tr("通讯录", "Contacts", "連絡先")
        case .health:
            return tr("健康数据", "Health Data", "ヘルスデータ")
        }
    }

    private func permissionStatusLabel(_ status: AppPermissionStatus) -> String {
        switch status {
        case .notDetermined:
            return tr("未请求", "Not Requested", "未リクエスト")
        case .denied:
            return tr("已拒绝", "Denied", "拒否済み")
        case .restricted:
            return tr("受限制", "Restricted", "制限あり")
        case .granted:
            return tr("已授权", "Granted", "許可済み")
        }
    }

    func refreshPermissionStatuses() {
        permissionStatuses = engine.permissionStatuses()
    }

    private func requestPermission(_ kind: AppPermissionKind) {
        requestingPermission = kind
        Task {
            _ = await engine.requestPermission(kind)
            await MainActor.run {
                refreshPermissionStatuses()
                requestingPermission = nil
            }
        }
    }

    private func openAppSettings() {
        #if canImport(UIKit)
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        openURL(url)
        #endif
    }
}

// MARK: - 隐私政策视图

struct PrivacyPolicyView: View {
    @Environment(\.dismiss) private var dismiss

    private var sections: [(title: String, body: String)] {
        [
            (
                tr("本地优先", "Local-first", "ローカル優先"),
                tr(
                    "PhoneClaw 的聊天、图片理解、语音和工具执行默认在设备本地处理。聊天内容、图片和个人数据不会上传到 PhoneClaw 服务器。",
                    "PhoneClaw processes chat, image understanding, voice, and tool execution locally by default. Chat content, images, and personal data are not uploaded to PhoneClaw servers.",
                    "PhoneClaw のチャット、画像理解、音声、ツール実行は既定で端末内で処理されます。チャット内容・画像・個人データが PhoneClaw のサーバーにアップロードされることはありません。"
                )
            ),
            (
                tr("权限", "Permissions", "権限"),
                tr(
                    "麦克风、摄像头、日历、提醒事项、通讯录和健康数据只会在你启用相关功能时访问。健康数据只读使用, 用于本地生成摘要和建议。",
                    "Microphone, camera, calendar, reminders, contacts, and Health data are accessed only when you enable related features. Health data is read-only and used locally for summaries and insights.",
                    "マイク、カメラ、カレンダー、リマインダー、連絡先、ヘルスデータは、関連する機能を有効にしたときのみアクセスされます。ヘルスデータは読み取り専用で、要約や提案をローカルで生成するために使われます。"
                )
            ),
            (
                tr("模型下载", "Model Downloads", "モデルのダウンロード"),
                tr(
                    "你选择下载模型时, App 会连接模型源获取模型文件。下载的是模型数据, 不是可执行代码。模型文件保存在本机。",
                    "When you choose to download a model, the app connects to model sources to fetch model files. These downloads are model data, not executable code, and are stored on device.",
                    "モデルをダウンロードすると、アプリはモデルソースに接続してモデルファイルを取得します。ダウンロードされるのは実行可能なコードではなくモデルデータで、端末内に保存されます。"
                )
            ),
            (
                tr("跟踪", "Tracking", "トラッキング"),
                tr(
                    "PhoneClaw 不使用 App Tracking Transparency 跟踪你, 不将数据用于跨 App 或网站追踪。",
                    "PhoneClaw does not use App Tracking Transparency tracking and does not use your data to track you across apps or websites.",
                    "PhoneClaw は App Tracking Transparency によるトラッキングを使用せず、アプリやサイトをまたいであなたを追跡するためにデータを利用することはありません。"
                )
            )
        ]
    }

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()

            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    Button {
                        dismiss()
                    } label: {
                        ZStack {
                            Circle()
                                .fill(SettingsStyle.controlFill)
                                .frame(
                                    width: UIScale.topStatusChipDiameter,
                                    height: UIScale.topStatusChipDiameter
                                )
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(SettingsStyle.secondary)
                                .opacity(0.58)
                        }
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Text(tr("隐私", "Privacy", "プライバシー"))
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(SettingsStyle.muted)

                    Spacer()

                    Color.clear
                        .frame(
                            width: UIScale.topStatusChipDiameter,
                            height: UIScale.topStatusChipDiameter
                        )
                }
                .padding(.horizontal, Theme.inputPadH)
                .padding(.vertical, 10)

                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        Text(tr("隐私政策", "Privacy Policy", "プライバシーポリシー"))
                            .font(.system(size: 28, weight: .semibold))
                            .foregroundStyle(SettingsStyle.ink)
                            .padding(.top, 30)

                        Text(tr(
                            "这份说明概述 PhoneClaw 如何在设备本地处理数据, 以及何时访问系统权限。",
                            "This summary explains how PhoneClaw handles data locally on device and when it accesses system permissions.",
                            "この説明では、PhoneClaw が端末内でデータをどのように処理し、いつシステム権限にアクセスするかを概説します。"
                        ))
                        .font(.system(size: 14, weight: .regular))
                        .foregroundStyle(SettingsStyle.secondary)
                        .lineSpacing(5)

                        ForEach(sections, id: \.title) { section in
                            VStack(alignment: .leading, spacing: 8) {
                                Text(section.title)
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(SettingsStyle.ink)
                                Text(section.body)
                                    .font(.system(size: 15, weight: .regular))
                                    .foregroundStyle(SettingsStyle.secondary)
                                    .lineSpacing(5)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(18)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                SettingsStyle.controlFill,
                                in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                            )
                        }
                    }
                    .padding(.horizontal, 34)
                    .padding(.bottom, 36)
                }
                .scrollIndicators(.hidden)
            }
        }
    }
}
