import Foundation
import PhoneClawCore

// MARK: - Engine Lifecycle
//
// 从 AgentEngine 主文件提取的生命周期管理方法:
// - setup / loadSystemPrompt / config 应用
// - model reload
// - skill 查找与管理
// - session 生命周期 (new / load / delete)
// - cancel / retry / permissions

extension AgentEngine {

    // MARK: - Skill Loading

    func loadSkillEntries() {
        let definitions = skillRegistry.discoverSkills()
        self.skillEntries = definitions.map { SkillEntry(from: $0, registry: toolRegistry) }
    }

    func reloadSkills() {
        _ = skillRegistry.reloadAll()
        loadSkillEntries()
    }

    // MARK: - Skill 查找（文件驱动）

    func findSkillId(for name: String) -> String? {
        let resolvedName = skillRegistry.canonicalSkillId(for: name)
        if skillRegistry.getDefinition(resolvedName) != nil { return resolvedName }
        return skillRegistry.findSkillId(forTool: name)
    }

    func findDisplayName(for name: String) -> String {
        if let skillId = findSkillId(for: name),
           let def = skillRegistry.getDefinition(skillId) {
            return def.metadata.displayName
        }
        return name
    }

    func requiresTimeAnchor(forSkillId skillId: String) -> Bool {
        skillRegistry.getDefinition(skillId)?.metadata.requiresTimeAnchor == true
    }

    func requiresTimeAnchor(forSkillIds skillIds: [String]) -> Bool {
        skillIds.contains { requiresTimeAnchor(forSkillId: $0) }
    }

    func historyPolicy(forSkillOrToolName name: String) -> SkillHistoryPolicy? {
        let canonical = skillRegistry.canonicalSkillId(for: name)
        if let definition = skillRegistry.getDefinition(canonical) {
            return definition.metadata.history
        }
        if let skillId = skillRegistry.findSkillId(forTool: name),
           let definition = skillRegistry.getDefinition(skillId) {
            return definition.metadata.history
        }
        return nil
    }

    func handleLoadSkill(skillName: String) -> String? {
        let resolvedSkillName = skillRegistry.canonicalSkillId(for: skillName)
        guard skillRegistry.isSkillEnabled(resolvedSkillName) else {
            return nil
        }
        return skillRegistry.loadBody(skillId: resolvedSkillName)
    }

    func handleToolExecution(toolName: String, args: [String: Any]) async throws -> String {
        return try await toolRegistry.execute(name: toolName, args: args)
    }

    func handleToolExecutionCanonical(
        toolName: String,
        args: [String: Any]
    ) async throws -> CanonicalToolResult {
        try await toolRegistry.executeCanonical(name: toolName, args: args)
    }

    // MARK: - 初始化

    /// ConfigurationsView 的"Restore default"按钮使用。
    var defaultSystemPrompt: String { kDefaultSystemPrompt }

    func setup() {
        guard !didSetup else { return }
        didSetup = true

        installer.refreshInstallStates()
        reconcileSelectedModelIfUnavailable()
        applyModelSelection()
        loadSystemPrompt()       // 从 SYSPROMPT.md 注入 system prompt
        resetPromptPipelineState()
        messages = sessionStore.loadPersistedSessions()
        applySamplingConfig()
        // MTP 偏好需要在 coordinator.load() 之前同步 — coordinator 内部不管 MTP,
        // 但 inference.load() 读取这个设置来构造 engine.
        inference.setEnableSpeculativeDecoding(config.enableSpeculativeDecoding)

        let startupModelID = config.selectedModelID
        let hasRemoteBindings = !lan.bindings.all().isEmpty

        if startupModelID.hasPrefix("remote::") {
            if hasBoundRemoteModel(startupModelID) {
                startupTask = Task { [weak self] in
                    await self?.reconnectRemoteModelOnStartup(expectedModelID: startupModelID)
                }
            } else {
                log("[Model] selected remote model \(startupModelID) has no active Mac binding; waiting for user selection")
                if hasRemoteBindings {
                    startupTask = Task { [weak self] in
                        await self?.refreshRemoteModels()
                    }
                }
            }
        } else if selectedModelCanLoad() {
            let selectedModelID = config.selectedModelID
            let backend = startupAutoloadBackend(
                modelID: selectedModelID,
                preferredBackend: config.preferredBackend
            )
            startupTask = Task { [weak self] in
                guard let self else { return }
                // Coordinator handles: setPreferredBackend → inference.load
                // 同时维护 RuntimeSessionState: idle → loading → ready | failed
                do {
                    try await self.coordinator.load(
                        modelID: selectedModelID,
                        backend: backend
                    )
                } catch {
                    log("[Model] startup autoload failed: \(error.localizedDescription)")
                }
                if hasRemoteBindings {
                    await self.refreshRemoteModels()
                }
            }
        } else {
            log("[Model] selected model \(config.selectedModelID) is not installed; waiting for user selection/download")
            if hasRemoteBindings {
                startupTask = Task { [weak self] in
                    await self?.refreshRemoteModels()
                }
            }
        }
    }

