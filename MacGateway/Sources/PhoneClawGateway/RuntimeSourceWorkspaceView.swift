import AppKit
import SwiftUI

// MARK: - 运行源工作区视图与模型选择器

struct RuntimeSourceWorkspaceView: View {
    @Bindable var model: GatewayModel
    @State private var focusedKind: ProviderKind?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 24) {
                WorkspaceSourceListPanel(
                    model: model,
                    activeKind: activeConfig?.kind ?? .ollama,
                    focusedKind: currentConfig?.kind ?? activeConfig?.kind ?? .ollama
                ) { kind in
                    focusedKind = kind
                }
                if let binding = currentConfigBinding {
                    WorkspaceProviderConfigPanel(
                        config: binding,
                        providerStatus: selectedProviderStatus,
                        testResult: model.providerTestResults[binding.wrappedValue.uuid],
                        onScan: { Task { await model.scanProvider(binding.wrappedValue) } },
                        onApply: { model.selectRuntimeSource(binding.wrappedValue.kind) }
                    )
                } else {
                    EmptyStateLine(text: "请选择一个运行源")
                        .frame(maxWidth: .infinity, minHeight: 420)
                }
            }
        }
        .padding(.horizontal, 36)
        .padding(.vertical, 34)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(GatewayTheme.bgElevated, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(GatewayTheme.borderSubtle, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.03), radius: 20, x: 0, y: 12)
    }

    private var activeConfig: ProviderConfig? {
        model.providerConfigs.first(where: \.enabled)
    }

    private var currentConfig: ProviderConfig? {
        if let focusedKind,
           let focused = model.providerConfigs.first(where: { $0.kind == focusedKind }) {
            return focused
        }
        return activeConfig ??
            model.providerConfigs.first(where: { $0.kind == .ollama }) ??
            model.providerConfigs.first
    }

    private var currentConfigBinding: Binding<ProviderConfig>? {
        guard let config = currentConfig,
              let index = model.providerConfigs.firstIndex(where: { $0.uuid == config.uuid }) else {
            return nil
        }
        return Binding(
            get: { model.providerConfigs[index] },
            set: { model.providerConfigs[index] = $0 }
        )
    }

    private var selectedProviderStatus: ProviderStatus? {
        guard let config = currentConfig else { return nil }
        return model.providers.first { $0.id == config.name }
    }
}

struct WorkspaceSourceListPanel: View {
    @Bindable var model: GatewayModel
    let activeKind: ProviderKind
    let focusedKind: ProviderKind
    let onFocus: (ProviderKind) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 7) {
                Text("选择运行源")
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                    .foregroundStyle(GatewayTheme.textPrimary)
                Text("选择要使用的运行时环境")
                    .font(.system(size: 12, weight: .regular, design: .rounded))
                    .foregroundStyle(GatewayTheme.textTertiary)
            }

            VStack(spacing: 12) {
                ForEach(ProviderKind.catalogCases) { kind in
                    if let config = model.providerConfigs.first(where: { $0.kind == kind }) {
                        WorkspaceSourceRow(
                            config: config,
                            isCurrent: activeKind == kind,
                            isFocused: focusedKind == kind,
                            canApply: kind.canSelectAsRuntimeSource,
                            providerStatus: model.providers.first { $0.id == config.name },
                            testResult: model.providerTestResults[config.uuid]
                        ) {
                            onFocus(kind)
                        }
                    }
                }
            }

            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(width: 294, height: 500, alignment: .topLeading)
        .background(GatewayTheme.bgElevated, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .stroke(GatewayTheme.borderSubtle, lineWidth: 1)
        )
    }
}

