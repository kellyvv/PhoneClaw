import PhoneClawCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Configurations 弹窗（iOS 版，适配 Theme 暖色系）

struct ConfigurationsView: View {
    @Bindable var engine: AgentEngine
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var selectedTab = 0  // 0=Model Settings, 1=System Prompt, 2=Permissions
    @State private var showSkillsManager = false
    @State private var showPrivacyPolicy = false
    @State private var showRemoteMac = false

    // 本地编辑状态（确认后才应用）
    @State private var selectedModelID = ModelDescriptor.defaultModel.id
    @State private var preferredBackend: String = ModelConfig.defaultPreferredBackend   // "gpu" / "cpu"
    @State private var enableSpeculativeDecoding: Bool = false
    @State private var systemPrompt: String = ""
    @State private var permissionStatuses: [AppPermissionKind: AppPermissionStatus] = [:]
    @State private var requestingPermission: AppPermissionKind?
    @State private var liveDownloader = LiveModelStore.shared
    @State private var didLoadCurrentSettings = false
    @State private var activeInfoTopic: SettingsInfoTopic?
    @State private var modelSelectionMessage: String?
    @State private var editingPrompt = false

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()

            VStack(spacing: 0) {
                settingsTopBar

                HStack(spacing: 0) {
                    // 左侧分组 rail
                    VStack(spacing: 6) {
                        railTab(tr("模型", "Model", "モデル"), tag: 0)
                        railTab(tr("智能体", "Agent", "エージェント"), tag: 1)
                        railTab(tr("权限", "Access", "権限"), tag: 2)
                        railTab(tr("通用", "General", "一般"), tag: 3)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.top, 14)
                    .frame(width: 100)

                    Rectangle()
                        .fill(SettingsStyle.hairline)
                        .frame(width: 1)
                        .frame(maxHeight: .infinity)

                    // 右侧:当前分组内容
                    Group {
                        switch selectedTab {
                        case 0: modelGroupContent
                        case 1: agentGroupContent
                        case 2: permissionsGroupContent
                        default: generalGroupContent
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if let topic = activeInfoTopic {
                InfoDisclosureOverlay(
                    title: topic.title,
                    message: topic.message
                ) {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        activeInfoTopic = nil
                    }
                }
                .transition(.opacity.combined(with: .scale(scale: 0.985)))
                .zIndex(10)
            }
        }
        .onAppear {
            guard !didLoadCurrentSettings else { return }
            didLoadCurrentSettings = true
            loadCurrentSettings()
        }
        .fullScreenCover(isPresented: $showSkillsManager) {
            SkillsManagerView(engine: engine)
        }
        .fullScreenCover(isPresented: $showPrivacyPolicy) {
            PrivacyPolicyView()
        }
        .sheet(isPresented: $showRemoteMac, onDismiss: {
            // Mac 页即时生效(选远程模型立刻 reloadModel)。关闭时把外层暂存的 selectedModelID
            // 同步成引擎当前值,否则点"确定"会用陈旧值(如启动时的 qwen)覆盖、把远程选择顶掉。
            selectedModelID = engine.config.selectedModelID
        }) {
            // 自带头(标题+✕),跟主界面 ModelSwitcherSheet 同款,不套系统 NavigationStack。
            RemoteMacSettingsView(engine: engine)
                .presentationDragIndicator(.visible)
        }
        #if canImport(UIKit)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            engine.installer.refreshInstallStates()
            liveDownloader.refreshState()
            refreshPermissionStatuses()
        }
        #endif
    }

    // MARK: - Tab 按钮