    func reconnectRemoteModelOnStartup(expectedModelID: String) async {
        await refreshRemoteModels()

        // 若刷新期间用户已手动切模，或 refreshRemoteModels 已自动切到同机替代模型并触发 reloadModel，则不重复抢占。
        guard config.selectedModelID == expectedModelID else {
            return
        }
        guard selectedModelCanLoad() else {
            log("[Model] remote model \(expectedModelID) unavailable during startup reconnect; preserving selection")
            return
        }
        _ = applyModelSelection()
        guard shouldLoadRuntimeModel(expectedModelID) else {
            return
        }
        do {
            try await coordinator.load(
                modelID: expectedModelID,
                backend: config.preferredBackend
            )
            _ = catalog.select(modelID: expectedModelID)
        } catch {
            log("[Model] startup remote reconnect failed for \(expectedModelID): \(error.localizedDescription)")
        }
    }

    private func startupAutoloadBackend(modelID: String, preferredBackend: String) -> String {
        guard preferredBackend == "gpu",
              modelID == ModelDescriptor.gemma4E4B.id else {
            return preferredBackend
        }

        let fallbackBackend = "cpu"
        log("[Model] startup autoload uses CPU for \(modelID) to avoid E4B cold-start memory pressure (headroom=\(MemoryStats.headroomMB) MB)")
        return fallbackBackend
    }

    // MARK: - SYSPROMPT 注入