struct WorkspaceSourceRow: View {
    let config: ProviderConfig
    let isCurrent: Bool
    let isFocused: Bool
    let canApply: Bool
    let providerStatus: ProviderStatus?
    let testResult: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                radio
                SoftIcon(systemName: config.kind.systemImage, color: isCurrent ? GatewayTheme.accent : iconColor, size: 36)
                VStack(alignment: .leading, spacing: 5) {
                    Text(config.kind.title)
                        .font(.system(size: 13, weight: .regular, design: .rounded))
                        .foregroundStyle(GatewayTheme.textPrimary)
                    Text(subtitle)
                        .font(.system(size: 11, weight: .regular, design: .rounded))
                        .foregroundStyle(GatewayTheme.textTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if isCurrent {
                    Text("当前使用")
                        .font(.system(size: 10, weight: .regular, design: .rounded))
                        .foregroundStyle(GatewayTheme.accent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(GatewayTheme.accentSubtle, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                } else if isFocused {
                    Text("查看中")
                        .font(.system(size: 10, weight: .regular, design: .rounded))
                        .foregroundStyle(GatewayTheme.textSecondary)
                } else {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(GatewayTheme.textTertiary)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 68)
            .background(rowBackground)
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(rowStroke, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var radio: some View {
        ZStack {
            Circle()
                .stroke(isCurrent ? GatewayTheme.accent : GatewayTheme.textTertiary.opacity(0.7), lineWidth: 1)
                .frame(width: 14, height: 14)
            if isCurrent {
                Circle()
                    .fill(GatewayTheme.accent)
                    .frame(width: 6, height: 6)
            }
        }
    }

    private var rowBackground: Color {
        if isCurrent { return GatewayTheme.accentSubtle.opacity(0.56) }
        if isFocused { return GatewayTheme.bgHover.opacity(0.36) }
        return GatewayTheme.bgElevated
    }

    private var rowStroke: Color {
        if isCurrent { return GatewayTheme.accent.opacity(0.55) }
        if isFocused { return GatewayTheme.border }
        return GatewayTheme.borderSubtle
    }

    private var iconColor: Color {
        config.kind == .antigravityCLI ? GatewayTheme.accentGreen : GatewayTheme.textTertiary
    }

    private var subtitle: String {
        if let testResult, testResult.hasPrefix("不可用") { return testResult }
        if let providerStatus {
            if providerStatus.reachable {
                return providerStatus.modelCount > 0 ? "可用 · \(providerStatus.modelCount) 个模型" : "可用 · 等待模型"
            }
            return "需要安装或启动"
        }
        return config.kind.shortDescription
    }
}

struct WorkspaceProviderConfigPanel: View {
    @Binding var config: ProviderConfig
    let providerStatus: ProviderStatus?
    let testResult: String?
    let onScan: () -> Void
    let onApply: () -> Void
    @State private var localScan: LocalRuntimeScan?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Text(config.kind.title)
                    .font(.system(size: 16, weight: .regular, design: .rounded))
                    .foregroundStyle(GatewayTheme.textPrimary)
                Text("自动扫描本机安装和模型")
                    .font(.system(size: 12, weight: .regular, design: .rounded))
                    .foregroundStyle(GatewayTheme.textTertiary)
            }

            runtimeReadiness
                .padding(.top, 34)

            if let setupGuide {
                RuntimeSetupGuideView(guide: setupGuide)
                    .padding(.top, 14)
            }

            Rectangle()
                .fill(GatewayTheme.borderSubtle)
                .frame(height: 1)
                .padding(.vertical, 24)

            if shouldShowModelSelector {
                VStack(alignment: .leading, spacing: 6) {
                    Text("可用模型")
                        .font(.system(size: 13, weight: .regular, design: .rounded))
                        .foregroundStyle(GatewayTheme.textPrimary)
                    Text("勾选后会同步到 iPhone")
                        .font(.system(size: 12, weight: .regular, design: .rounded))
                        .foregroundStyle(GatewayTheme.textTertiary)
                }

                WorkspaceModelSelector(config: $config)
                    .padding(.top, 14)
            }

            if let testResult {
                Text(testResult)
                    .font(.system(size: 11, weight: .regular, design: .rounded))
                    .foregroundStyle(testResult.hasPrefix("可用") ? GatewayTheme.accentGreen : GatewayTheme.danger)
                    .padding(.top, 10)
            }

            Spacer(minLength: 24)

            HStack {
                Spacer(minLength: 0)
                Button(action: onApply) {
                    Text("应用配置")
                        .frame(width: 88)
                }
                .buttonStyle(WorkspacePrimaryButtonStyle())
                .help("设为当前运行源并应用")
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 30)
        .frame(maxWidth: .infinity, minHeight: 500, alignment: .topLeading)
        .background(GatewayTheme.bgElevated, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .stroke(GatewayTheme.borderSubtle, lineWidth: 1)
        )
        .task(id: config.kind.rawValue) {
            localScan = LocalRuntimeScanner.scan(kind: config.kind)
        }
    }

    private var runtimeReadiness: some View {
        HStack(spacing: 14) {
            SoftIcon(systemName: readinessIcon, color: readinessColor, size: 38)
            VStack(alignment: .leading, spacing: 4) {
                Text(readinessTitle)
                    .font(.system(size: 13, weight: .regular, design: .rounded))
                    .foregroundStyle(GatewayTheme.textPrimary)
                Text(readinessDetail)
                    .font(.system(size: 11, weight: .regular, design: .rounded))
                    .foregroundStyle(GatewayTheme.textTertiary)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
            Button {
                localScan = LocalRuntimeScanner.scan(kind: config.kind)
                onScan()
            } label: {
                Label("扫描本机", systemImage: "arrow.triangle.2.circlepath")
            }
            .buttonStyle(WorkspaceSecondaryButtonStyle())
        }
        .padding(16)
        .background(GatewayTheme.bgHover.opacity(0.22), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(GatewayTheme.borderSubtle, lineWidth: 1)
        )
    }

    private var readinessIcon: String {
        if isScanning { return "arrow.triangle.2.circlepath" }
        if providerStatus?.reachable == true { return "checkmark.circle" }
        if localScan?.isInstalled == true { return "play.circle" }
        return "arrow.down.circle"
    }

    private var readinessTitle: String {
        if isScanning { return "正在扫描本机" }
        if providerStatus?.reachable == true {
            return visibleModelCount > 0 ? "已准备好" : "已安装，等待模型"
        }
        if localScan?.isInstalled == true {
            return config.kind == .ollama ? "已安装，等待启动" : "已安装，等待登录"
        }
        return "需要安装 \(config.kind.title)"
    }

    private var readinessDetail: String {
        if isScanning { return "正在检查本机命令和模型列表" }
        if providerStatus?.reachable == true {
            if config.kind == .antigravityCLI {
                return visibleModelCount > 0 ? "已读取 AGY 可选模型，可以直接在 iPhone 上选择。" : "已找到 agy 命令，完成登录后再扫描模型。"
            }
            return visibleModelCount > 0 ? "已找到 \(visibleModelCount) 个模型，可以直接在 iPhone 上选择。" : "没有读取到模型，按下面命令先添加一个模型。"
        }
        if localScan?.isInstalled == true {
            switch config.kind {
            case .ollama:
                return "打开 Ollama 后点扫描，本机模型会自动出现。"
            case .codexCLI:
                return "完成 Codex 登录后点扫描，模型会自动出现。"
            case .antigravityCLI:
                return "完成 Antigravity 登录后点扫描，模型会自动出现。"
            default:
                return "点扫描后刷新当前状态。"
            }
        }
        return "安装后回到这里点扫描，不需要手动填写网络地址。"
    }

    private var readinessColor: Color {
        if providerStatus?.reachable == true, visibleModelCount > 0 { return GatewayTheme.accentGreen }
        if localScan?.isInstalled == true || providerStatus?.reachable == true { return GatewayTheme.accent }
        return GatewayTheme.danger
    }

    private var isScanning: Bool {
        testResult == "测试中..."
    }

    private var visibleModelCount: Int {
        providerStatus?.modelCount ?? fallbackModelCount
    }

    private var fallbackModelCount: Int {
        config.modelsText
            .split { $0 == "," || $0 == "\n" || $0 == ";" }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .count
    }

    private var shouldShowModelSelector: Bool {
        if providerStatus?.reachable == true { return true }
        return config.kind == .codexCLI && localScan?.isInstalled == true
    }

    private var setupGuide: RuntimeSetupGuide? {
        RuntimeSetupGuide.resolve(
            kind: config.kind,
            isReachable: providerStatus?.reachable == true,
            modelCount: visibleModelCount,
            localScan: localScan
        )
    }
}

private struct RuntimeSetupGuide: Equatable {
    let title: String
    let detail: String
    let primaryCommand: String?
    let secondaryCommand: String?
    let officialURL: URL?

    static func resolve(
        kind: ProviderKind,
        isReachable: Bool,
        modelCount: Int,
        localScan: LocalRuntimeScan?
    ) -> RuntimeSetupGuide? {
        switch kind {
        case .codexCLI:
            if localScan?.isInstalled != true && !isReachable {
                return RuntimeSetupGuide(
                    title: "安装 Codex CLI",
                    detail: "安装后打开终端运行 codex 完成登录，再回到这里点扫描。",
                    primaryCommand: "curl -fsSL https://chatgpt.com/codex/install.sh | sh",
                    secondaryCommand: "codex",
                    officialURL: URL(string: "https://developers.openai.com/codex/cli")
                )
            }
            if modelCount == 0 {
                return RuntimeSetupGuide(
                    title: "完成 Codex 登录",
                    detail: "已找到 Codex 命令，但还没有读取到模型。运行 Codex 完成登录后再扫描。",
                    primaryCommand: "codex",
                    secondaryCommand: nil,
                    officialURL: URL(string: "https://developers.openai.com/codex/cli")
                )
            }
            return nil
        case .antigravityCLI:
            if localScan?.isInstalled != true && !isReachable {
                return RuntimeSetupGuide(
                    title: "安装 Antigravity CLI",
                    detail: "安装后打开终端运行 agy 完成登录，再回到这里点扫描。",
                    primaryCommand: "curl -fsSL https://antigravity.google/cli/install.sh | bash",
                    secondaryCommand: "agy",
                    officialURL: URL(string: "https://antigravity.google/docs/cli-install")
                )
            }
            if modelCount == 0 {
                return RuntimeSetupGuide(
                    title: "完成 Antigravity 登录",
                    detail: "已找到 agy 命令，但还没有读取到模型。运行 agy 完成登录后再扫描。",
                    primaryCommand: "agy",
                    secondaryCommand: nil,
                    officialURL: URL(string: "https://antigravity.google/docs/cli-install")
                )
            }
            return nil
        case .ollama:
            if isReachable {
                guard modelCount == 0 else { return nil }
                return RuntimeSetupGuide(
                    title: "下载一个本地模型",
                    detail: "Ollama 已经启动，但还没有可用模型。下载完成后点扫描。",
                    primaryCommand: "ollama pull gemma3:4b",
                    secondaryCommand: nil,
                    officialURL: URL(string: "https://ollama.com/download")
                )
            }
            if localScan?.isInstalled == true {
                return RuntimeSetupGuide(
                    title: "启动 Ollama",
                    detail: "Ollama 已安装但当前没有运行。启动后点扫描，模型会自动出现。",
                    primaryCommand: "open -a Ollama",
                    secondaryCommand: nil,
                    officialURL: URL(string: "https://ollama.com/download")
                )
            }
            return RuntimeSetupGuide(
                title: "安装 Ollama",
                detail: "安装并启动 Ollama 后，下载一个模型即可在 iPhone 上使用。",
                primaryCommand: "curl -fsSL https://ollama.com/install.sh | sh",
                secondaryCommand: "ollama pull gemma3:4b",
                officialURL: URL(string: "https://ollama.com/download")
            )
        default:
            return nil
        }
    }
}

private struct RuntimeSetupGuideView: View {
    let guide: RuntimeSetupGuide

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 11) {
                SoftIcon(systemName: "terminal", color: GatewayTheme.accent, size: 34)
                VStack(alignment: .leading, spacing: 4) {
                    Text(guide.title)
                        .font(.system(size: 13, weight: .regular, design: .rounded))
                        .foregroundStyle(GatewayTheme.textPrimary)
                    Text(guide.detail)
                        .font(.system(size: 11, weight: .regular, design: .rounded))
                        .foregroundStyle(GatewayTheme.textTertiary)
                        .lineLimit(3)
                }
            }

            if let primaryCommand = guide.primaryCommand {
                RuntimeCommandRow(command: primaryCommand)
            }
            if let secondaryCommand = guide.secondaryCommand {
                RuntimeCommandRow(command: secondaryCommand)
            }

            if let officialURL = guide.officialURL {
                Button {
                    NSWorkspace.shared.open(officialURL)
                } label: {
                    Label("打开官网", systemImage: "safari")
                }
                .buttonStyle(GatewayQuietButtonStyle())
            }
        }
        .padding(16)
        .background(GatewayTheme.accentSubtle.opacity(0.40), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(GatewayTheme.accent.opacity(0.25), lineWidth: 1)
        )
    }
}

private struct RuntimeCommandRow: View {
    let command: String

