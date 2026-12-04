import SwiftUI

// MARK: - 模型切换弹层（本地/系统/远程已就绪模型，点即切换）

struct ModelSwitcherSheet: View {
    @Environment(\.dismiss) private var dismiss
    var engine: AgentEngine
    @State private var selectionMessage: String?

    /// 已就绪的本地权重模型（已下载且 artifactPath 存在）。
    private var localModels: [ModelDescriptor] {
        engine.availableModels.filter {
            $0.requiresLocalArtifact && engine.installer.artifactPath(for: $0) != nil
        }
    }

    /// Apple 系统模型等无下载资产模型。
    private var systemModels: [ModelDescriptor] {
        engine.availableModels.filter {
            !$0.requiresLocalArtifact && !$0.id.hasPrefix("remote::")
        }
    }

    /// 已配对 Mac 的远程模型。
    private var remoteModels: [ModelDescriptor] {
        engine.availableModels.filter { $0.id.hasPrefix("remote::") }
    }

    private var isEmpty: Bool { localModels.isEmpty && systemModels.isEmpty && remoteModels.isEmpty }

    var body: some View {
        ZStack(alignment: .top) {
            Theme.bg.ignoresSafeArea()

            VStack(alignment: .leading, spacing: 0) {
                Text(tr("切换模型", "Switch Model", "モデル切替"))
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Theme.textSecondary)
                    .opacity(0.72)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 18)
                    .padding(.bottom, 14)

                if isEmpty {
                    emptyHint
                } else {
                    if let selectionMessage {
                        Text(selectionMessage)
                            .font(.system(size: 12, weight: .regular))
                            .foregroundStyle(Theme.accent)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 24)
                            .padding(.bottom, 10)
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 24) {
                            if !localModels.isEmpty {
                                section(tr("本地模型", "Local", "ローカル"), models: localModels)
                            }
                            if !systemModels.isEmpty {
                                section(tr("系统模型", "System", "システム"), models: systemModels)
                            }
                            if !remoteModels.isEmpty {
                                section(tr("远程模型", "Remote", "リモート"), models: remoteModels)
                            }
                        }
                        .padding(.horizontal, 24)
                        .padding(.top, 4)
                        .padding(.bottom, 28)
                    }
                    .scrollIndicators(.hidden)
                }
            }
        }
        .onAppear { Task { await engine.refreshRemoteModels() } }
    }

    private func section(_ title: String, models: [ModelDescriptor]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.textTertiary)
                .padding(.bottom, 8)

            ForEach(Array(models.enumerated()), id: \.element.id) { idx, model in
                modelRow(model)
                if idx < models.count - 1 {
                    Rectangle()
                        .fill(Theme.borderSubtle)
                        .frame(height: 1)
                        .opacity(0.9)
                }
            }
        }
    }

    private func modelRow(_ model: ModelDescriptor) -> some View {
        let isCurrent = model.id == engine.config.selectedModelID
        let subtitle = rowSubtitle(model)
        return Button {
            select(model)
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(rowTitle(model))
                        .font(.system(size: 16, weight: .regular))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let subtitle {
                        Text(subtitle)
                            .font(.system(size: 12, weight: .regular))
                            .foregroundStyle(Theme.textTertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer(minLength: 12)
                if isCurrent {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.accentMuted)
                }
            }
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func rowTitle(_ model: ModelDescriptor) -> String {
        if model.id.hasPrefix("remote::") {
            return LANConnectionManager.remoteDisplayParts(for: model).title
        }
        return model.displayName
    }

    private func rowSubtitle(_ model: ModelDescriptor) -> String? {
        if let risk = engine.modelLoadRiskMessage(for: model.id) {
            return risk
        }
        guard model.id.hasPrefix("remote::") else {
            if model.artifactKind == .foundationModels {
                return tr("Apple Intelligence · 无需下载", "Apple Intelligence · no download", "Apple Intelligence · ダウンロード不要")
            }
            return nil
        }
        return LANConnectionManager.remoteDisplayParts(for: model).subtitle
    }

    private var emptyHint: some View {
        Text(tr(
            "还没有可用模型,去设置里下载或连接 Mac",
            "No models yet — download one or connect a Mac in Settings",
            "モデルがありません。設定でダウンロード、または Mac に接続してください"
        ))
        .font(.system(size: 13, weight: .regular))
        .foregroundStyle(Theme.textTertiary)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 40)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    private func select(_ model: ModelDescriptor) {
        guard model.id != engine.config.selectedModelID else { dismiss(); return }
        if let risk = engine.modelLoadRiskMessage(for: model.id) {
            selectionMessage = risk
            return
        }
        engine.config.selectedModelID = model.id
        let didStartReload = engine.reloadModel()
        guard didStartReload else {
            selectionMessage = engine.modelLoadRiskMessage(for: model.id) ?? tr(
                "当前模型暂时无法加载",
                "This model cannot be loaded right now",
                "現在このモデルを読み込めません"
            )
            return
        }
        dismiss()
    }
}