    /// 从 ApplicationSupport/PhoneClaw/SYSPROMPT.md 读取 system prompt。
    /// 文件不存在时自动写入 kDefaultSystemPrompt（供用户后续编辑）。
    /// 两种自动迁移:
    /// 1. 缺新占位符且仍有旧 `___SKILLS___` → 备份后覆盖
    /// 2. **Locale 不匹配**: 文件内容**字节相同于** zh/en 的 PromptLocale 默认,
    ///    但跟当前 locale 的默认不一致 → 备份后覆盖成当前 locale 默认. 这样
    ///    zh 设备装过 app 再切到 en, 或反过来, 会自动把未编辑的默认 prompt
    ///    换成当前语言; 用户手动编辑过的内容 (跟两种 default 都不一致)
    ///    不会被碰.
    func loadSystemPrompt() {
        let fm = FileManager.default
        guard let supportDir = fm.urls(for: .applicationSupportDirectory,
                                        in: .userDomainMask).first else { return }
        let dir  = supportDir.appendingPathComponent("PhoneClaw", isDirectory: true)
        let file = dir.appendingPathComponent("SYSPROMPT.md")

        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        if fm.fileExists(atPath: file.path),
           let content = try? String(contentsOf: file, encoding: .utf8),
           !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {

            // 旧版模板检测: 缺新占位符且仍然包含旧扁平占位符 → 备份后覆盖
            let hasDeviceOrContentPlaceholders = content.contains("___DEVICE_SKILLS___")
                || content.contains("___CONTENT_SKILLS___")
            let hasNetworkPlaceholder = content.contains("___NETWORK_SKILLS___")
            let hasNewPlaceholders = hasDeviceOrContentPlaceholders || hasNetworkPlaceholder
            let hasOldPlaceholder = content.contains("___SKILLS___")
            let looksLikeLegacyOfflineDefault = content.contains("你完全离线运行，不联网")
                || content.contains("You run entirely offline")

            // Locale-mismatch 检测: 内容恰好是 zh 或 en 的默认 prompt
            // (用户从未编辑过), 且跟当前 locale default 不一致 → 自动迁移。
            let current = kDefaultSystemPrompt
            let zhDefault = PromptLocale.zhHans.defaultSystemPromptAgent
            let enDefault = PromptLocale.en.defaultSystemPromptAgent
            let jaDefault = PromptLocale.ja.defaultSystemPromptAgent
            let isUnmodifiedDefault = (content == zhDefault) || (content == enDefault) || (content == jaDefault)
            let localeMismatch = isUnmodifiedDefault && (content != current)

            if !hasNetworkPlaceholder && hasDeviceOrContentPlaceholders && looksLikeLegacyOfflineDefault {
                let backup = dir.appendingPathComponent("SYSPROMPT.md.bak")
                try? fm.removeItem(at: backup)
                try? fm.moveItem(at: file, to: backup)
                try? current.write(to: file, atomically: true, encoding: .utf8)
                config.systemPrompt = current
                log("[Agent] SYSPROMPT migrated: 默认离线模板已备份到 SYSPROMPT.md.bak, 新联网搜索默认已写入")
            } else if !hasNewPlaceholders && hasOldPlaceholder {
                let backup = dir.appendingPathComponent("SYSPROMPT.md.bak")
                try? fm.removeItem(at: backup)
                try? fm.moveItem(at: file, to: backup)
                try? current.write(to: file, atomically: true, encoding: .utf8)
                config.systemPrompt = current
                log("[Agent] SYSPROMPT migrated: 旧模板已备份到 SYSPROMPT.md.bak, 新默认已写入")
            } else if localeMismatch {
                let backup = dir.appendingPathComponent("SYSPROMPT.md.bak")
                try? fm.removeItem(at: backup)
                try? fm.moveItem(at: file, to: backup)
                try? current.write(to: file, atomically: true, encoding: .utf8)
                config.systemPrompt = current
                log("[Agent] SYSPROMPT locale migrated to \(LanguageService.shared.current.resolved.rawValue), 旧文件备份到 SYSPROMPT.md.bak")
            } else {
                config.systemPrompt = content
                log("[Agent] SYSPROMPT loaded (\(content.count) chars)")
            }
        } else {
            try? kDefaultSystemPrompt.write(to: file, atomically: true, encoding: .utf8)
            config.systemPrompt = kDefaultSystemPrompt
            log("[Agent] SYSPROMPT not found — default written to \(file.path)")
        }
    }

    func applySamplingConfig() {
        inference.samplingTopK = config.topK
        inference.samplingTopP = Float(config.topP)
        inference.samplingTemperature = Float(config.temperature)
        inference.maxOutputTokens = config.maxTokens
        userDefaults.set(
            config.enableThinking,
            forKey: ModelConfig.enableThinkingDefaultsKey
        )
    }

    @discardableResult
    func applyModelSelection() -> Bool {
        userDefaults.set(
            config.selectedModelID,
            forKey: ModelConfig.selectedModelDefaultsKey
        )
        return catalog.select(modelID: config.selectedModelID)
    }

    func selectedModelCanLoad() -> Bool {
        modelCanLoad(config.selectedModelID)
    }

    func modelCanLoad(_ modelID: String) -> Bool {
        guard let model = availableModels.first(where: { $0.id == modelID }) else {
            return false
        }
        return modelHasRunnableArtifact(model)
    }

    func modelLoadRiskMessage(for modelID: String) -> String? {
        guard let model = availableModels.first(where: { $0.id == modelID }),
              modelHasRunnableArtifact(model) else {
            return nil
        }
        return RuntimeMemoryAdmission.rejectionMessage(
            for: model,
            context: .loadText,
            currentlyLoadedModel: activeRuntimeModelDescriptor()
        )
    }

    func runtimeMemoryRiskMessage(
        for modelID: String,
        context: RuntimeMemoryAdmissionContext
    ) -> String? {
        guard let model = availableModels.first(where: { $0.id == modelID }),
              modelHasRunnableArtifact(model) else {
            return nil
        }
        return RuntimeMemoryAdmission.rejectionMessage(
            for: model,
            context: context,
            currentlyLoadedModel: activeRuntimeModelDescriptor()
        )
    }