    var body: some View {
        HStack(spacing: 10) {
            Text(command)
                .font(.system(size: 11, weight: .regular, design: .monospaced))
                .foregroundStyle(GatewayTheme.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
            } label: {
                Image(systemName: "doc.on.doc")
            }
            .buttonStyle(.plain)
            .foregroundStyle(GatewayTheme.accent)
            .help("复制命令")
        }
        .padding(.horizontal, 11)
        .frame(height: 34)
        .background(GatewayTheme.bgElevated.opacity(0.72), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(GatewayTheme.borderSubtle, lineWidth: 1)
        )
    }
}

struct WorkspaceModelSelector: View {
    @Binding var config: ProviderConfig
    @State private var options: [RuntimeModelOption] = []
    @State private var isLoading = false
    @State private var errorText: String?

    var body: some View {
        VStack(spacing: 0) {
            if isLoading && options.isEmpty {
                WorkspaceModelLoadingRow()
            } else if options.isEmpty {
                Text(errorText ?? "未返回模型")
                    .font(.system(size: 12, weight: .regular, design: .rounded))
                    .foregroundStyle(errorText == nil ? GatewayTheme.textTertiary : GatewayTheme.danger)
                    .frame(maxWidth: .infinity, minHeight: 58, alignment: .leading)
                    .padding(.horizontal, 12)
                    .background(GatewayTheme.bgElevated, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .stroke(GatewayTheme.borderSubtle, lineWidth: 1)
                    )
            } else {
                LazyVGrid(columns: modelGridColumns, alignment: .leading, spacing: 12) {
                    ForEach(options) { option in
                        WorkspaceModelRow(
                            option: option,
                            isSelected: isSelected(option.id),
                            isDisabled: isOnlyExplicitSelection(option.id)
                        ) {
                            toggle(option.id)
                        }
                    }
                }
            }
        }
        .task(id: reloadKey) {
            await reload()
        }
    }

