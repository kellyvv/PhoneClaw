import PhoneClawCore
import SwiftUI

// MARK: - 主界面顶栏与状态提示条

extension ContentView {
    var topBar: some View {
        HStack(spacing: 0) {
            HStack(spacing: 8) {
                historyStatusButton
                newSessionTopBarButton
            }

            Spacer(minLength: 12)

            if let hint = activeTopStatusHint {
                Group {
                    if hint.id == "no-model-download" {
                        Button { showConfigurations = true } label: { topStatusHintView(hint) }
                            .buttonStyle(.plain)
                    } else {
                        topStatusHintView(hint)
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            Spacer(minLength: 12)

            HStack(spacing: 8) {
                thinkingModeButton
                modelSwitchTopBarButton
            }
        }
        .padding(.horizontal, Theme.inputPadH)
        .padding(.vertical, 10)
        .animation(.easeInOut(duration: 0.18), value: activeTopStatusHint)
        .animation(.easeInOut(duration: 0.18), value: engine.config.enableThinking)
        .animation(.easeInOut(duration: 0.18), value: currentModelSupportsThinking)
    }

    private var newSessionTopBarButton: some View {
        Button(action: {
            engine.flushPendingSessionSave()
            engine.startNewSession()
        }) {
            Image(systemName: "plus")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Theme.textSecondary)
                .opacity(UIScale.gearIconOpacity)
                .frame(width: 22, height: 22)
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Theme.textSecondary.opacity(0.42), lineWidth: 1)
                )
                .frame(
                    width: UIScale.topStatusChipDiameter,
                    height: UIScale.topStatusChipDiameter
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(tr("新会话", "New chat", "新しいチャット")))
    }

    private var historyStatusButton: some View {
        Button(action: {
            engine.flushPendingSessionSave()
            showHistory = true
        }) {
            ZStack {
                Circle()
                    .fill(Theme.bgHover.opacity(UIScale.topStatusChipBgOpacity))
                    .frame(width: 24, height: 24)
                Circle()
                    .fill(engine.isModelLoaded ? Theme.accentMuted : Theme.textTertiary)
                    .frame(
                        width: UIScale.topStatusChipDotSize,
                        height: UIScale.topStatusChipDotSize
                    )
            }
            .frame(
                width: UIScale.topStatusChipDiameter,
                height: UIScale.topStatusChipDiameter
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(tr("历史记录", "History", "履歴")))
    }

    private var thinkingModeButton: some View {
        let isUsable = currentModelSupportsThinking && engine.isModelLoaded
        let isActive = isUsable && engine.config.enableThinking

        let tint: Color = isUsable
            ? (isActive ? Theme.accentMuted : Theme.textSecondary)
            : Theme.textTertiary
        let glyphOpacity: Double = isUsable ? (isActive ? 0.96 : UIScale.gearIconOpacity) : 0.36

        return Button(action: toggleThinkingMode) {
            Text("T")
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundStyle(tint)
                .opacity(glyphOpacity)
                .frame(width: 22, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(isActive ? Theme.accentSubtle : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(
                            isActive ? Color.clear : tint.opacity(isUsable ? 0.42 : 0.24),
                            lineWidth: 1
                        )
                )
                .frame(
                    width: UIScale.topStatusChipDiameter,
                    height: UIScale.topStatusChipDiameter
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(tr("思考模式", "Thinking mode", "思考モード")))
        .accessibilityValue(Text(isActive ? tr("已开启", "On", "オン") : tr("已关闭", "Off", "オフ")))
    }

    private var modelSwitchTopBarButton: some View {
        let hasModel = engine.isModelLoaded
        let tint: Color = hasModel ? Theme.accentMuted : Theme.textSecondary
        let glyphOpacity: Double = hasModel ? 0.96 : UIScale.gearIconOpacity

        return Button(action: { showModelSwitcher = true }) {
            Text("M")
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundStyle(tint)
                .opacity(glyphOpacity)
                .frame(width: 22, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(hasModel ? Theme.accentSubtle : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(hasModel ? Color.clear : tint.opacity(0.42), lineWidth: 1)
                )
                .frame(
                    width: UIScale.topStatusChipDiameter,
                    height: UIScale.topStatusChipDiameter
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(tr("切换模型", "Switch model", "モデル切替")))
        .accessibilityValue(Text(hasModel ? tr("已选择模型", "Model selected", "モデル選択済み") : tr("未选择模型", "No model", "モデル未選択")))
    }

    private func toggleThinkingMode() {
        guard engine.isModelLoaded else {
            showTransientTopNotice(modelUnavailableNoticeText)
            return
        }
        guard currentModelSupportsThinking else {
            showTransientTopNotice(tr("当前模型不支持思考模式", "Current model does not support Thinking mode", "現在のモデルは思考モードに非対応"))
            return
        }

        engine.config.enableThinking.toggle()
        engine.applySamplingConfig()
        showTransientTopNotice(
            engine.config.enableThinking ? tr("思考模式已开启", "Thinking mode on", "思考モードをオン") : tr("思考模式已关闭", "Thinking mode off", "思考モードをオフ")
        )
        // 切换思考开关会改变系统提示词标签，需清 KV 缓存避免复用旧前缀。
        Task { await engine.resetKVSession() }
    }

    private var activeTopStatusHint: TopStatusHint? {
        modelLifecycleTopStatusHint ?? transientTopNotice
    }

    private var modelLifecycleTopStatusHint: TopStatusHint? {
        if let downloadHint = activeModelDownloadHint {
            return downloadHint
        }

        switch engine.coordinator.sessionState {
        case .loading(let modelID, let phase):
            return .init(
                id: "runtime-loading-\(modelID)-\(String(describing: phase))",
                text: runtimeLoadingText(for: phase),
                symbolName: nil,
                showsProgress: true,
                isWarning: false
            )
        case .switching:
            return .init(
                id: "runtime-switching",
                text: tr("正在切换模型", "Switching model", "モデルを切り替え中"),
                symbolName: nil,
                showsProgress: true,
                isWarning: false
            )
        case .unloading:
            return .init(
                id: "runtime-unloading",
                text: tr("正在释放模型", "Unloading model", "モデルを解放中"),
                symbolName: nil,
                showsProgress: true,
                isWarning: false
            )
        default:
            if hasNoUsableModel {
                return .init(
                    id: "no-model-download",
                    text: tr("请先下载模型", "Download a model first", "モデルをダウンロードしてください"),
                    symbolName: "arrow.down.circle",
                    showsProgress: false,
                    isWarning: false
                )
            }
            return nil
        }
    }

    private var activeModelDownloadHint: TopStatusHint? {
        let selectedModel = engine.catalog.selectedModel
        if let risk = engine.modelLoadRiskMessage(for: selectedModel.id) {
            return .init(
                id: "runtime-memory-risk-\(selectedModel.id)",
                text: risk,
                symbolName: "memorychip",
                showsProgress: false,
                isWarning: true
            )
        }
        if engine.modelCanLoad(selectedModel.id) {
            return nil
        }
        let selectedState = engine.installer.installState(for: selectedModel.id)
        return downloadHint(for: selectedModel, state: selectedState)
    }

    private func downloadHint(for model: ModelDescriptor, state: ModelInstallState) -> TopStatusHint? {
        switch state {
        case .checkingSource:
            return .init(
                id: "download-checking-\(model.id)",
                text: tr("正在准备下载模型", "Preparing model download", "モデルのダウンロードを準備中"),
                symbolName: nil,
                showsProgress: true,
                isWarning: false
            )
        case .downloading(let completedFiles, let totalFiles, _):
            return .init(
                id: "download-active-\(model.id)",
                text: modelDownloadText(
                    progress: engine.installer.downloadProgress[model.id],
                    completedFiles: completedFiles,
                    totalFiles: totalFiles
                ),
                symbolName: nil,
                showsProgress: true,
                isWarning: false
            )
        default:
            return nil
        }
    }

    private func modelDownloadText(
        progress: DownloadProgress?,
        completedFiles: Int,
        totalFiles: Int
    ) -> String {
        if let fraction = progress?.fractionCompleted {
            let percent = max(0, min(99, Int((fraction * 100).rounded(.down))))
            return tr("正在下载模型 \(percent)%", "Downloading model \(percent)%", "モデルをダウンロード中 \(percent)%")
        }
        if totalFiles > 1 {
            return tr("正在下载模型 \(completedFiles)/\(totalFiles)", "Downloading model \(completedFiles)/\(totalFiles)", "モデルをダウンロード中 \(completedFiles)/\(totalFiles)")
        }
        return tr("正在下载模型", "Downloading model", "モデルをダウンロード中")
    }

    private func runtimeLoadingText(for phase: LoadPhase) -> String {
        switch phase {
        case .preparingAccelerator:
            return tr("正在准备模型", "Preparing model", "モデルを準備中")
        case .loadingWeights:
            return tr("正在加载模型", "Loading model", "モデルを読み込み中")
        case .openingSession:
            return tr("正在打开会话", "Opening session", "セッションを開いています")
        }
    }

    private func topStatusHintView(_ hint: TopStatusHint) -> some View {
        HStack(spacing: 6) {
            if hint.showsProgress {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.72)
                    .tint(hint.isWarning ? Theme.accent : Theme.textSecondary)
                    .frame(width: 12, height: 12)
            } else if let symbolName = hint.symbolName {
                Image(systemName: symbolName)
                    .font(.system(size: 10, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
            }

            Text(hint.text)
                .lineLimit(1)
                .minimumScaleFactor(0.76)
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(hint.isWarning ? Theme.accent : Theme.textSecondary)
        .padding(.horizontal, 10)
        .frame(height: UIScale.topStatusChipDiameter)
        .frame(maxWidth: 230)
        .background(Theme.bgHover.opacity(0.58), in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Theme.border.opacity(0.42), lineWidth: 0.5)
                .allowsHitTesting(false)
        )
        .id(hint.id)
    }
}