    func installedModelID(preferredIDs: [String?]) -> String? {
        for modelID in preferredIDs.compactMap({ $0 }) {
            guard let model = availableModels.first(where: { $0.id == modelID }) else {
                continue
            }
            guard modelCanLoad(model.id) else {
                continue
            }
            return model.id
        }

        return availableModels.first { model in
            modelCanBeAutoSelected(model)
        }?.id
    }

    private func modelHasRunnableArtifact(_ model: ModelDescriptor) -> Bool {
        if !model.requiresLocalArtifact {
            return true
        }
        return installer.artifactPath(for: model) != nil
    }

    private func modelCanBeAutoSelected(_ model: ModelDescriptor) -> Bool {
        guard model.artifactKind != .foundationModels else {
            return false
        }
        return modelCanLoad(model.id)
    }

    func remoteMacID(from modelID: String) -> String? {
        let parts = modelID.components(separatedBy: "::")
        guard parts.count == 3,
              parts[0] == "remote",
              !parts[1].isEmpty,
              !parts[2].isEmpty else {
            return nil
        }
        return parts[1]
    }

    func hasBoundRemoteModel(_ modelID: String) -> Bool {
        guard let macID = remoteMacID(from: modelID) else {
            return false
        }
        return lan.bindings.binding(macID: macID) != nil
    }

    @discardableResult
    func reconcileSelectedModelIfUnavailable(refreshInstallStates: Bool = false) -> Bool {
        if refreshInstallStates {
            installer.refreshInstallStates()
        }

        if let currentModel = availableModels.first(where: { $0.id == config.selectedModelID }),
           modelCanLoad(currentModel.id) {
            _ = catalog.select(modelID: currentModel.id)
            return false
        }

        // 冷启动阶段远程模型目录尚未从 Mac 网关拉取，只要对应 Mac 绑定仍存在，就必须保留用户选择，
        // 避免误判为未安装并静默覆写回本地模型。
        if hasBoundRemoteModel(config.selectedModelID) {
            _ = catalog.select(modelID: config.selectedModelID)
            return false
        }

        guard let resolvedModelID = installedModelID(preferredIDs: [catalog.loadedModel?.id, config.selectedModelID]) else {
            _ = catalog.select(modelID: config.selectedModelID)
            return false
        }

        guard resolvedModelID != config.selectedModelID else {
            _ = catalog.select(modelID: resolvedModelID)
            return false
        }

        config.selectedModelID = resolvedModelID
        userDefaults.set(
            resolvedModelID,
            forKey: ModelConfig.selectedModelDefaultsKey
        )
        _ = catalog.select(modelID: resolvedModelID)
        return true
    }

    enum ModelSwitchOutcome: Equatable {
        case unchanged
        case started
        case rejected(message: String)
    }

    /// 原子切换模型并触发重载：同步拦截（未安装/内存风险）与异步加载失败均自动回滚 selectedModelID，
    /// 杜绝 UI 选中态与真实运行模型分裂（修复 P1-35）。
    @discardableResult
    func selectAndReloadModel(modelID: String) -> ModelSwitchOutcome {
        let previousModelID = config.selectedModelID
        let previousCatalogID = catalog.selectedModel.id
        if modelID == previousModelID {
            let activeMatches = coordinator.sessionState.activeModelID == modelID && isModelLoaded
            if activeMatches {
                return .unchanged
            }
            if !shouldLoadRuntimeModel(modelID) {
                return .unchanged
            }
        }

        if let risk = modelLoadRiskMessage(for: modelID) {
            return .rejected(message: risk)
        }
        guard modelCanLoad(modelID) else {
            return .rejected(
                message: tr(
                    "当前模型暂时无法加载",
                    "This model cannot be loaded right now",
                    "現在このモデルを読み込めません"
                )
            )
        }

        config.selectedModelID = modelID
        let didStartReload = reloadModel(rollbackModelIDOnFailure: previousModelID)
        guard didStartReload else {
            let failureReason = modelLoadRiskMessage(for: modelID) ?? tr(
                "当前模型暂时无法加载",
                "This model cannot be loaded right now",
                "現在このモデルを読み込めません"
            )
            config.selectedModelID = previousModelID
            _ = catalog.select(modelID: previousCatalogID)
            return .rejected(message: failureReason)
        }
        return .started
    }