    private var modelGridColumns: [GridItem] {
        [
            GridItem(.adaptive(minimum: 420), spacing: 12, alignment: .top)
        ]
    }

    private var reloadKey: String {
        "\(config.kind.rawValue)|\(config.baseURL)"
    }

    private var selectedModels: [String] {
        parseModelText(config.modelsText)
    }

    private func isSelected(_ model: String) -> Bool {
        selectedModels.contains(model)
    }

    private func isOnlyExplicitSelection(_ model: String) -> Bool {
        selectedModels.count == 1 && selectedModels.first == model
    }

    private func toggle(_ model: String) {
        var selected = selectedModels
        if let index = selected.firstIndex(of: model) {
            guard selected.count > 1 else { return }
            selected.remove(at: index)
        } else {
            selected.append(model)
        }
        let selectedSet = Set(selected)
        let ordered = options.map(\.id).filter { selectedSet.contains($0) }
        config.modelsText = ordered.joined(separator: ", ")
    }

    @MainActor
    private func reload() async {
        isLoading = true
        errorText = nil
        do {
            switch config.kind {
            case .codexCLI:
                let loaded = CodexCLIModelListLoader.load().map {
                    RuntimeModelOption(id: $0.id, title: $0.title, subtitle: "Codex CLI", badge: nil, badgeColor: GatewayTheme.accentBlue, trailing: nil)
                }
                options = loaded
                errorText = loaded.isEmpty ? "未找到 Codex 模型缓存" : nil
                normalizeSelection(to: loaded.map(\.id))
            case .antigravityCLI:
                let loaded = AntigravityModelCatalog.models.map {
                    RuntimeModelOption(
                        id: $0.id,
                        title: $0.displayName ?? $0.id,
                        subtitle: "Antigravity CLI",
                        badge: nil,
                        badgeColor: GatewayTheme.accentGreen,
                        trailing: nil
                    )
                }
                options = loaded
                errorText = nil
                normalizeSelection(to: loaded.map(\.id))
            case .ollama:
                let loaded = try await OllamaModelListLoader.fetchOptions(baseURL: config.baseURL)
                options = loaded
                errorText = loaded.isEmpty ? "未返回模型" : nil
                normalizeSelection(to: loaded.map(\.id))
            default:
                options = []
                errorText = "该运行源不支持模型列表"
            }
        } catch {
            options = []
            errorText = error.localizedDescription
        }
        isLoading = false
    }

