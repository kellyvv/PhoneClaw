import PhoneClawCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 设置弹窗（iOS 版，适配 Theme 暖色系）

struct ConfigurationsView: View {
    @Bindable var engine: AgentEngine
    @Environment(\.dismiss) var dismiss
    @Environment(\.openURL) var openURL
    @State var selectedTab = 0  // 0=模型, 1=智能体, 2=权限, 3=通用
    @State var showSkillsManager = false
    @State var showPrivacyPolicy = false
    @State var showRemoteMac = false

    // 本地编辑状态（确认后才应用）
    @State var selectedModelID = ModelDescriptor.defaultModel.id
    @State var preferredBackend: String = ModelConfig.defaultPreferredBackend   // "gpu" / "cpu"
    @State var enableSpeculativeDecoding: Bool = false
    @State var systemPrompt: String = ""
    @State var permissionStatuses: [AppPermissionKind: AppPermissionStatus] = [:]
    @State var requestingPermission: AppPermissionKind?
    @State var liveDownloader = LiveModelStore.shared
    @State private var didLoadCurrentSettings = false
    @State var activeInfoTopic: SettingsInfoTopic?
    @State var modelSelectionMessage: String?
    @State var editingPrompt = false

    init(engine: AgentEngine) {
        self.engine = engine
    }

    var body: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()

            VStack(spacing: 0) {
                settingsTopBar

                HStack(spacing: 0) {
                    // 左侧分组导航栏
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

                    // 右侧：当前分组内容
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
            // Mac 页即时生效（选远程模型立刻重载）。关闭时把外层暂存的 selectedModelID
            // 同步成引擎当前值，避免点关闭应用时用旧值覆盖。
            selectedModelID = engine.config.selectedModelID
        }) {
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

    // MARK: - 顶部栏与左侧分组导航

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
            .accessibilityIdentifier("pc.settings.close")

            Spacer()

            Text(tr("设置", "Settings", "設定"))
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(SettingsStyle.muted)
                .accessibilityIdentifier("pc.settings.title")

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
        .accessibilityIdentifier("pc.settings.tab.\(tag)")
    }

    // MARK: - 加载与保存应用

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

    func resolvedInitialModelID() -> String {
        engine.installedModelID(preferredIDs: [
            engine.catalog.loadedModel?.id,
            engine.config.selectedModelID
        ]) ?? engine.config.selectedModelID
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

        // 非 Gemma 4 模型不支持 MTP，需按选定模型重算有效开关避免状态不一致。
        let effectiveSpeculativeDecoding =
            (selectedModel.artifactKind == .litertlmFile && selectedModel.family == .gemma4)
                ? enableSpeculativeDecoding
                : false
        let mtpChanged = engine.config.enableSpeculativeDecoding != effectiveSpeculativeDecoding

        modelSelectionMessage = nil
        engine.config.enableSpeculativeDecoding = effectiveSpeculativeDecoding
        engine.applySamplingConfig()

        engine.config.selectedModelID = selectedModelID
        let needsLoad = runtimeNeedsLoad(for: selectedModelID)
        if modelChanged || backendChanged || mtpChanged || needsLoad {
            print("[Config] applySettings 重载 → \(selectedModelID) [modelChanged=\(modelChanged) backend=\(backendChanged) mtp=\(mtpChanged) needsLoad=\(needsLoad)]")
            engine.reloadModel()
        }
        return true
    }
}