    @discardableResult
    func reloadModel(rollbackModelIDOnFailure: String? = nil) -> Bool {
        let requestedModelID = config.selectedModelID
        if rollbackModelIDOnFailure == nil {
            reconcileSelectedModelIfUnavailable(refreshInstallStates: true)
        } else {
            installer.refreshInstallStates()
        }
        let selectedModelID = config.selectedModelID
        let backend = config.preferredBackend
        let speculative = config.enableSpeculativeDecoding
        guard modelCanLoad(selectedModelID) else {
            if let risk = modelLoadRiskMessage(for: selectedModelID) {
                log("[Model] reload skipped: \(risk)")
            } else {
                log("[Model] reload skipped: \(selectedModelID) is not installed")
            }
            if let rollback = rollbackModelIDOnFailure, rollback != selectedModelID {
                config.selectedModelID = rollback
                _ = catalog.select(modelID: rollback)
            }
            return false
        }
        if let risk = modelLoadRiskMessage(for: selectedModelID) {
            log("[Model] reload skipped: \(risk)")
            if let rollback = rollbackModelIDOnFailure, rollback != selectedModelID {
                config.selectedModelID = rollback
                _ = catalog.select(modelID: rollback)
            }
            return false
        }
        if rollbackModelIDOnFailure != nil && selectedModelID != requestedModelID {
            if let rollback = rollbackModelIDOnFailure {
                config.selectedModelID = rollback
                _ = catalog.select(modelID: rollback)
            }
            return false
        }

        modelReloadGeneration &+= 1
        let generation = modelReloadGeneration
        let pendingStartupTask = startupTask
        let previousReloadTask = activeModelReloadTask
        let reloadTask = Task { [weak self] in
            if let pendingStartupTask {
                await pendingStartupTask.value
            }
            if let previousReloadTask {
                await previousReloadTask.value
            }
            guard let self, self.modelReloadGeneration == generation else { return }
            if self.hasActiveGeneration {
                _ = await self.cancelActiveGenerationAndWait()
            }
            guard self.modelReloadGeneration == generation else { return }
            self.isProcessing = false
            let priorLoadedModelID = self.coordinator.sessionState.activeModelID
            let priorLoadedBackend = self.coordinator.activePrimaryBackend ?? backend
            // MTP 偏好需要在 coordinator.load() 之前同步 — coordinator 内部不管 MTP,
            // 但 inference.load() 读取这个设置来构造 engine.
            self.inference.setEnableSpeculativeDecoding(speculative)
            // Coordinator handles: unload (if needed) → setPreferredBackend → load
            // 同时维护 RuntimeSessionState 状态机转移.
            do {
                try await self.coordinator.load(
                    modelID: selectedModelID,
                    backend: backend
                )
                guard self.modelReloadGeneration == generation else { return }
                _ = self.catalog.select(modelID: selectedModelID)
                // 只在运行时真实加载成功后持久化，避免内存类拒绝或 load throw
                // 静默改写用户下次启动的模型选择。
                self.userDefaults.set(
                    selectedModelID,
                    forKey: ModelConfig.selectedModelDefaultsKey
                )
                self.userDefaults.set(
                    backend,
                    forKey: ModelConfig.preferredBackendDefaultsKey
                )
                self.userDefaults.set(
                    speculative,
                    forKey: ModelConfig.enableSpeculativeDecodingDefaultsKey
                )
            } catch {
                log("[Model] reload failed: \(error.localizedDescription)")
                if self.modelReloadGeneration == generation,
                   let rollback = rollbackModelIDOnFailure,
                   rollback != selectedModelID {
                    self.config.selectedModelID = rollback
                    _ = self.catalog.select(modelID: rollback)
                    // coordinator.load() 在尝试加载新模型前已卸载旧模型；若旧模型原本处于已加载状态，
                    // 必须真正恢复加载回 .ready，防止 UI 显示回滚选中但运行时永久卡在 .failed。
                    if priorLoadedModelID == rollback,
                       self.modelCanLoad(rollback),
                       !self.isModelLoaded {
                        do {
                            try await self.coordinator.load(
                                modelID: rollback,
                                backend: priorLoadedBackend
                            )
                            if self.modelReloadGeneration == generation {
                                _ = self.catalog.select(modelID: rollback)
                            }
                        } catch {
                            log("[Model] rollback reload of \(rollback) failed: \(error.localizedDescription)")
                        }
                    }
                }
            }
            if self.modelReloadGeneration == generation {
                self.activeModelReloadTask = nil
            }
        }
        activeModelReloadTask = reloadTask
        return true
    }