    private func normalizeSelection(to models: [String]) {
        guard !models.isEmpty else { return }
        let selectedSet = Set(selectedModels)
        let kept = models.filter { selectedSet.contains($0) }
        if kept.isEmpty {
            config.modelsText = models.joined(separator: ", ")
        } else {
            config.modelsText = kept.joined(separator: ", ")
        }
    }

    private func parseModelText(_ text: String) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in text.split(whereSeparator: { $0 == "," || $0 == "\n" || $0 == ";" }) {
            let model = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !model.isEmpty, seen.insert(model).inserted else { continue }
            result.append(model)
        }
        return result
    }
}

struct WorkspaceModelRow: View {
    let option: RuntimeModelOption
    let isSelected: Bool
    let isDisabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 17, weight: .regular))
                    .foregroundStyle(isSelected ? GatewayTheme.accent : GatewayTheme.textTertiary.opacity(0.72))
                    .frame(width: 20, height: 20)

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 7) {
                        Text(option.title)
                            .font(.system(size: 13, weight: .regular, design: .rounded))
                            .foregroundStyle(GatewayTheme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .layoutPriority(1)
                        if let badge = option.badge {
                            Text(badge)
                                .font(.system(size: 9, weight: .regular, design: .rounded))
                                .foregroundStyle(option.badgeColor)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(option.badgeColor.opacity(0.13), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        }
                    }
                    Text(option.subtitle)
                        .font(.system(size: 11, weight: .regular, design: .rounded))
                        .foregroundStyle(GatewayTheme.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
                if let trailing = option.trailing {
                    Text(trailing)
                        .font(.system(size: 11, weight: .regular, design: .rounded))
                        .foregroundStyle(GatewayTheme.textTertiary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 70, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(isSelected ? GatewayTheme.accentSubtle.opacity(0.46) : GatewayTheme.bgHover.opacity(0.22))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(isSelected ? GatewayTheme.accent.opacity(0.48) : GatewayTheme.borderSubtle, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.72 : 1)
    }
}

struct WorkspaceModelLoadingRow: View {
    var body: some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            Text("读取模型")
                .font(.system(size: 12, weight: .regular, design: .rounded))
                .foregroundStyle(GatewayTheme.textTertiary)
        }
        .frame(maxWidth: .infinity, minHeight: 58, alignment: .leading)
        .padding(.horizontal, 12)
        .background(GatewayTheme.bgElevated, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(GatewayTheme.borderSubtle, lineWidth: 1)
        )
    }
}