    private var settingsTopBar: some View {
        HStack(spacing: 0) {
            Button {
                if applySettings() {
                    dismiss()
                } else {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        selectedTab = 0
                    }
                }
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

            Text(tr("设置", "Settings", "設定"))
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
    }

    // MARK: - Phase2 单页分组:导航行 + 提示词段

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

    /// 系统提示词段:默认只读预览(占位符渲染成 chip、限高滚动),点「编辑」才进原始编辑框。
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

    /// 只读预览:占位符 ___X___ 渲染成高亮 chip,限高滚动,不露下划线原文。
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

    /// 把 ___DEVICE_SKILLS___ 这类运行时占位符渲染成可读高亮片段(去掉下划线原文)。
    /// 占位符标签从 token 自身派生(去 _ / 转空格),不硬编任何映射表。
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

    // MARK: - Phase2 左侧 rail + 分组内容

    private func railTab(_ title: String, tag: Int) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.18)) { selectedTab = tag }
        } label: {
            Text(title)
                .font(.system(size: 13, weight: selectedTab == tag ? .medium : .regular))
                .foregroundStyle(selectedTab == tag ? SettingsStyle.ink : SettingsStyle.tertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 11)
                .background(
                    selectedTab == tag ? SettingsStyle.controlFill : Color.clear,
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
        }
        .buttonStyle(.plain)
    }

    private var modelGroupContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                if let modelSelectionMessage {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.circle")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(SettingsStyle.danger)
                            .padding(.top, 1)
                        Text(modelSelectionMessage)
                            .font(.system(size: 12, weight: .regular))
                            .foregroundStyle(SettingsStyle.danger)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                modelSection
                remoteMacSection
                liveModelSection
                backendSection
            }
            .padding(.horizontal, 22)
            .padding(.top, 18)
            .padding(.bottom, 40)
        }
        .scrollIndicators(.hidden)
    }

    private var agentGroupContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                systemPromptSection
                navRow(tr("技能", "Skills", "スキル"), icon: "puzzlepiece.extension") { showSkillsManager = true }
            }
            .padding(.horizontal, 22)
            .padding(.top, 18)
            .padding(.bottom, 40)
        }
        .scrollIndicators(.hidden)
    }

    private var permissionsGroupContent: some View {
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

    private var generalGroupContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                languageSection
                navRow(tr("隐私政策", "Privacy Policy", "プライバシー"), icon: "hand.raised") { showPrivacyPolicy = true }
                aboutRow
            }
            .padding(.horizontal, 22)
            .padding(.top, 18)
            .padding(.bottom, 40)
        }
        .scrollIndicators(.hidden)
    }

    // MARK: - 模型

    private var selectedModel: ModelDescriptor? {
        engine.availableModels.first(where: { $0.id == selectedModelID })
    }

    private var remoteMacSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            sectionLabel(tr("Mac 远程推理", "Mac Remote", "Mac リモート推論"))
            Button { showRemoteMac = true } label: {
                HStack(spacing: 12) {
                    Image(systemName: "desktopcomputer")
                    Text(tr("连接局域网内的 Mac", "Connect to a Mac on your LAN", "同じLAN内のMacに接続"))
                    Spacer()
                    Image(systemName: "chevron.right").foregroundStyle(SettingsStyle.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private var modelSection: some View {
        // 只列本地权重模型和系统模型;远程模型归「Mac 远程推理」页。
        let localModels = engine.availableModels.filter(\.requiresLocalArtifact)
        let systemModels = engine.availableModels.filter {
            !$0.requiresLocalArtifact && !$0.id.hasPrefix("remote::")
        }
        return VStack(alignment: .leading, spacing: 16) {
            sectionLabel(tr("本地模型", "Local", "ローカル"))

            if !localModels.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(localModels.enumerated()), id: \.element.id) { index, model in
                        modelCandidateRow(model)

                        if index < localModels.count - 1 {
                            Rectangle()
                                .fill(SettingsStyle.hairline)
                                .frame(height: 1)
                                .padding(.vertical, 12)
                        }
                    }
                }
            }

            if !systemModels.isEmpty {
                sectionLabel(tr("系统模型", "System", "システム"))
                    .padding(.top, localModels.isEmpty ? 0 : 6)

                VStack(spacing: 0) {
                    ForEach(Array(systemModels.enumerated()), id: \.element.id) { index, model in
                        modelCandidateRow(model)

                        if index < systemModels.count - 1 {
                            Rectangle()
                                .fill(SettingsStyle.hairline)
                                .frame(height: 1)
                                .padding(.vertical, 12)
                        }
                    }
                }
            }
        }
    }

    private func modelCandidateRow(_ model: ModelDescriptor) -> some View {
        let state = engine.installer.installState(for: model.id)
        let isSelected = selectedModelID == model.id
        let isSelectable = modelIsSelectable(model, state: state)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 7) {
                        Text(model.displayName)
                            .font(.system(size: 16, weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelectable ? SettingsStyle.ink : SettingsStyle.secondary)
                            .lineLimit(1)

                        if let badge = modelRecommendationBadge(for: model) {
                            modelBadge(badge.text, color: badge.color)
                                .font(.system(size: 10.5, weight: .medium))
                        }
                    }

                    Text(modelInstallLabel(for: state, model: model))
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(SettingsStyle.tertiary)
                        .lineLimit(1)
                }

                Spacer(minLength: 10)

                modelStateControl(for: model, state: state)

                if isSelected && isSelectable {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(SettingsStyle.ink)
                        .frame(width: 20, height: 20)
                }
            }

            if case let .downloading(completedFiles, totalFiles, _) = state {
                downloadProgressLine(
                    modelID: model.id,
                    completedFiles: completedFiles,
                    totalFiles: totalFiles
                )
            }

            if case let .failed(message) = state {
                Text(message)
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(SettingsStyle.danger)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture {
            if isSelectable {
                selectedModelID = model.id
                modelSelectionMessage = nil
            } else if let risk = engine.modelLoadRiskMessage(for: model.id) {
                modelSelectionMessage = risk
            } else if model.requiresLocalArtifact {
                modelSelectionMessage = tr(
                    "请先下载该模型后再选择。",
                    "Download this model before selecting it.",
                    "このモデルを選択する前にダウンロードしてください。"
                )
            }
        }
    }

    private func labelWithInfo(_ title: String, topic: SettingsInfoTopic, compact: Bool = false) -> some View {
        HStack(spacing: compact ? 6 : 7) {
            sectionLabel(title, compact: compact)

            Button {
                activeInfoTopic = topic
            } label: {
                ZStack {
                    Circle()
                        .strokeBorder(SettingsStyle.tertiary.opacity(0.42), lineWidth: 0.8)
                        .frame(width: compact ? 12 : 13, height: compact ? 12 : 13)
                    Text("!")
                        .font(.system(size: compact ? 7 : 7.5, weight: .medium))
                        .foregroundStyle(SettingsStyle.tertiary.opacity(0.62))
                }
            }
            .buttonStyle(.plain)
            .opacity(0.78)
        }
    }

    private func sectionLabel(_ title: String, compact: Bool = false) -> some View {
        Text(title)
            .font(.system(size: compact ? 15 : 13, weight: compact ? .regular : .medium))
            .foregroundStyle(compact ? SettingsStyle.ink : SettingsStyle.secondary)
    }

    private func modelIsSelectable(_ model: ModelDescriptor, state: ModelInstallState) -> Bool {
        guard model.requiresLocalArtifact else {
            return true
        }

        switch state {
        case .downloaded, .bundled:
            return engine.modelCanLoad(model.id)
        default:
            return false
        }
    }

    private func modelRecommendationBadge(for model: ModelDescriptor) -> (text: String, color: Color)? {
        switch model.id {
        case FoundationModelsCatalog.systemModelID:
            return (tr("系统", "System", "システム"), SettingsStyle.secondary)
        case ModelDescriptor.gemma4E2B.id:
            return (tr("推荐", "Recommended", "おすすめ"), SettingsStyle.ink)
        case ModelDescriptor.gemma4E4B.id:
            return (tr("更强", "Stronger", "高性能"), SettingsStyle.secondary)
        case ModelDescriptor.miniCPMV4_6.id:
            return (tr("视觉增强", "Vision+", "ビジョン強化"), SettingsStyle.secondary)
        default:
            return nil
        }
    }

    private func modelRecommendationDetail(for model: ModelDescriptor) -> (zh: String, en: String)? {
        switch model.id {
        case ModelDescriptor.gemma4E2B.id:
            return (
                "日常聊天、写作、工具调用、LIVE",
                "Chat, writing, tools, LIVE"
            )
        case ModelDescriptor.gemma4E4B.id:
            return (
                "复杂任务和多工具规划",
                "Complex tasks and multi-tool planning"
            )
        case ModelDescriptor.miniCPMV4_6.id:
            return (
                "复杂图片分析和视觉增强",
                "Complex image analysis and vision assist"
            )
        default:
            return nil
        }
    }

    private func modelDownloadButtonTitle(for model: ModelDescriptor, isResumable: Bool) -> String {
        if isResumable {
            return tr("继续下载", "Resume", "再開")
        }
        if model.id == ModelDescriptor.gemma4E2B.id {
            return tr("下载推荐模型", "Download Recommended", "おすすめモデルをダウンロード")
        }
        return tr("下载", "Download", "ダウンロード")
    }

    private func modelInstallLabel(for state: ModelInstallState, model: ModelDescriptor) -> String {
        if let runtimeLabel = modelRuntimeLabel(for: model, includeBackend: true) {
            return runtimeLabel
        }

        if !model.requiresLocalArtifact {
            switch model.artifactKind {
            case .foundationModels:
                return tr("系统模型 · 无需下载", "System model · no download", "システムモデル · ダウンロード不要")
            case .remoteEndpoint:
                return tr("远程模型 · 无需下载", "Remote model · no download", "リモートモデル · ダウンロード不要")
            default:
                break
            }
        }

        let recommendationDetail = modelRecommendationDetail(for: model)

        switch state {
        case .downloaded, .bundled:
            if let risk = engine.modelLoadRiskMessage(for: model.id) {
                return tr("内存不足 · \(risk)", "Memory limited · \(risk)", "メモリ不足 · \(risk)")
            }
            if let recommendationDetail {
                return tr("已下载 · \(recommendationDetail.zh)", "Downloaded · \(recommendationDetail.en)", "ダウンロード済み · \(recommendationDetail.en)")
            }
            return tr("已下载", "Downloaded", "ダウンロード済み")
        case .notInstalled:
            let isResumable = engine.installer.hasResumableDownload(for: model.id)
            if let recommendationDetail {
                return isResumable
                    ? tr("未下载 · 可继续 · \(recommendationDetail.zh)", "Not downloaded · resumable · \(recommendationDetail.en)", "未ダウンロード · 再開可能 · \(recommendationDetail.en)")
                    : tr("未下载 · \(recommendationDetail.zh)", "Not downloaded · \(recommendationDetail.en)", "未ダウンロード · \(recommendationDetail.en)")
            }
            return isResumable
                ? tr("未下载 · 可继续", "Not downloaded · resumable", "未ダウンロード · 再開可能")
                : tr("未下载", "Not downloaded", "未ダウンロード")
        case .checkingSource:
            return tr("检查中", "Checking", "確認中")
        case .downloading:
            if let metrics = engine.installer.downloadProgress[model.id] {
                return tr("下载中 · \(downloadMetricsText(metrics))", "Downloading · \(downloadMetricsText(metrics))", "ダウンロード中 · \(downloadMetricsText(metrics))")
            }
            return tr("下载中", "Downloading", "ダウンロード中")
        case .failed:
            return tr("下载失败", "Download failed", "ダウンロード失敗")
        }
    }

    private func modelRuntimeLabel(for model: ModelDescriptor, includeBackend: Bool) -> String? {
        switch engine.coordinator.sessionState {
        case .ready(let modelID, let backend):
            guard modelID == model.id else { return nil }
            return runtimeLabel(
                zh: "已加载",
                en: "Loaded",
                backend: includeBackend ? backend : nil
            )
        case .generating(let modelID, _):
            guard modelID == model.id else { return nil }
            return runtimeLabel(
                zh: "已加载",
                en: "Loaded",
                backend: includeBackend ? engine.config.preferredBackend : nil
            )
        case .loading(let modelID, _):
            guard modelID == model.id else { return nil }
            return runtimeLabel(
                zh: "加载中",
                en: "Loading",
                backend: includeBackend ? preferredBackend : nil
            )
        case .switching(_, let target):
            guard target.modelID == model.id else { return nil }
            return runtimeLabel(
                zh: "切换中",
                en: "Switching",
                backend: includeBackend ? target.backend : nil
            )
        case .unloading(let modelID):
            guard modelID == model.id else { return nil }
            return tr("卸载中", "Unloading", "アンロード中")
        default:
            return nil
        }
    }

    private func runtimeLabel(zh: String, en: String, backend: String?) -> String {
        guard let backend, !backend.isEmpty else {
            return tr(zh, en)
        }
        let mode = backend.uppercased()
        return tr("\(zh) · \(mode)", "\(en) · \(mode)")
    }

    // MARK: - 推理

    /// 选中模型的 family。用于 gate 那些只对特定家族有意义的 UI 控件
    /// (例如 MTP 推测解码只 Gemma 4 .litertlm 才有, MiniCPM-V 没有这个概念)。
    /// 找不到 descriptor 时返回 nil, 调用方按需 fallback。
    private var currentModelFamily: ModelFamily? {
        engine.availableModels.first(where: { $0.id == selectedModelID })?.family
    }

    private var currentModelSupportsSpeculativeDecoding: Bool {
        engine.availableModels.first(where: { $0.id == selectedModelID })?.artifactKind == .litertlmFile
            && currentModelFamily == .gemma4
    }

    private var speculativeDecodingToggleBinding: Binding<Bool> {
        Binding(
            get: {
                currentModelSupportsSpeculativeDecoding ? enableSpeculativeDecoding : false
            },
            set: { newValue in
                if currentModelSupportsSpeculativeDecoding {
                    enableSpeculativeDecoding = newValue
                }
            }
        )
    }

    private var backendSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            sectionLabel(tr("推理", "Inference", "推論"))

            VStack(spacing: 0) {
                HStack(alignment: .center, spacing: 12) {
                    sectionLabel(tr("推理方式", "Inference Mode", "推論方式"), compact: true)

                    Spacer(minLength: 16)

                    CustomSegmentedPicker(
                        selection: $preferredBackend,
                        options: [
                            (value: "gpu", label: "GPU"),
                            (value: "cpu", label: "CPU"),
                        ]
                    )
                    .frame(width: 184)
                }
                .padding(.vertical, 4)

                Rectangle()
                    .fill(SettingsStyle.hairline)
                    .frame(height: 1)
                    .padding(.vertical, 16)

                HStack(alignment: .center, spacing: 12) {
                    labelWithInfo(tr("推测解码", "Speculative Decoding", "投機的デコード"), topic: .speculativeDecoding, compact: true)

                    Spacer()

                    Toggle("", isOn: speculativeDecodingToggleBinding)
                        .labelsHidden()
                        .tint(SettingsStyle.ink)
                        .disabled(!currentModelSupportsSpeculativeDecoding)
                }
                .opacity(currentModelSupportsSpeculativeDecoding ? 1 : 0.42)
                .padding(.vertical, 2)
            }
        }
    }

    // MARK: - Language

    /// Language preference picker — Auto (跟随系统) / 中文 / English / 日本語。
    /// 读写 `LanguageService.shared.selected`, 绑定是直接的 Binding 封装
    /// (比 @Bindable + @Observable 的混搭更显式, 也不需要额外 @State 镜像)。
    /// 切换立即触发 SwiftUI observation, 整个 app 视图重渲染新语言。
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

                // 同 backendSection: 用自定义 segmented control 替代 SwiftUI Picker.
                // setter 里只快速 set LanguageService 让 UI 立即重渲染拿到新文案;
                // 重活 (reload skill / 改 SYSPROMPT) 推到下个
                // runloop tick 异步跑, 防止按钮 tap 后阻塞主线程造成"按下不响应"的卡顿感。
                CustomSegmentedPicker(
                    selection: Binding(
                        get: { LanguageService.shared.selected },
                        set: { newValue in
                            guard newValue != LanguageService.shared.selected else { return }
                            // 立即生效的部分: LanguageService 写 UserDefaults + 触发 @Observable
                            // tr() 视图的重渲染. 这一步必须同步, 否则 segmented 按钮的视觉
                            // selected 状态会跟 LanguageService.current 短时间不一致。
                            LanguageService.shared.selected = newValue

                            // 重活异步跑. Locale 切换的 runtime cascade:
                            //   1. Registry bundle 层: reloadAll 重读 SKILL.en.md vs SKILL.md (磁盘 + YAML 解析, ~50-150ms)
                            //   2. Engine cache 层: reloadSkills 把 registry 的新 metadata 同步进
                            //      engine.skillEntries (UI chips 读的是这个数组)
                            //   3. SYSPROMPT.md 物理文件: 跑 locale-mismatch 迁移 (~10-30ms 磁盘 IO)
                            //   4. 本地 @State systemPrompt: TextEditor 绑的是这个, 必须手动重拉
                            //   5. Live 语音模型: active ASR/TTS 依赖当前语言, 切语言后必须刷新状态
                            Task { @MainActor in
                                _ = engine.skillRegistry.reloadAll()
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

    // MARK: - LIVE 语音模型

    private var liveModelSection: some View {
        let state = liveDownloader.installState

        return VStack(alignment: .leading, spacing: 16) {
            labelWithInfo(tr("语音", "Voice", "音声"), topic: .liveVoice)

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(tr("实时语音模型", "Live Voice Models", "リアルタイム音声モデル"))
                        .font(.system(size: 16, weight: .regular))
                        .foregroundStyle(SettingsStyle.ink)

                    Text(liveModelStatusLine(for: state))
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(SettingsStyle.tertiary)
                        .lineLimit(1)
                }

                Spacer()

                liveModelStateButton
            }
            .padding(.vertical, 4)

            if case let .downloading(completedFiles, totalFiles, _) = state {
                liveDownloadProgressView(
                    completedFiles: completedFiles,
                    totalFiles: totalFiles
                )
            }

            if case let .failed(message) = state {
                Text(message)
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(SettingsStyle.danger)
                    .lineLimit(2)
            }
        }
    }

    @ViewBuilder
    private var liveModelStateButton: some View {
        switch liveDownloader.installState {
        case .notInstalled:
            let completedAssets = liveDownloader.completedAssetCount
            let canResume = completedAssets > 0 || liveDownloader.resumableAssetCount > 0
            Button(canResume ? tr("继续下载", "Resume Download", "ダウンロードを再開") : tr("下载", "Download", "ダウンロード")) {
                downloadLiveModels()
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(SettingsStyle.ink)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(SettingsStyle.selectedFill, in: Capsule())
        case .checkingSource:
            modelBadge(tr("检查中", "Checking", "確認中"))
        case .downloading:
            Button(tr("取消", "Cancel", "キャンセル")) {
                liveDownloader.cancelDownload()
            }
            .font(.system(size: 12, weight: .regular))
            .foregroundStyle(SettingsStyle.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        case .downloaded:
            Button(tr("移除", "Remove", "削除")) {
                Task { try? await liveDownloader.removeAll() }
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(SettingsStyle.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(SettingsStyle.controlFill, in: Capsule())
        case .bundled:
            modelBadge(tr("内置", "Bundled", "内蔵"), color: SettingsStyle.secondary)
        case .failed:
            Button(tr("重试", "Retry", "再試行")) {
                downloadLiveModels()
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(SettingsStyle.ink)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(SettingsStyle.selectedFill, in: Capsule())
        }
    }

    private func liveModelStatusLine(for state: ModelInstallState) -> String {
        switch state {
        case .notInstalled:
            let completedAssets = liveDownloader.completedAssetCount
            let resumableAssets = liveDownloader.resumableAssetCount
            if completedAssets > 0 || resumableAssets > 0 {
                return tr(
                    "未下载 · 可继续",
                    "Not downloaded · Resume available",
                    "未ダウンロード · 再開可能"
                )
            }
            return tr(
                "未下载 · 约 \(LiveModelDefinition.estimatedSizeMB) MB",
                "Not downloaded · About \(LiveModelDefinition.estimatedSizeMB) MB",
                "未ダウンロード · 約 \(LiveModelDefinition.estimatedSizeMB) MB"
            )
        case .checkingSource:
            return tr("检查中", "Checking", "確認中")
        case .downloading:
            if let metrics = liveDownloader.downloadMetrics {
                return tr("下载中 · \(liveDownloadMetricsText(metrics))", "Downloading · \(liveDownloadMetricsText(metrics))", "ダウンロード中 · \(liveDownloadMetricsText(metrics))")
            }
            return tr("下载中", "Downloading", "ダウンロード中")
        case .downloaded:
            return tr("已下载", "Downloaded", "ダウンロード済み")
        case .bundled:
            return tr("已内置", "Bundled", "内蔵済み")
        case .failed:
            return tr("下载失败", "Download failed", "ダウンロード失敗")
        }
    }

    private func liveDownloadProgressView(
        completedFiles: Int,
        totalFiles: Int
    ) -> some View {
        let safeTotal = max(totalFiles, 1)
        let metrics = liveDownloader.downloadMetrics
        let fileFraction = Double(min(completedFiles, safeTotal)) / Double(safeTotal)
        let byteFraction: Double?
        if let metrics, let totalBytes = metrics.totalBytes, totalBytes > 0 {
            byteFraction = min(1, max(0, Double(metrics.bytesReceived) / Double(totalBytes)))
        } else {
            byteFraction = nil
        }
        let overallFraction = byteFraction ?? fileFraction

        return VStack(alignment: .leading, spacing: 5) {
            SettingsDownloadProgressBar(fraction: overallFraction)

            Text(tr(
                "文件 \(completedFiles)/\(totalFiles)",
                "Files \(completedFiles)/\(totalFiles)",
                "ファイル \(completedFiles)/\(totalFiles)"
            ))
            .font(.system(size: 11, weight: .regular))
            .foregroundStyle(SettingsStyle.tertiary)
            .lineLimit(1)
        }
        .padding(.top, 2)
    }

    private func liveDownloadMetricsText(_ metrics: ModelDownloadMetrics) -> String {
        let speedText = formattedSpeed(metrics.bytesPerSecond)
        var result: String
        if let totalBytes = metrics.totalBytes, totalBytes > 0 {
            result = "\(formattedBytes(metrics.bytesReceived)) / \(formattedBytes(totalBytes))"
        } else {
            result = formattedBytes(metrics.bytesReceived)
        }
        if !speedText.isEmpty {
            result += " · \(speedText)"
        }
        return result
    }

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

    @ViewBuilder
    private func modelStateControl(for model: ModelDescriptor, state: ModelInstallState) -> some View {
        if !model.requiresLocalArtifact {
            modelBadge(tr("可用", "Available", "利用可能"), color: SettingsStyle.secondary)
        } else {
        switch state {
        case .notInstalled:
            let isResumable = engine.installer.hasResumableDownload(for: model.id)
            let canRemoveLocalData = isResumable || engine.installer.hasLocalArtifacts(for: model)
            HStack(spacing: 8) {
                Button(modelDownloadButtonTitle(for: model, isResumable: isResumable)) {
                    modelSelectionMessage = nil
                    installModel(model)
                }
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

                if canRemoveLocalData {
                    Button(tr("移除", "Remove", "削除")) {
                        removeInstalledModel(model)
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(SettingsStyle.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(SettingsStyle.controlFill, in: Capsule())
                }
            }
        case .checkingSource:
            modelBadge(tr("检查中", "Checking", "確認中"))
        case .downloading:
            Button(tr("取消", "Cancel", "キャンセル")) {
                engine.installer.cancelInstall(modelID: model.id)
            }
            .font(.system(size: 12, weight: .regular))
            .foregroundStyle(SettingsStyle.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        case .downloaded:
            Button(tr("移除", "Remove", "削除")) {
                removeInstalledModel(model)
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(SettingsStyle.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(SettingsStyle.controlFill, in: Capsule())
        case .bundled:
            modelBadge(tr("内置", "Bundled", "内蔵"), color: SettingsStyle.secondary)
        case .failed:
            HStack(spacing: 8) {
                Button(tr("重试", "Retry", "再試行")) {
                    modelSelectionMessage = nil
                    installModel(model)
                }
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

                Button(tr("移除", "Remove", "削除")) {
                    removeInstalledModel(model)
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(SettingsStyle.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(SettingsStyle.controlFill, in: Capsule())
            }
        }
        }
    }

    private func modelBadge(_ text: String, color: Color = SettingsStyle.tertiary) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(SettingsStyle.controlFill, in: Capsule())
    }

    private func modelInstallFailureMessage(_: Error) -> String {
        tr("下载失败，请重试。", "Download failed. Please try again.", "ダウンロードに失敗しました。もう一度お試しください。")
    }

    private func installModel(_ model: ModelDescriptor) {
        Task {
            do {
                try await engine.installer.install(model: model)
                await MainActor.run {
                    engine.installer.refreshInstallStates()
                    selectModelIfCurrentUnavailable(model)
                }
            } catch is CancellationError {
                await MainActor.run {
                    engine.installer.refreshInstallStates()
                    modelSelectionMessage = nil
                }
            } catch {
                await MainActor.run {
                    engine.installer.refreshInstallStates()
                    modelSelectionMessage = modelInstallFailureMessage(error)
                }
            }
        }
    }

    private func downloadLiveModels() {
        Task {
            await liveDownloader.downloadAll()
        }
    }

    private func removeInstalledModel(_ model: ModelDescriptor) {
        Task {
            await engine.removeModel(model)
            await MainActor.run {
                if selectedModelID == model.id {
                    selectedModelID = resolvedInitialModelID()
                }
                modelSelectionMessage = nil
            }
        }
    }

    private func downloadProgressLine(
        modelID: String,
        completedFiles: Int,
        totalFiles: Int
    ) -> some View {
        let safeTotal = max(totalFiles, 1)
        let metrics = engine.installer.downloadProgress[modelID]
        let fileFraction = Double(min(completedFiles, safeTotal)) / Double(safeTotal)
        let overallFraction = metrics?.fractionCompleted.map { min(1, max(0, $0)) } ?? fileFraction

        return VStack(alignment: .leading, spacing: 5) {
            SettingsDownloadProgressBar(fraction: overallFraction)

            Text(tr(
                "文件 \(completedFiles)/\(totalFiles)",
                "Files \(completedFiles)/\(totalFiles)",
                "ファイル \(completedFiles)/\(totalFiles)"
            ))
            .font(.system(size: 11, weight: .regular))
            .foregroundStyle(SettingsStyle.tertiary)
            .lineLimit(1)
        }
        .padding(.top, 2)
    }

    private func downloadMetricsText(_ metrics: DownloadProgress) -> String {
        let speedText = formattedSpeed(metrics.bytesPerSecond)
        var result: String
        if let totalBytes = metrics.totalBytes, totalBytes > 0 {
            result = "\(formattedBytes(metrics.bytesReceived)) / \(formattedBytes(totalBytes))"
        } else {
            result = formattedBytes(metrics.bytesReceived)
        }
        if !speedText.isEmpty {
            result += " · \(speedText)"
        }
        return result
    }

    private func formattedBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        formatter.includesUnit = true
        formatter.isAdaptive = true
        return formatter.string(fromByteCount: bytes)
    }

    private func formattedSpeed(_ bytesPerSecond: Double?) -> String {
        guard let bytesPerSecond, bytesPerSecond > 0 else {
            return ""
        }
        return formattedBytes(Int64(bytesPerSecond)) + "/s"
    }

    // MARK: - 加载 / 应用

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

    private func loadCurrentSettings() {
        engine.installer.refreshInstallStates()
        _ = engine.reconcileSelectedModelIfUnavailable()
        liveDownloader.refreshState()
        selectedModelID = resolvedInitialModelID()
        preferredBackend = engine.config.preferredBackend
        enableSpeculativeDecoding = engine.config.enableSpeculativeDecoding
        systemPrompt = engine.config.systemPrompt
        modelSelectionMessage = nil
        refreshPermissionStatuses()
    }

    private func resolvedInitialModelID() -> String {
        engine.installedModelID(preferredIDs: [
            engine.catalog.loadedModel?.id,
            engine.config.selectedModelID
        ]) ?? engine.config.selectedModelID
    }

    private func selectModelIfCurrentUnavailable(_ model: ModelDescriptor) {
        guard model.artifactKind != .foundationModels else {
            return
        }
        guard !model.requiresLocalArtifact || engine.installer.artifactPath(for: model) != nil else {
            return
        }

        if let currentModel = selectedModel,
           !currentModel.requiresLocalArtifact || engine.installer.artifactPath(for: currentModel) != nil {
            return
        }

        selectedModelID = model.id
    }

    private func runtimeNeedsLoad(for modelID: String) -> Bool {
        let runtimeState = engine.coordinator.sessionState
        let runtimeModelID = runtimeState.activeModelID ?? engine.catalog.loadedModel?.id
        guard runtimeModelID == modelID else {
            return true
        }

        switch runtimeState {
        case .idle, .failed:
            return true
        case .loading, .ready, .generating, .switching, .unloading:
            return false
        }
    }

    private func applySettings() -> Bool {
        let modelChanged = engine.config.selectedModelID != selectedModelID
        let backendChanged = engine.config.preferredBackend != preferredBackend

        // 系统提示词与首选后端始终先行保存，避免新装机尚未下载模型时丢失用户在设置页的其它修改。
        engine.config.systemPrompt = systemPrompt
        engine.config.preferredBackend = preferredBackend

        guard let selectedModel = engine.availableModels.first(where: { $0.id == selectedModelID }),
              !selectedModel.requiresLocalArtifact || engine.installer.artifactPath(for: selectedModel) != nil else {
            if modelChanged {
                modelSelectionMessage = tr(
                    "请选择已下载模型，或先下载当前模型。",
                    "Choose an installed model, or download the current model first.",
                    "ダウンロード済みのモデルを選ぶか、先に現在のモデルをダウンロードしてください。"
                )
                return false
            }
            engine.applySamplingConfig()
            return true
        }
        if let risk = engine.modelLoadRiskMessage(for: selectedModelID) {
            if modelChanged {
                modelSelectionMessage = risk
                return false
            }
            engine.applySamplingConfig()
            return true
        }

        // 非 Gemma 4 模型不支持 MTP; UI 的 toggle binding 已经 gate 住交互,
        // 但 @State `enableSpeculativeDecoding` 可能仍保留上次 Gemma 4 时的
        // true 值。这里按 selectedModel 重算 effective 值, 避免 "UI 显示关闭
        // 但写回 config 是 true" 的不一致 (会被 reloadModel 持久化)。
        let effectiveSpeculativeDecoding =
            (selectedModel.artifactKind == .litertlmFile && selectedModel.family == .gemma4)
                ? enableSpeculativeDecoding
                : false
        let mtpChanged = engine.config.enableSpeculativeDecoding != effectiveSpeculativeDecoding

        modelSelectionMessage = nil
        engine.config.enableSpeculativeDecoding = effectiveSpeculativeDecoding

        // 同步采样参数到 LLM (沿用 ModelConfig 默认值; 下次生成立即生效)
        engine.applySamplingConfig()

        engine.config.selectedModelID = selectedModelID
        let needsLoad = runtimeNeedsLoad(for: selectedModelID)
        // backend / MTP 变更也要 reload — LiteRTLMEngine 在 load 时构造,
        // 这两个参数都不可热切换。needsLoad 覆盖「模型刚下载完成但
        // selectedModelID 没变」的场景，同时避免已加载模型反复 reload。
        if modelChanged || backendChanged || mtpChanged || needsLoad {
            print("[Config] applySettings 重载 → \(selectedModelID) [modelChanged=\(modelChanged) backend=\(backendChanged) mtp=\(mtpChanged) needsLoad=\(needsLoad)]")
            engine.reloadModel()
        }
        return true
    }

    private func refreshPermissionStatuses() {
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

private struct PrivacyPolicyView: View {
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

struct InfoDisclosureOverlay: View {
    let title: String
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.22)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture(perform: onDismiss)

            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 12) {
                    Text(title)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Self.ink)

                    Spacer(minLength: 12)

                    Button(action: onDismiss) {
                        ZStack {
                            Circle()
                                .fill(Self.controlFill)
                                .frame(width: 28, height: 28)
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(Self.secondary)
                                .opacity(0.72)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(tr("关闭", "Close", "閉じる")))
                }

                Text(message)
                    .font(.system(size: 15, weight: .regular))
                    .foregroundStyle(Self.secondary)
                    .lineSpacing(5)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 20)
            .padding(.horizontal, 24)
            .padding(.bottom, 24)
            .frame(maxWidth: 330, alignment: .leading)
            .background(Self.surface, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .strokeBorder(Self.outline, lineWidth: 1)
                    .allowsHitTesting(false)
            )
            .shadow(color: Color.black.opacity(0.08), radius: 28, y: 14)
            .padding(.horizontal, 34)
        }
    }

    private static let ink = Color(light: "303033", dark: "EEE9DF")
    private static let secondary = Color(light: "6F6A63", dark: "BEB4A8")
    private static let surface = Color(light: "F9F7F1", dark: "24211B").opacity(0.96)
    private static let controlFill = Color(light: "ECE8E0", dark: "343027").opacity(0.84)
    private static let outline = Color(light: "FFFFFF", dark: "3C362C").opacity(0.72)
}

private enum SettingsInfoTopic: Identifiable {
    case liveVoice
    case speculativeDecoding

    var id: String {
        switch self {
        case .liveVoice: return "liveVoice"
        case .speculativeDecoding: return "speculativeDecoding"
        }
    }

    var title: String {
        switch self {
        case .liveVoice:
            return tr("语音", "Voice", "音声")
        case .speculativeDecoding:
            return tr("推测解码", "Speculative Decoding", "投機的デコード")
        }
    }

    var message: String {
        switch self {
        case .liveVoice:
            return tr(
                "实时语音和按住说话需要语音识别、语音合成与语音检测模型。",
                "Live voice and hold-to-talk require speech recognition, speech synthesis, and voice detection models.",
                "リアルタイム音声と押して話す機能には、音声認識・音声合成・音声検出のモデルが必要です。"
            )
        case .speculativeDecoding:
            return tr(
                "仅 Gemma 4 可用；部分短回复可能更快，默认关闭。",
                "Available for Gemma 4 only. Some short replies may be faster. Off by default.",
                "Gemma 4 のみで利用できます。短い応答が速くなる場合があります。既定ではオフです。"
            )
        }
    }
}

private enum SettingsStyle {
    static let ink = Color(light: "303033", dark: "EEE9DF")
    static let primary = Color(light: "2F3033", dark: "EEE9DF")
    static let onPrimary = Color(light: "FFFFFF", dark: "1D1A16")
    static let secondary = Color(light: "7A756E", dark: "B9AFA3")
    static let muted = Color(light: "8B857C", dark: "A89F94")
    static let tertiary = Color(light: "B9B0A5", dark: "7F766A")
    static let hairline = Color(light: "E8E2D8", dark: "373128")
    static let downloadProgress = Color(light: "C39660", dark: "C99B68")
    static let controlFill = Color(light: "ECE8E0", dark: "2C2821").opacity(0.76)
    static let selectedFill = Color(light: "FFFFFF", dark: "211E19").opacity(0.72)
    static let segmentThumb = Color(light: "FFFFFF", dark: "3A342B").opacity(0.88)
    static let pressedFill = Color(light: "F0ECE5", dark: "383229")
    static let danger = Color(light: "9E554D", dark: "E08B80")
}

private struct SettingsDownloadProgressBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(SettingsStyle.hairline)
                Capsule()
                    .fill(SettingsStyle.downloadProgress)
                    .frame(width: max(3, proxy.size.width * min(1, max(0, fraction))))
            }
        }
        .frame(height: 3)
    }
}

// MARK: - CustomSegmentedPicker
//
// SwiftUI 的 `Picker(.segmented)` 在当前 iOS / Theme 配色下死活不响应点击,
// 复现稳定 (推理后端 + 语言两个都不行). 怀疑是 ScrollView 内 .background +
// .pickerStyle(.segmented) 组合的 hit-test 黑魔法, 改 background 写法 / 加
// allowsHitTesting 都没效果. 直接用纯 Button 拼一个看着像 segmented 的控件,
// 每个 button 自己 onTap 写 selection, 完全显式, 没有任何 SwiftUI 内部行为
// 干扰. 视觉上跟 iOS 原生 segmented control 接近 (圆角胶囊背景 + 选中态 thumb).
//
// thumb 滑动动画: 用 matchedGeometryEffect 把 "selected 背景" 在不同 segment
// 之间做连贯过渡, 避免单纯切换 background 颜色那种生硬感。

struct CustomSegmentedPicker<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [(value: Value, label: String)]
    @Namespace private var thumbNamespace

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options.indices, id: \.self) { index in
                let option = options[index]
                let isSelected = option.value == selection
                Button {
                    if option.value != selection {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                            selection = option.value
                        }
                    }
                } label: {
                    Text(option.label)
                        .font(.subheadline.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? SettingsStyle.ink : SettingsStyle.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(
                            // 只有选中段渲染 thumb 背景, 用 matchedGeometryEffect
                            // 让它在不同 segment 之间连贯滑动.
                            ZStack {
                                if isSelected {
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(SettingsStyle.segmentThumb)
                                        .matchedGeometryEffect(id: "thumb", in: thumbNamespace)
                                }
                            }
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(SettingsStyle.controlFill)
                .allowsHitTesting(false)
        )
    }
}