    func loadSelectedModelIfInstalled(refreshInstallStates: Bool = true) {
        if refreshInstallStates {
            installer.refreshInstallStates()
        }

        let selectedModelID = config.selectedModelID
        guard !selectedModelID.hasPrefix("remote::"),
              let selectedModel = availableModels.first(where: { $0.id == selectedModelID }),
              installer.artifactPath(for: selectedModel) != nil,
              shouldLoadRuntimeModel(selectedModelID) else {
            return
        }

        reloadModel()
    }

    private func shouldLoadRuntimeModel(_ modelID: String) -> Bool {
        switch coordinator.sessionState {
        case .idle, .failed:
            return true
        case .ready(let activeModelID, _), .generating(let activeModelID, _):
            return activeModelID != modelID
        case .loading, .switching, .unloading:
            return false
        }
    }

    private func activeRuntimeModelDescriptor() -> ModelDescriptor? {
        let activeModelID = coordinator.sessionState.activeModelID ?? catalog.loadedModel?.id
        guard let activeModelID else { return nil }
        return availableModels.first(where: { $0.id == activeModelID })
    }

    func removeModel(_ model: ModelDescriptor) async {
        let wasRuntimeModel = coordinator.sessionState.activeModelID == model.id
            || catalog.loadedModel?.id == model.id

        if wasRuntimeModel {
            isProcessing = false
            let unloadResult = await coordinator.unload()
            guard unloadResult.canRemoveRuntimeFiles else {
                log("[Model] remove \(model.id) deferred: runtime unload result=\(unloadResult)")
                return
            }
            catalog.markUnloaded()
        }

        do {
            try installer.remove(model: model)
        } catch {
            log("[Model] remove \(model.id) failed: \(error.localizedDescription)")
        }

        installer.refreshInstallStates()

        if config.selectedModelID == model.id || catalog.selectedModel.id == model.id {
            _ = reconcileSelectedModelIfUnavailable()
        }
    }

    // MARK: - Permissions

    func permissionStatuses() -> [AppPermissionKind: AppPermissionStatus] {
        toolRegistry.allPermissionStatuses()
    }

    func requestPermission(_ kind: AppPermissionKind) async -> AppPermissionStatus {
        do {
            _ = try await toolRegistry.requestAccess(for: kind)
        } catch {
            log("[Permission] \(kind.rawValue) request failed: \(error.localizedDescription)")
        }
        return toolRegistry.authorizationStatus(for: kind)
    }

    // MARK: - Session Lifecycle

    func clearMessages() {
        startNewSession()
    }

    var hasActiveTransaction: Bool {
        guard let txn = coordinator.currentTransaction else { return false }
        return !txn.isTerminal
    }

    var hasActiveGeneration: Bool {
        isProcessing || isModelGenerating || inference.isGenerating || hasActiveTransaction
    }

