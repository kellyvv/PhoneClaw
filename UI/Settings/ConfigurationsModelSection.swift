import PhoneClawCore
import SwiftUI

// MARK: - 设置页：模型、语音与推理配置分组

extension ConfigurationsView {
    var modelGroupContent: some View {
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
        // 只列本地权重模型和系统模型；远程模型归「Mac 远程推理」页。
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

    // MARK: - 推理参数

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

    // MARK: - 实时语音模型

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

    // MARK: - 模型安装控制与进度格式化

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
}