    @discardableResult
    func cancelActiveGenerationAndWait() async -> ModelRuntimeCoordinator.CancelGenerationResult {
        guard hasActiveGeneration else {
            return .noActiveTransaction
        }

        // 1. Mark transaction as cancelling BEFORE cancelling consumer/backend,
        //    so onComplete → finishTurn() sees .cancelling (not .streaming).
        let coordinatorWillCancelBackend: Bool
        if let txn = coordinator.currentTransaction, !txn.isTerminal {
            txn.cancel()
            coordinatorWillCancelBackend = txn.didBeginStreaming && inference.isGenerating
        } else {
            coordinatorWillCancelBackend = false
        }

        // 2. Signal inference to stop producing tokens and propagate cancellation to active tasks/consumers.
        //    若 coordinator.cancelCurrentGeneration() 将在同一 MainActor 回合内同步触发 backend.cancel()，
        //    则不再重复调用一次 inference.cancel()。
        if !coordinatorWillCancelBackend {
            inference.cancel()
        }
        activeTurnTask?.cancel()
        activeTurnTask = nil
        activeStreamConsumerTask?.cancel()
        activeStreamConsumerTask = nil

        // 3. Immediate UI cleanup — isProcessing = false is NOT via finishTurn()
        //    because the coordinator's async cancel manages the state transition.
        isProcessing = false

        if let lastAssistant = messages.lastIndex(where: { $0.role == .assistant }) {
            let content = messages[lastAssistant].content.replacingOccurrences(of: "▍", with: "")
            messages[lastAssistant].update(content: content)
        }

        // 4. Await stream termination → reset KV safely.
        //    Callers that need to start another runtime must consume the outcome.
        let cancelledTurnContext = activeTurnContext
        let result = await coordinator.cancelCurrentGeneration()
        if cancelledTurnContext == nil
            || activeTurnContext?.transactionID == cancelledTurnContext?.transactionID {
            activeTurnContext = nil
        }

        log("[Agent] Generation cancelled")
        return result
    }

    func cancelActiveGeneration() {
        guard hasActiveGeneration else { return }

        // 1. Mark transaction as cancelling BEFORE cancelling consumer/backend,
        //    so onComplete → finishTurn() sees .cancelling (not .streaming).
        if let txn = coordinator.currentTransaction, !txn.isTerminal {
            txn.cancel()
        }

        // 2. Signal inference to stop producing tokens immediately before async coordinator cleanup.
        inference.cancel()
        activeTurnTask?.cancel()
        activeTurnTask = nil
        activeStreamConsumerTask?.cancel()
        activeStreamConsumerTask = nil

        // 3. Immediate UI cleanup — isProcessing = false is NOT via finishTurn()
        //    because the coordinator's async cancel manages the state transition.
        isProcessing = false

        if let lastAssistant = messages.lastIndex(where: { $0.role == .assistant }) {
            let content = messages[lastAssistant].content.replacingOccurrences(of: "▍", with: "")
            messages[lastAssistant].update(content: content)
        }

        // 4. Async: wait for stream termination → reset KV safely.
        //    coordinator.cancelCurrentGeneration() handles the full cancel lifecycle:
        //    await txn.termination → resetKVSession() → transition to .ready.
        let cancelledTurnContext = activeTurnContext
        Task { [weak self] in
            await self?.coordinator.cancelCurrentGeneration()
            await MainActor.run {
                guard let self else { return }
                if cancelledTurnContext == nil
                    || self.activeTurnContext?.transactionID == cancelledTurnContext?.transactionID {
                    self.activeTurnContext = nil
                }
            }
        }

        log("[Agent] Generation cancelled")
    }

    /// 串行收敛旧生成事务后再回退多模态/重置 KV，防止会话切换绕过 ModelRuntimeCoordinator 并发改写 KV（修复 P1-14）。
    private func resetRuntimeContextForSessionTransition(expectedSessionID: UUID) {
        let needsCancelDrain = hasActiveGeneration
        if needsCancelDrain {
            if let txn = coordinator.currentTransaction, !txn.isTerminal {
                txn.cancel()
            }
            inference.cancel()
            activeTurnTask?.cancel()
            activeTurnTask = nil
            activeStreamConsumerTask?.cancel()
            activeStreamConsumerTask = nil
            isProcessing = false
        }
        let cancelledTurnContext = activeTurnContext
        Task { @MainActor [weak self] in
            guard let self else { return }
            if needsCancelDrain {
                let result = await self.coordinator.cancelCurrentGeneration()
                if cancelledTurnContext == nil
                    || self.activeTurnContext?.transactionID == cancelledTurnContext?.transactionID {
                    self.activeTurnContext = nil
                }
                guard result.canStartNewRuntime else { return }
            }
            guard self.sessionStore.currentSessionID == expectedSessionID,
                  !self.hasActiveGeneration else {
                return
            }
            // 若上一个会话发过图/音频导致 sticky 到 multimodal，新/切会话默认回 text-only 释放显存。
            await self.inference.revertToTextOnly()
            guard self.sessionStore.currentSessionID == expectedSessionID,
                  !self.hasActiveGeneration else {
                return
            }
            await self.inference.resetKVSession()
        }
    }

    func startNewSession() {
        flushPendingStreamingMessageContentUpdates()
        sessionStore.flushPendingSave(messages: messagesForPersistence())
        resetPromptPipelineState()
        clearRecentImageFollowUpContexts()
        _ = sessionStore.newSession()
        let nextSessionID = sessionStore.currentSessionID
        messages = []
        resetRuntimeContextForSessionTransition(expectedSessionID: nextSessionID)
    }

    func loadSession(id: UUID) {
        guard id != sessionStore.currentSessionID || messages.isEmpty else { return }
        flushPendingStreamingMessageContentUpdates()
        sessionStore.flushPendingSave(messages: messagesForPersistence())
        guard let restoredMessages = sessionStore.switchToSession(id: id) else { return }
        let nextSessionID = sessionStore.currentSessionID
        resetPromptPipelineState()
        clearRecentImageFollowUpContexts()
        messages = restoredMessages
        resetRuntimeContextForSessionTransition(expectedSessionID: nextSessionID)
    }

    func deleteSession(id: UUID) {
        let deletingCurrentSession = id == sessionStore.currentSessionID
        if deletingCurrentSession {
            flushPendingStreamingMessageContentUpdates()
            sessionStore.flushPendingSave(messages: messagesForPersistence())
        }
        if let switchResult = sessionStore.deleteSession(id: id) {
            let nextSessionID = sessionStore.currentSessionID
            resetPromptPipelineState()
            clearRecentImageFollowUpContexts()
            messages = switchResult
            resetRuntimeContextForSessionTransition(expectedSessionID: nextSessionID)
        }
    }

    func flushPendingSessionSave() {
        flushPendingStreamingMessageContentUpdates()
        sessionStore.flushPendingSave(messages: messagesForPersistence())
    }

    func setAllSkills(enabled: Bool) {
        let ids = skillRegistry.discoverSkills().map(\.id)
        for id in ids {
            skillRegistry.setEnabled(id, enabled: enabled)
        }
        loadSkillEntries()
    }

    func setSkill(id: String, enabled: Bool) {
        let canonicalID = skillRegistry.canonicalSkillId(for: id)
        skillRegistry.setEnabled(canonicalID, enabled: enabled)
        let resolvedEnabled = skillRegistry.isSkillEnabled(canonicalID)
        if let index = skillEntries.firstIndex(where: { $0.id == canonicalID }) {
            skillEntries[index].isEnabled = resolvedEnabled
        } else {
            loadSkillEntries()
        }
    }

    // MARK: - 重试

    /// 重试最后一轮用户输入。直接复用已持久化的附件数据，不重新编码。
    func retryLastResponse() async {
        guard !isProcessing, inference.isLoaded else { return }
        guard let lastUserIndex = messages.lastIndex(where: { $0.role == .user }) else { return }
        let userMsg = messages[lastUserIndex]
        // 含音频的轮次不支持重试（AudioCaptureSnapshot 是一次性数据，无法从 WAV 反向构造）
        guard userMsg.audios.isEmpty else { return }

        let text = userMsg.content
        let imageAttachments = userMsg.images
        // 截断：移除该用户消息及之后所有消息
        messages.removeSubrange(lastUserIndex...)
        resetPromptPipelineState()
        // 重试时: 如果要 replay 的消息没有图 (纯文本重试), 先释放多模态 encoder
        // 回 text-only. 有图则保持当前 engine 状态 — 反正下面 processInput 会通过
        // generateMultimodal 走 ensureEngineMode(.multimodal) 升级.
        if imageAttachments.isEmpty {
            await inference.revertToTextOnly()
        }
        await inference.resetKVSession()
        // 重新走 processInput，复用已持久化的 ChatImageAttachment，避免二次 JPEG 编码
        await processInput(text, replayImageAttachments: imageAttachments)
    }
}
