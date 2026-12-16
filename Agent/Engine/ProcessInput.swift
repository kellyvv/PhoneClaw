import CoreImage
import Foundation
import PhoneClawCore

// MARK: - Process Input
//
// 核心推理入口: processInput 处理用户输入 (文本/图像/音频),
// 通过 prompt pipeline 构建完整 prompt 后调用 inference 流式生成。
// 包含: 输入规范化, image follow-up 路由, skill 匹配,
// prompt 构建, 上下文预算裁剪, 多模态/文本/planner 三条路径。

extension AgentEngine {

    func processInput(
        _ text: String,
        images: [PlatformImage] = [],
        audio: AudioCaptureSnapshot? = nil,
        replayImageAttachments: [ChatImageAttachment]? = nil,
        attachReplayImagesToMessage: Bool = true,
        forcedContextAct: DialogueAct? = nil
    ) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayText = trimmed
        let inputAttachments = images.compactMap(ChatImageAttachment.init(image:))
        let displayAttachments = replayImageAttachments != nil && !attachReplayImagesToMessage
            ? inputAttachments
            : (replayImageAttachments ?? inputAttachments)
        var promptAttachments = replayImageAttachments ?? inputAttachments
        let audioClips = audio.flatMap(ChatAudioAttachment.init(snapshot:)).map { [$0] } ?? []
        let audioInput = audio.map(AudioInput.from(snapshot:))
        let normalizedText: String
        if trimmed.isEmpty, !promptAttachments.isEmpty {
            normalizedText = PromptLocale.current.describeImagePromptFallback
        } else if audio != nil {
            // 有音频就无脑前缀 anchor — E2B/E4B 小模型会把 "这是什么？" 之类短 prompt
            // 当成问它自己, 给出 Gemma 自我介绍模板. 空 text 补一个默认意图作为填充,
            // 不再分两个音频分支。偶尔出现的 "关于这段音频：请转写音频" 式轻微冗余可
            // 接受, 胜过维护一套硬编 anchor 词表。
            let intent = trimmed.isEmpty ? PromptLocale.current.transcribeAudioIntentFallback : trimmed
            normalizedText = String(format: PromptLocale.current.audioContextFormat, intent)
        } else {
            normalizedText = trimmed
        }
        guard !normalizedText.isEmpty || !promptAttachments.isEmpty || audioInput != nil else { return }
        let turnID = UUID()
        let turnSessionID = sessionStore.currentSessionID
        let isFirstMessage = messages.isEmpty
        if isProcessing {
            recordTurnRejected(
                turnID: turnID,
                sessionID: turnSessionID,
                reason: "is_processing",
                isFirstMessage: isFirstMessage
            )
            appendGenerationBusyMessage()
            return
        }

        let currentUserMessage = ChatMessage(
            role: .user,
            content: displayText,
            images: displayAttachments,
            audios: audioClips
        )
        messages.append(currentUserMessage)

        isProcessing = true
        lastTurnRawModelOutputs.removeAll()
        lastTurnPromptDiagnostics.removeAll()
        lastTurnStreamingPrompt = nil
        guard let turnContext = await beginGenerationTracking(
            turnID: turnID,
            sessionID: turnSessionID,
            userMessageID: currentUserMessage.id,
            isFirstMessage: isFirstMessage
        ) else {
            appendGenerationRejectedMessage()
            isProcessing = false
            return
        }

        var requiresMultimodal = !promptAttachments.isEmpty || audioInput != nil
        if !requiresMultimodal,
           await handlePendingDestructiveConfirmationIfApplicable(
               userText: normalizedText,
               turnContext: turnContext
           ) {
            return
        }
        var imageFollowUpBridgeSummary: String?
        var forceImageFollowUpTextPrompt = false
        let pendingImageFollowUpContext = !requiresMultimodal ? latestActiveImageFollowUpContext() : nil
        var earlyAssistantPlaceholderIndex: Int?
        if pendingImageFollowUpContext != nil {
            messages.append(ChatMessage(role: .assistant, content: "▍"))
            earlyAssistantPlaceholderIndex = messages.count - 1
        }
        if !requiresMultimodal,
           let recentImageContext = pendingImageFollowUpContext {
            let followUpRoute = await classifyImageFollowUpRoute(
                assistantSummary: recentImageContext.assistantSummary,
                userQuestion: normalizedText
            )
            guard shouldContinuePreStreamingTurn(turnContext) else {
                abortPreStreamingTurn(turnContext, earlyPlaceholderIndex: earlyAssistantPlaceholderIndex, reason: "pre_streaming_image_follow_up_abandoned")
                return
            }
            switch followUpRoute {
            case .reMultimodal:
                promptAttachments = recentImageContext.attachments
                requiresMultimodal = true
                log("[ImageFollowUp] route=re_multimodal")
            case .imageText:
                imageFollowUpBridgeSummary = recentImageContext.assistantSummary
                forceImageFollowUpTextPrompt = true
                log("[ImageFollowUp] route=image_text")
            case .normalText:
                log("[ImageFollowUp] route=normal_text")
            }
            consumeActiveImageFollowUpContext()
        }

        applySamplingConfig()

        var matchedSkillIdsForTurn = requiresMultimodal
            ? []
            : matchedSkillIds(for: normalizedText, allowSticky: false)
        if !matchedSkillIdsForTurn.isEmpty {
            log("[SkillRouter] source=trigger action=useSkill selected=\(matchedSkillIdsForTurn.joined(separator: ",")) reason=trigger_match")
        }
        var guardedRouteDecision: GuardedSkillRouteDecision?
        if !requiresMultimodal, matchedSkillIdsForTurn.isEmpty {
            guardedRouteDecision = guardedSkillRouteDecision(for: normalizedText)
            if guardedRouteDecision?.action == .useSkill,
               let skillID = guardedRouteDecision?.skillID {
                matchedSkillIdsForTurn = [skillID]
            }
        }
        let guardedRouteBlocksModelIntent = guardedRouteDecision?.action == .answerDirectly
        var ios27RouteDecision: GuardedSkillRouteDecision?
        if !requiresMultimodal, matchedSkillIdsForTurn.isEmpty, !guardedRouteBlocksModelIntent {
            ios27RouteDecision = await ios27FoundationSkillRouteDecision(for: normalizedText)
            guard shouldContinuePreStreamingTurn(turnContext) else {
                abortPreStreamingTurn(turnContext, earlyPlaceholderIndex: earlyAssistantPlaceholderIndex, reason: "pre_streaming_ios27_route_abandoned")
                return
            }
            if ios27RouteDecision?.action == .useSkill,
               let skillID = ios27RouteDecision?.skillID {
                matchedSkillIdsForTurn = [skillID]
            }
        }
        let ios27RouteBlocksModelIntent = ios27RouteDecision?.action == .answerDirectly
        let activeKVConversation = inference.kvSessionActive && inference.sessionHasContext
        let shouldAttemptModelIntent = GuardedSkillRouter.shouldAttemptModelIntentProbe(
            userQuestion: normalizedText,
            kvSessionActive: inference.kvSessionActive,
            sessionHasContext: inference.sessionHasContext
        )
        if !requiresMultimodal,
           matchedSkillIdsForTurn.isEmpty,
           !guardedRouteBlocksModelIntent,
           !ios27RouteBlocksModelIntent {
            if shouldAttemptModelIntent {
                matchedSkillIdsForTurn = await modelIntentRoutedSkillIds(for: normalizedText)
                guard shouldContinuePreStreamingTurn(turnContext) else {
                    abortPreStreamingTurn(turnContext, earlyPlaceholderIndex: earlyAssistantPlaceholderIndex, reason: "pre_streaming_intent_route_abandoned")
                    return
                }
            } else if activeKVConversation {
                log("[SkillRouter] source=kv_guard action=answerDirectly selected=none reason=bypass_model_intent_probe_preserve_kv")
            }
        }
        var allowPreloadedSkillFallbackForTurn = !matchedSkillIdsForTurn.isEmpty
        var forcedToolNameForTurn: String?
        var suppressStickySkillRoutingForTurn = false
        if !requiresMultimodal,
           !forceImageFollowUpTextPrompt,
           let previousArtifact = latestPriorContextArtifact() {
            let refreshablePreviousToolArtifact = latestRefreshablePriorToolArtifact()
            let previousSkillId = previousArtifact.skillId ?? refreshablePreviousToolArtifact?.skillId
            let previousToolName = previousArtifact.toolName ?? refreshablePreviousToolArtifact?.toolName ?? ""
            let previousSupportsRefresh = previousArtifact.supportsRefresh
                || refreshablePreviousToolArtifact?.supportsRefresh == true
            let routesToPreviousSkill = previousSkillId.map { matchedSkillIdsForTurn.contains($0) } == true
                || (!previousToolName.isEmpty && matchedSkillIdsForTurn.contains(previousToolName))
            let stickySkillId = matchedSkillIdsForTurn.isEmpty ? recentActiveSkillId() : nil
            let baseShouldClassifyAgainstPrevious =
                forcedContextAct != nil || routesToPreviousSkill || stickySkillId != nil || matchedSkillIdsForTurn.isEmpty
            let shouldClassifyAgainstPrevious = baseShouldClassifyAgainstPrevious
                && GuardedSkillRouter.shouldClassifyContextArtifactInActiveConversation(
                    userQuestion: normalizedText,
                    artifactKind: previousArtifact.kind,
                    artifactSupportsRefresh: previousSupportsRefresh,
                    hasForcedContextAct: forcedContextAct != nil,
                    hasMatchedSkills: !matchedSkillIdsForTurn.isEmpty,
                    hasStickySkill: stickySkillId != nil,
                    kvSessionActive: inference.kvSessionActive,
                    sessionHasContext: inference.sessionHasContext
                )
            if shouldClassifyAgainstPrevious {
                let decision = await classifyContextOperation(
                    userQuestion: normalizedText,
                    artifact: previousArtifact,
                    forcedAct: forcedContextAct
                )
                guard shouldContinuePreStreamingTurn(turnContext) else {
                    abortPreStreamingTurn(turnContext, earlyPlaceholderIndex: earlyAssistantPlaceholderIndex, reason: "pre_streaming_context_classify_abandoned")
                    return
                }
                if let decision {
                    if decision.blocksToolExecution {
                        switch decision.act {
                        case .verifyLastResult, .explainLastResult, .clarifyLastResult, .elaborateLastResult, .transformLastResult:
                            removeEarlyPlaceholderIfUnused(earlyAssistantPlaceholderIndex)
                            self.lastTurnMatchedSkillIds = []
                            await answerFromPriorContextArtifact(
                                userQuestion: normalizedText,
                                artifact: previousArtifact,
                                decision: decision,
                                turnContext: turnContext
                            )
                            return
                        case .cancelOrReject, .chitchat:
                            suppressStickySkillRoutingForTurn = true
                        case .newTask, .continueTask, .correctParameters, .refreshResult:
                            break
                        }
                    }

                    if matchedSkillIdsForTurn.isEmpty,
                       decision.targetPreviousResult,
                       decision.act.allowsToolExecution,
                       previousSupportsRefresh,
                       let previousSkillId {
                        matchedSkillIdsForTurn = [previousSkillId]
                        allowPreloadedSkillFallbackForTurn = true
                    }
                    if decision.targetPreviousResult,
                       (decision.act == .correctParameters || decision.act == .refreshResult),
                       previousSupportsRefresh,
                       !previousToolName.isEmpty {
                        forcedToolNameForTurn = previousToolName
                    }
                }
                if matchedSkillIdsForTurn.isEmpty,
                   !suppressStickySkillRoutingForTurn,
                   let stickySkillId {
                    matchedSkillIdsForTurn = [stickySkillId]
                    allowPreloadedSkillFallbackForTurn = true
                    if stickySkillId == previousSkillId,
                       previousSupportsRefresh,
                       !previousToolName.isEmpty {
                        forcedToolNameForTurn = previousToolName
                    }
                }
            }
        } else if !requiresMultimodal,
                  matchedSkillIdsForTurn.isEmpty,
                  let stickySkillId = recentActiveSkillId() {
            matchedSkillIdsForTurn = [stickySkillId]
            allowPreloadedSkillFallbackForTurn = true
        }
        // 暴露给 CLI harness (ScenarioRunner) 做断言. iOS UI 不读, 0 行为影响.
        self.lastTurnMatchedSkillIds = matchedSkillIdsForTurn
        if activityEventSink != nil,
           !requiresMultimodal,
           let acceptedSkillID = matchedSkillIdsForTurn.first {
            await publishSkillActivityEvent(
                skillID: acceptedSkillID,
                skillName: findDisplayName(for: acceptedSkillID),
                toolName: nil,
                phase: .accepted
            )
        }
        // T2 (2026-04-17): 把 Planner 入口从 matched>=2 降到 matched>=1.
        //
        // 动机: Router 的 substring trigger 命中存在大量边界 fail (e.g. 用户说
        // "评审会"但 trigger 是"会议", 用户说"查王总电话"但 trigger 是"查电话"),
        // 漏掉一个 skill → planner 没被触发 → 多 skill 任务退化成单 skill agent 路径,
        // T2c-revert (2026-04-17): 恢复 matched>=2 门槛.
        //
        // T2c 把门槛从 >=2 改成 >=1, 让 Selection LLM 每轮都跑.
        // 真机验证: Selection 每次 ~1400 tok 全量 prefill (KV hit 4-6%),
        // E4B 稳态 headroom ~1000-1200 MB, 多轮必崩 (jetsam).
        // 且 Selection 实际表现: matched=1 返回同一个 skill (白跑),
        // matched=2 返回子集 (比 Router 更差). 收益 < 0, 风险 = jetsam.
        //
        // 回到 >=2: 单 skill 直接 agent 路径, 不进 Planner, 不跑 Selection.
        let shouldUsePlanner = !requiresMultimodal && matchedSkillIdsForTurn.count >= 2
        let shouldUseFullAgentPrompt =
            !requiresMultimodal
            && !matchedSkillIdsForTurn.isEmpty
        let activeSkillInfos: [SkillInfo]
        if shouldUseFullAgentPrompt {
            let selectedIds = Set(matchedSkillIdsForTurn)
            let allEnabledSkillInfos = skillRegistry.enabledDefinitions().map(SkillInfo.init(from:))
            let matchedInfos = allEnabledSkillInfos.filter { selectedIds.contains($0.name) }
            activeSkillInfos = matchedInfos.isEmpty ? allEnabledSkillInfos : matchedInfos
        } else {
            activeSkillInfos = []
        }
        let policy = catalog.runtimePolicy(for: catalog.selectedModel.id)
        let headroomMB = Double(MemoryStats.headroomMB)
        let historyDepth = requiresMultimodal ? 0 : policy.safeHistoryDepth(headroomMB: headroomMB)
        let promptImages = promptImages(historyDepth: historyDepth, currentImages: promptAttachments)

        // Tag 这条 assistant placeholder 的 skillName, 让 sticky routing 在
        // 下一轮追问时能识别上下文 (即使本轮 LLM 没调 tool 只是澄清).
        //
        // 只对 type: device / network 的 skill 打 tag — content skill (如 translate)
        // 是一问一答的纯变换, 它的 assistant reply 代表"已完成", 不应该让
        // 下一轮闲聊被 sticky 粘回去翻译。联网搜索可能有"打开第一条/再查它"这种
        // 追问, 需要保持上下文。框架在这里按 skill metadata 决定, 不硬编具体 skill 名。
        let stickyEligibleSkillID: String? = {
            guard let id = matchedSkillIdsForTurn.first,
                  let def = skillRegistry.getDefinition(id) else { return nil }
            return def.metadata.history.keepActiveSkill ? id : nil
        }()

        if requiresMultimodal {
            let msgIndex: Int
            if let existingIndex = earlyAssistantPlaceholderIndex,
               messages.indices.contains(existingIndex) {
                msgIndex = existingIndex
            } else {
                messages.append(ChatMessage(role: .assistant, content: "▍", skillName: stickyEligibleSkillID))
                msgIndex = messages.count - 1
            }
            if let risk = runtimeMemoryRiskMessage(for: catalog.selectedModel.id, context: .multimodalInput) {
                if messages.indices.contains(msgIndex) {
                    messages[msgIndex].update(role: .system, content: "❌ \(risk)")
                }
                recordCompletedObservation(
                    plan: makePromptPlan(
                        prompt: normalizedText,
                        shape: .multimodal,
                        history: messages,
                        historyDepth: 0
                    ),
                    memoryFloorHit: true
                )
                finishTurn(context: turnContext, error: risk)
                return
            }
            // Pure-vision path 默认返回空 system prompt (见 PromptBuilder.multimodalSystemPrompt),
            // 空字符串时跳过 .system(...) 注入, 让 Gemma 4 只看 image + user text,
            // 避免任何 system 框架把小模型带进"请提供图片"漂移.
            let systemPrompt = PromptBuilder.multimodalSystemPrompt(
                hasImages: !promptImages.isEmpty,
                hasAudio: audioInput != nil,
                enableThinking: effectiveEnableThinking
            )
            let multimodalPlan = makePromptPlan(
                prompt: systemPrompt.isEmpty ? normalizedText : systemPrompt + "\n" + normalizedText,
                shape: .multimodal,
                history: messages,
                historyDepth: 0
            )
            await prepareSessionGroupTransitionIfNeeded(for: multimodalPlan)
            guard shouldContinuePreStreamingTurn(turnContext) else {
                abortPreStreamingTurn(turnContext, earlyPlaceholderIndex: msgIndex, reason: "pre_streaming_multimodal_session_transition_abandoned")
                return
            }
            var multimodalBuffer = ""

            markStreamingStarted(context: turnContext)
            activeStreamConsumerTask?.cancel()
            activeStreamConsumerTask = inference.generateMultimodal(
                images: promptImages,
                audios: audioInput.map { [$0] } ?? [],
                prompt: normalizedText,
                systemPrompt: systemPrompt
            ) { [weak self] token in
                guard let self = self,
                      self.messages.indices.contains(msgIndex) else { return }
                guard self.isCurrentTurnOwner(turnContext) else {
                    self.inference.cancel()
                    return
                }
                self.markFirstTokenReceived(context: turnContext)
                multimodalBuffer += token
                let cleaned = self.cleanOutputStreaming(multimodalBuffer)
                self.enqueueStreamingMessageContentUpdate(
                    at: msgIndex,
                    content: (cleaned.isEmpty ? "" : cleaned) + "▍"
                )
            } onComplete: { [weak self] result in
                guard let self = self else { return }
                guard self.isCurrentTurnOwner(turnContext) else {
                    let wasCancelling = self.isCurrentTurnTransactionOwner(turnContext)
                        && self.coordinator.currentTransaction?.state == .cancelling
                    if wasCancelling {
                        if self.messages.indices.contains(msgIndex) {
                            self.settleCancelledMessage(at: msgIndex)
                        }
                        self.markUIStreamAbortSettled(for: turnContext)
                        self.finishCancelledTurnWhenBackendDrained(context: turnContext)
                    } else {
                        self.finishTurn(context: turnContext)
                    }
                    return
                }
                guard self.messages.indices.contains(msgIndex) else {
                    self.finishTurn(context: turnContext)
                    return
                }
                switch result {
                case .success(let fullText):
                    self.lastTurnRawModelOutputs.append(fullText)
                    #if DEBUG
                    log("[Agent] 1st raw: \(fullText.prefix(300))")
                    #endif
                    let cleaned = self.cleanOutput(fullText)
                    self.setStreamingMessageContent(
                        at: msgIndex,
                        content: cleaned.isEmpty ? PromptLocale.current.emptyReplyPlaceholder : cleaned
                    )
                    self.recordRecentImageFollowUpContext(
                        attachments: promptAttachments,
                        assistantSummary: cleaned.isEmpty ? fullText : cleaned
                    )
                    self.recordCompletedObservation(plan: multimodalPlan)
                    self.finishTurn(context: turnContext)
                case .failure(let error):
                    if self.isUserCancellationError(error) {
                        log("[Agent] multimodal cancelled")
                        self.settleCancelledMessage(at: msgIndex)
                        self.markUIStreamAbortSettled(for: turnContext)
                        self.finishCancelledTurnWhenBackendDrained(context: turnContext)
                        return
                    }
                    if self.isMemoryPressureAbortError(error) {
                        log("[Agent] multimodal aborted on memory pressure: \(error.localizedDescription)")
                        let preserved = self.settleMemoryAbortedMessage(
                            at: msgIndex,
                            streamedBuffer: multimodalBuffer,
                            fallbackErrorDescription: error.localizedDescription
                        )
                        if !preserved.isEmpty {
                            self.recordRecentImageFollowUpContext(
                                attachments: promptAttachments,
                                assistantSummary: preserved
                            )
                        }
                        self.recordCompletedObservation(
                            plan: multimodalPlan,
                            tokenCapHit: self.classifyTokenCapHit(error),
                            memoryFloorHit: true
                        )
                        self.finishTurn(context: turnContext, abortedReason: "memory_pressure")
                        return
                    }
                    log("[Agent] multimodal failed: \(error.localizedDescription)")
                    if self.messages.indices.contains(msgIndex) {
                        self.messages[msgIndex].update(role: .system, content: "❌ \(error.localizedDescription)")
                    }
                    self.recordCompletedObservation(
                        plan: multimodalPlan,
                        tokenCapHit: self.classifyTokenCapHit(error),
                        memoryFloorHit: self.classifyMemoryFloorHit(error)
                    )
                    self.finishTurn(context: turnContext, error: error.localizedDescription)
                }
            }
            return
        }

        // Router 确定性匹配到的 skill: 预加载 tool 调用 schema + 工具白名单,
        // 让模型在 round 1 就看到 schema, 跳过 load_skill 往返。对小模型
        // (E2B/E4B) 效果显著 — 避免它们在"要不要 load_skill"这种主观判断上翻车。
        //
        // Path 1-B (2026-04-17): memory-aware degradation.
        //   - 内存富余 (HARNESS Mac, 真机第一轮): 用完整 SKILL body, 保留所有
        //     行为细则 (追问逻辑, 跨轮合并, 多 tool 内部路由).
        //   - 内存吃紧 (真机第 2/3 轮起, headroom < 1500 MB): 退化到 compactSchema,
        //     ~200 chars/SKILL, 牺牲行为细节换 prefill 内存峰值, 避免 jetsam.
        //
        // 不是规则, 是 memory-pressure-aware degradation —— 跟 jetsam 共生的
        // 工程实践. 阈值 1500 MB 是经验值 (E4B 单次 prefill ~700MB 峰值 + safety).
        let useCompactSchema = MemoryStats.headroomMB < 1500
        if useCompactSchema {
            log("[Agent] preload compact schema (headroom=\(MemoryStats.headroomMB) MB < 1500)")
        }
        let turnRequiresTimeAnchor = requiresTimeAnchor(forSkillIds: matchedSkillIdsForTurn)
        let includeImageHistoryMarkers =
            HotfixFeatureFlags.useHotfixPromptPipeline
            && HotfixFeatureFlags.enableImageFollowUpRegrounding
        let preloadedSkills: [PromptBuilder.PreloadedSkill] = matchedSkillIdsForTurn.compactMap { id in
            guard let body = skillRegistry.loadBody(skillId: id),
                  let def = skillRegistry.getDefinition(id) else { return nil }
            let defaultAllowedTools = def.metadata.allowedTools
            let scopedAllowedTools: [String] = {
                guard let forcedToolNameForTurn else {
                    return defaultAllowedTools
                }
                let canonicalForcedTool = canonicalToolName(
                    forcedToolNameForTurn,
                    arguments: [:],
                    preferredSkillId: id
                )
                guard defaultAllowedTools.contains(canonicalForcedTool) else {
                    return defaultAllowedTools
                }
                return [canonicalForcedTool]
            }()
            let registered = toolRegistry.toolsFor(names: scopedAllowedTools)
            let toolTuples = registered.map { (name: $0.name, description: $0.description, parameters: $0.parameters, requiredParameters: $0.requiredParameters) }
            let compact = PromptBuilder.PreloadedSkill.makeCompactSchema(
                skillName: def.metadata.name,
                tools: toolTuples
            )
            // 当 headroom 充裕, 把 body 同时塞进 compactSchema 字段, prompt 用的就是 body
            // (零行为变化). 当 headroom 紧, compactSchema 是真紧凑版本, prompt 用紧凑.
            // 参数修正/刷新上一轮结果时, 只暴露上一轮工具, 避免小模型把单项查询升级成报告。
            return PromptBuilder.PreloadedSkill(
                id: id,
                displayName: def.metadata.name,
                type: def.metadata.type,
                activationMode: def.metadata.activationMode,
                body: body,
                allowedTools: scopedAllowedTools,
                compactSchema: (useCompactSchema || scopedAllowedTools != defaultAllowedTools) ? compact : body
            )
        }

        // T2 (2026-04-17): 当 matched>=1, planner 和 agent 路径同时可能跑.
        // - Planner 入参用 LIGHT prompt (它内部只取 system block, 大 agent prompt
        //   会让 plan JSON 翻车 — E4B 在 3.6K char 输入下截断).
        // - 落回单 skill streaming 用 agent prompt (含 preloaded SKILL body, 能调 tool).
        let basePriorHistory = Array(messages.dropLast().suffix(historyDepth))
        var promptBundle: (
            lightPrompt: String,
            agentPrompt: String?,
            plannerInputPrompt: String,
            streamingPrompt: String,
            canUseDelta: Bool,
            streamingPlanningHistory: [ChatMessage]
        )
        if forceImageFollowUpTextPrompt, let imageFollowUpBridgeSummary {
            let imageFollowUpTextPrompt = PromptBuilder.buildImageFollowUpTextPrompt(
                userMessage: normalizedText,
                assistantSummary: imageFollowUpBridgeSummary,
                systemPrompt: config.systemPrompt,
                enableThinking: effectiveEnableThinking
            )
            promptBundle = (
                lightPrompt: imageFollowUpTextPrompt,
                agentPrompt: nil,
                plannerInputPrompt: imageFollowUpTextPrompt,
                streamingPrompt: imageFollowUpTextPrompt,
                canUseDelta: false,
                streamingPlanningHistory: []
            )
        } else {
            promptBundle = buildTextPromptBundle(
                priorHistory: basePriorHistory,
                normalizedText: normalizedText,
                shouldUsePlanner: shouldUsePlanner,
                shouldUseFullAgentPrompt: shouldUseFullAgentPrompt,
                includeTimeAnchor: turnRequiresTimeAnchor,
                includeImageHistoryMarkers: includeImageHistoryMarkers,
                imageFollowUpBridgeSummary: imageFollowUpBridgeSummary,
                activeSkillInfos: activeSkillInfos,
                matchedSkillIdsForTurn: matchedSkillIdsForTurn,
                preloadedSkills: preloadedSkills,
                currentUserMessage: currentUserMessage
            )
        }
        let textPromptShape = promptShape(
            requiresMultimodal: false,
            shouldUseFullAgentPrompt: shouldUseFullAgentPrompt,
            canUseDelta: promptBundle.canUseDelta
        )
        var textPromptPlan = makePromptPlan(
            prompt: promptBundle.streamingPrompt,
            shape: textPromptShape,
            history: promptBundle.streamingPlanningHistory,
            historyDepth: promptBundle.streamingPlanningHistory.count
        )
        if HotfixFeatureFlags.useHotfixPromptPipeline
            && HotfixFeatureFlags.enablePreflightBudget
            && !shouldUsePlanner
            && !promptBundle.canUseDelta {
            var trimmedPriorHistory = basePriorHistory
            while exceedsSafeContextBudget(textPromptPlan.budgetDecision) {
                guard HotfixFeatureFlags.enableHistoryTrim,
                      let nextTrimmedHistory = ConversationMemoryPolicy.nextTrimmedPriorHistory(
                        from: trimmedPriorHistory,
                        historyPolicyForSkillOrTool: { [weak self] name in
                            self?.historyPolicy(forSkillOrToolName: name)
                        }
                      ) else {
                    let hardRejectMessage = PromptLocale.current.hardRejectContextTooLong
                    if let existingIndex = earlyAssistantPlaceholderIndex,
                       messages.indices.contains(existingIndex) {
                        messages[existingIndex].update(role: .system, content: hardRejectMessage)
                    } else {
                        messages.append(ChatMessage(role: .system, content: hardRejectMessage))
                    }
                    recordCompletedObservation(
                        plan: textPromptPlan,
                        advancePromptPipelineState: false,
                        preflightHardReject: true
                    )
                    finishTurn(context: turnContext)
                    return
                }

                trimmedPriorHistory = nextTrimmedHistory
                if forceImageFollowUpTextPrompt, let imageFollowUpBridgeSummary {
                    let imageFollowUpTextPrompt = PromptBuilder.buildImageFollowUpTextPrompt(
                        userMessage: normalizedText,
                        assistantSummary: imageFollowUpBridgeSummary,
                        systemPrompt: config.systemPrompt,
                        enableThinking: effectiveEnableThinking
                    )
                    promptBundle = (
                        lightPrompt: imageFollowUpTextPrompt,
                        agentPrompt: nil,
                        plannerInputPrompt: imageFollowUpTextPrompt,
                        streamingPrompt: imageFollowUpTextPrompt,
                        canUseDelta: false,
                        streamingPlanningHistory: []
                    )
                } else {
                    promptBundle = buildTextPromptBundle(
                        priorHistory: trimmedPriorHistory,
                        normalizedText: normalizedText,
                        shouldUsePlanner: shouldUsePlanner,
                        shouldUseFullAgentPrompt: shouldUseFullAgentPrompt,
                        includeTimeAnchor: turnRequiresTimeAnchor,
                        includeImageHistoryMarkers: includeImageHistoryMarkers,
                        imageFollowUpBridgeSummary: imageFollowUpBridgeSummary,
                        activeSkillInfos: activeSkillInfos,
                        matchedSkillIdsForTurn: matchedSkillIdsForTurn,
                        preloadedSkills: preloadedSkills,
                        currentUserMessage: currentUserMessage
                    )
                }
                textPromptPlan = makePromptPlan(
                    prompt: promptBundle.streamingPrompt,
                    shape: textPromptShape,
                    history: promptBundle.streamingPlanningHistory,
                    historyDepth: promptBundle.streamingPlanningHistory.count
                )
            }
        }
        let lightPrompt = promptBundle.lightPrompt
        let plannerInputPrompt = promptBundle.plannerInputPrompt
        let streamingPrompt = promptBundle.streamingPrompt
        let runtimeToolScope = runtimeToolScope(
            for: preloadedSkills,
            shouldUseFullAgentPrompt: shouldUseFullAgentPrompt
        )
        lastTurnStreamingPrompt = streamingPrompt
        let canUseDelta = promptBundle.canUseDelta
        if canUseDelta {
            log("[Agent] KV cache delta mode: \(streamingPrompt.count) chars (vs full \(lightPrompt.count) chars)")
        }
        await prepareSessionGroupTransitionIfNeeded(for: textPromptPlan)
        guard shouldContinuePreStreamingTurn(turnContext) else {
            abortPreStreamingTurn(turnContext, earlyPlaceholderIndex: earlyAssistantPlaceholderIndex, reason: "pre_streaming_text_session_transition_abandoned")
            return
        }
        log("[Agent] text prompt mode=\(shouldUseFullAgentPrompt ? "agent" : "light"), planner-input-chars=\(plannerInputPrompt.count), streaming-chars=\(streamingPrompt.count), skills=\(activeSkillInfos.count)")
        logPromptDiagnostics(
            label: shouldUseFullAgentPrompt ? "processInput.agent" : "processInput.light",
            prompt: streamingPrompt
        )

        let msgIndex: Int
        if let existingIndex = earlyAssistantPlaceholderIndex,
           messages.indices.contains(existingIndex) {
            msgIndex = existingIndex
        } else {
            messages.append(ChatMessage(role: .assistant, content: "▍", skillName: stickyEligibleSkillID))
            msgIndex = messages.count - 1
        }

        if shouldUsePlanner {
            log("[Agent] planner path triggered revision=\(plannerRevision)")
            let plannerHandled = await executePlannedSkillChainIfPossible(
                prompt: plannerInputPrompt,
                userQuestion: normalizedText,
                images: promptImages,
                turnContext: turnContext
            )

            if plannerHandled {
                if sessionStore.currentSessionID == turnContext.sessionID,
                   messages.indices.contains(msgIndex),
                   messages[msgIndex].role == .assistant,
                   messages[msgIndex].content == "▍" {
                    messages.remove(at: msgIndex)
                }
                return
            }

            // T2 (2026-04-17): planner 未处理 (Selection LLM 判定真单 skill) →
            // 不显示错误, 沉默地落回单 skill agent 路径 (placeholder ▍ 还在,
            // 下面 streaming 代码会填充).
            log("[Agent] planner not handled, falling back to single-skill agent path")
        }

        var detectedToolCall = false
        var buffer = ""
        var bufferFlushed = false

        markStreamingStarted(context: turnContext)
        activeStreamConsumerTask?.cancel()
        activeStreamConsumerTask = inference.generate(
            prompt: streamingPrompt,
            runtimeToolScope: runtimeToolScope,
            onToken: { [weak self] token in
                guard let self = self,
                      self.messages.indices.contains(msgIndex) else { return }
                guard self.isCurrentTurnOwner(turnContext) else {
                    self.inference.cancel()
                    return
                }
                self.markFirstTokenReceived(context: turnContext)

                if detectedToolCall {
                    buffer += token
                    return
                }

                buffer += token

                if buffer.contains("<tool_call>") {
                    detectedToolCall = true
                    return
                }

                if forceImageFollowUpTextPrompt {
                    return
                }

                if !bufferFlushed {
                    let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty { return }
                    if "<tool_call>".hasPrefix(trimmed) { return }
                    bufferFlushed = true
                    self.enqueueStreamingMessageContentUpdate(
                        at: msgIndex,
                        content: self.cleanOutputStreaming(buffer)
                    )
                    return
                }

                let cleaned = self.cleanOutputStreaming(buffer)
                if !cleaned.isEmpty {
                    self.enqueueStreamingMessageContentUpdate(at: msgIndex, content: cleaned)
                }
            },
            onComplete: { [weak self] result in
                guard let self = self else { return }
                guard self.isCurrentTurnOwner(turnContext) else {
                    let wasCancelling = self.isCurrentTurnTransactionOwner(turnContext)
                        && self.coordinator.currentTransaction?.state == .cancelling
                    if wasCancelling {
                        if self.messages.indices.contains(msgIndex) {
                            self.settleCancelledMessage(at: msgIndex)
                        }
                        self.markUIStreamAbortSettled(for: turnContext)
                        self.finishCancelledTurnWhenBackendDrained(context: turnContext)
                    } else {
                        self.finishTurn(context: turnContext)
                    }
                    return
                }
                guard self.messages.indices.contains(msgIndex) else {
                    self.finishTurn(context: turnContext)
                    return
                }
                switch result {
                case .success(let fullText):
                    self.lastTurnRawModelOutputs.append(fullText)

                    if self.parseToolCall(fullText) != nil {
                        self.setStreamingMessageContent(at: msgIndex, content: "")
                        self.recordCompletedObservation(plan: textPromptPlan)
                        // Tool chain continues the turn — txn stays .streaming,
                        // finishTurn() will be called when the chain completes.
                        self.activeTurnTask = Task { [weak self] in
                            guard let self else { return }
                            await self.executeToolChain(
                                prompt: streamingPrompt,
                                fullText: fullText,
                                userQuestion: normalizedText,
                                images: promptImages,
                                sessionID: turnContext.sessionID,
                                turnContext: turnContext
                            )
                        }
                        return
                    }

                    let cleaned = self.cleanOutput(fullText)
                    if shouldUseFullAgentPrompt,
                       matchedSkillIdsForTurn.count == 1,
                       !preloadedSkills.isEmpty,
                       self.canFallbackToPreloadedSkillTool(
                           skillIds: matchedSkillIdsForTurn,
                           preloadedSkills: preloadedSkills
                       ) {
                        if allowPreloadedSkillFallbackForTurn {
                            log("[Agent] preloaded skill fallback triggered after missing tool_call")
                            self.setStreamingMessageContent(at: msgIndex, content: "")
                            self.recordCompletedObservation(plan: textPromptPlan)
                            self.activeTurnTask = Task { [weak self] in
                                guard let self else { return }
                                await self.executePreloadedSkillToolFallback(
                                    extractionPromptBase: lightPrompt,
                                    toolChainPrompt: streamingPrompt,
                                    userQuestion: normalizedText,
                                    skillIds: matchedSkillIdsForTurn,
                                    preloadedSkills: preloadedSkills,
                                    images: promptImages,
                                    msgIndex: msgIndex,
                                    fallbackText: cleaned,
                                    turnContext: turnContext
                                )
                            }
                            return
                        }
                    }

                    self.recordCompletedObservation(plan: textPromptPlan)
                    if forceImageFollowUpTextPrompt,
                       let imageFollowUpBridgeSummary,
                       !cleaned.isEmpty {
                        self.activeTurnTask = Task { [weak self] in
                            guard let self else { return }
                            let repaired = await self.streamImageFollowUpStableReply(
                                cleanedDraft: cleaned,
                                assistantSummary: imageFollowUpBridgeSummary,
                                userQuestion: normalizedText,
                                msgIndex: msgIndex,
                                turnContext: turnContext
                            )
                            guard !Task.isCancelled else {
                                if self.isCurrentTurnOwner(turnContext), self.messages.indices.contains(msgIndex) {
                                    self.settleCancelledMessage(at: msgIndex)
                                }
                                self.finishTurn(context: turnContext, userCancelled: true)
                                return
                            }
                            guard self.isCurrentTurnOwner(turnContext) else {
                                self.abandonTurnIfOwner(turnContext, reason: "image_follow_up_repair_session_changed")
                                return
                            }
                            if self.messages.indices.contains(msgIndex) {
                                self.setStreamingMessageContent(
                                    at: msgIndex,
                                    content: repaired.isEmpty ? PromptLocale.current.emptyReplyPlaceholder : repaired
                                )
                            }
                            self.finishTurn(context: turnContext)
                        }
                        return
                    }
                    self.setStreamingMessageContent(
                        at: msgIndex,
                        content: cleaned.isEmpty ? PromptLocale.current.emptyReplyPlaceholder : cleaned
                    )
                    self.finishTurn(context: turnContext)
                case .failure(let error):
                    if self.isUserCancellationError(error) {
                        log("[Agent] generation cancelled")
                        self.settleCancelledMessage(at: msgIndex)
                        self.markUIStreamAbortSettled(for: turnContext)
                        self.finishCancelledTurnWhenBackendDrained(context: turnContext)
                        return
                    }
                    if self.isMemoryPressureAbortError(error) {
                        log("[Agent] generation aborted on memory pressure: \(error.localizedDescription)")
                        _ = self.settleMemoryAbortedMessage(
                            at: msgIndex,
                            streamedBuffer: detectedToolCall ? "" : buffer,
                            fallbackErrorDescription: error.localizedDescription
                        )
                        self.markUIStreamAbortSettled(for: turnContext)
                        self.recordCompletedObservation(
                            plan: textPromptPlan,
                            tokenCapHit: self.classifyTokenCapHit(error),
                            memoryFloorHit: true
                        )
                        self.finishTurn(context: turnContext, abortedReason: "memory_pressure")
                        return
                    }
                    if self.messages.indices.contains(msgIndex) {
                        self.messages[msgIndex].update(role: .system, content: "❌ \(error.localizedDescription)")
                    }
                    self.recordCompletedObservation(
                        plan: textPromptPlan,
                        tokenCapHit: self.classifyTokenCapHit(error),
                        memoryFloorHit: self.classifyMemoryFloorHit(error)
                    )
                    self.finishTurn(context: turnContext, error: error.localizedDescription)
                }
            }
        )
    }

    func runtimeToolScope(
        for preloadedSkills: [PromptBuilder.PreloadedSkill],
        shouldUseFullAgentPrompt: Bool
    ) -> RuntimeToolScope {
        guard shouldUseFullAgentPrompt else {
            return RuntimeToolScope()
        }
        return RuntimeToolScope(toolNames: preloadedSkills.flatMap(\.allowedTools))
    }


    // MARK: - Skill 结果后的后续推理（支持多轮工具链）

    func streamLLM(
        prompt: String,
        images: [CIImage],
        turnContext: GenerationTurnContext? = nil,
        capturesUserVisibleDraft: Bool = false
    ) async -> String? {
        guard !Task.isCancelled else { return nil }
        if let turnContext, !isCurrentTurnOwner(turnContext) {
            return nil
        }
        logPromptDiagnostics(label: "streamLLM.headless", prompt: prompt)
        clearPendingHeadlessAbortState()
        beginStreamAttempt(turnContext: turnContext)
        var headlessBuffer = ""
        var headlessToolCallDetected = false
        let consumerBox = LockedStreamTaskBox()
        let activeInference = inference
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
                let consumerTask = inference.generate(
                    prompt: prompt,
                    onToken: { [weak self] token in
                        guard let self else { return }
                        if let turnContext {
                            guard self.isCurrentTurnOwner(turnContext) else {
                                self.inference.cancel()
                                return
                            }
                        }
                        self.markFirstTokenReceived(context: turnContext)
                        headlessBuffer += token
                        if headlessBuffer.contains("<tool_call") {
                            headlessToolCallDetected = true
                        }
                    },
                    onComplete: { [weak self] result in
                        guard let self else {
                            continuation.resume(returning: nil)
                            return
                        }
                        if let turnContext, !self.isCurrentTurnOwner(turnContext) {
                            let wasCancelling = self.isCurrentTurnTransactionOwner(turnContext)
                                && self.coordinator.currentTransaction?.state == .cancelling
                            if wasCancelling {
                                self.abortSettlementGate.recordHeadlessAbort(
                                    isMemoryPressure: false,
                                    capturesUserVisibleDraft: capturesUserVisibleDraft,
                                    containsToolCall: headlessToolCallDetected,
                                    sanitizedDraft: capturesUserVisibleDraft ? self.sanitizeUserVisibleAbortDraft(headlessBuffer) : ""
                                )
                                self.finishCancelledTurnWhenBackendDrained(context: turnContext)
                            }
                            continuation.resume(returning: nil)
                            return
                        }
                        switch result {
                        case .success(let text):
                            self.lastTurnRawModelOutputs.append(text)
                            log("[Agent] LLM raw: \(text.prefix(300))")
                            continuation.resume(returning: text)
                        case .failure(let error):
                            if self.isUserCancellationError(error) {
                                log("[Agent] headless LLM cancelled")
                                self.abortSettlementGate.recordHeadlessAbort(
                                    isMemoryPressure: false,
                                    capturesUserVisibleDraft: capturesUserVisibleDraft,
                                    containsToolCall: headlessToolCallDetected,
                                    sanitizedDraft: capturesUserVisibleDraft ? self.sanitizeUserVisibleAbortDraft(headlessBuffer) : ""
                                )
                                self.finishCancelledTurnWhenBackendDrained(context: turnContext)
                                continuation.resume(returning: nil)
                                return
                            }
                            if self.isMemoryPressureAbortError(error) {
                                log("[Agent] headless LLM aborted on memory pressure: \(error.localizedDescription)")
                                self.abortSettlementGate.recordHeadlessAbort(
                                    isMemoryPressure: true,
                                    capturesUserVisibleDraft: capturesUserVisibleDraft,
                                    containsToolCall: headlessToolCallDetected,
                                    sanitizedDraft: capturesUserVisibleDraft ? self.sanitizeUserVisibleAbortDraft(headlessBuffer) : "",
                                    abortDescription: error.localizedDescription
                                )
                                self.finishTurn(context: turnContext, abortedReason: "memory_pressure")
                                continuation.resume(returning: nil)
                                return
                            }
                            log("[Agent] LLM failed: \(error.localizedDescription)")
                            continuation.resume(returning: nil)
                        }
                    }
                )
                consumerBox.set(consumerTask)
            }
        } onCancel: {
            consumerBox.cancel()
            activeInference.cancel()
        }
    }

    func streamLLM(
        prompt: String,
        msgIndex: Int,
        images: [CIImage],
        turnContext: GenerationTurnContext? = nil
    ) async -> String? {
        guard !Task.isCancelled else { return nil }
        if let turnContext, !isCurrentTurnOwner(turnContext) {
            return nil
        }
        logPromptDiagnostics(label: "streamLLM.ui", prompt: prompt)
        clearPendingHeadlessAbortState()
        beginStreamAttempt(turnContext: turnContext)
        var buffer = ""
        let consumerBox = LockedStreamTaskBox()
        let activeInference = inference
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
                var toolCallDetected = false
                var bufferFlushed = false
                let consumerTask = inference.generate(
                    prompt: prompt,
                    onToken: { [weak self] token in
                        guard let self = self,
                              self.messages.indices.contains(msgIndex) else { return }
                        if let turnContext, !self.isCurrentTurnOwner(turnContext) {
                            self.inference.cancel()
                            return
                        }
                        self.markFirstTokenReceived(context: turnContext)
                        buffer += token

                        if toolCallDetected { return }
                        if buffer.contains("<tool_call>") {
                            toolCallDetected = true
                            if bufferFlushed && self.messages[msgIndex].role == .assistant {
                                self.setStreamingMessageContent(at: msgIndex, content: "")
                            }
                            return
                        }

                        if !bufferFlushed {
                            let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                            if trimmed.isEmpty { return }
                            if "<tool_call>".hasPrefix(trimmed) { return }
                            bufferFlushed = true
                        }

                        let cleaned = self.cleanOutputStreaming(buffer)
                        if !cleaned.isEmpty && self.messages[msgIndex].role == .assistant {
                            self.enqueueStreamingMessageContentUpdate(at: msgIndex, content: cleaned)
                        }
                    },
                    onComplete: { [weak self] result in
                        guard let self = self else {
                            continuation.resume(returning: nil)
                            return
                        }
                        if let turnContext, !self.isCurrentTurnOwner(turnContext) {
                            let wasCancelling = self.isCurrentTurnTransactionOwner(turnContext)
                                && self.coordinator.currentTransaction?.state == .cancelling
                            if wasCancelling {
                                if self.messages.indices.contains(msgIndex) {
                                    self.settleCancelledMessage(at: msgIndex)
                                }
                                self.markUIStreamAbortSettled(for: turnContext)
                                self.finishCancelledTurnWhenBackendDrained(context: turnContext)
                            }
                            continuation.resume(returning: nil)
                            return
                        }
                        switch result {
                        case .success(let text):
                            self.flushPendingStreamingMessageContentUpdates()
                            self.lastTurnRawModelOutputs.append(text)
                            log("[Agent] LLM raw: \(text.prefix(300))")
                            continuation.resume(returning: text)
                        case .failure(let error):
                            if self.isUserCancellationError(error) {
                                log("[Agent] LLM cancelled")
                                if self.messages.indices.contains(msgIndex) {
                                    self.settleCancelledMessage(at: msgIndex)
                                }
                                self.markUIStreamAbortSettled(for: turnContext)
                                self.finishCancelledTurnWhenBackendDrained(context: turnContext)
                                continuation.resume(returning: nil)
                                return
                            }
                            if self.isMemoryPressureAbortError(error) {
                                log("[Agent] LLM aborted on memory pressure: \(error.localizedDescription)")
                                if self.messages.indices.contains(msgIndex) {
                                    _ = self.settleMemoryAbortedMessage(
                                        at: msgIndex,
                                        streamedBuffer: toolCallDetected ? "" : buffer,
                                        fallbackErrorDescription: error.localizedDescription
                                    )
                                }
                                self.markUIStreamAbortSettled(for: turnContext)
                                self.finishTurn(context: turnContext, abortedReason: "memory_pressure")
                                continuation.resume(returning: nil)
                                return
                            }
                            if self.messages.indices.contains(msgIndex) {
                                self.messages[msgIndex].update(role: .system, content: "❌ \(error.localizedDescription)")
                            }
                            continuation.resume(returning: nil)
                        }
                    }
                )
                consumerBox.set(consumerTask)
            }
        } onCancel: {
            consumerBox.cancel()
            activeInference.cancel()
        }
    }


    // MARK: - Generation Tracking (Phase 4)

    /// Begin generation transaction tracking at the start of a user turn.
    /// Creates a coordinator transaction if the runtime is ready.
    /// Rejects with a visible message and structured event instead of silently
    /// dropping the user message when the runtime is loading or a prior
    /// transaction is stuck.
    @discardableResult
    func beginGenerationTracking(
        turnID: UUID,
        sessionID: UUID,
        userMessageID: UUID,
        isFirstMessage: Bool
    ) async -> GenerationTurnContext? {
        if let staleTransaction = coordinator.currentTransaction,
           !staleTransaction.isTerminal,
           staleTransaction.elapsed >= 45 {
            let ageMs = Int(staleTransaction.elapsed * 1000)
            setStatusMessage(tr(
                "正在恢复上一轮无响应的生成...",
                "Recovering the previous stalled response...",
                "前回の応答停止を復旧しています..."
            ))
            let recovered = await coordinator.recoverStuckGenerationIfBackendIdle(
                minimumAge: 45,
                reason: "backend_idle_timeout"
            )
            if recovered != nil, coordinator.sessionState.canGenerate {
                setStatusMessage(tr(
                    "已恢复，正在发送...",
                    "Recovered. Sending...",
                    "復旧しました。送信しています..."
                ))
            }
            let recoveryAction: String
            if recovered == nil {
                recoveryAction = "observed"
            } else if coordinator.sessionState.canGenerate {
                recoveryAction = "recovered_backend_idle"
            } else if case .failed = coordinator.sessionState {
                recoveryAction = "runtime_isolated"
            } else {
                recoveryAction = "recovery_deferred"
            }
            PCLog.transactionStuck(
                transactionID: staleTransaction.id,
                sessionID: sessionID,
                ageMs: ageMs,
                runtimeState: String(describing: coordinator.sessionState),
                backendGenerating: inference.isGenerating,
                action: recoveryAction
            )
        }

        guard let txn = coordinator.beginGenerationIfPossible() else {
            let reason = generationRejectionReason()
            recordTurnRejected(
                turnID: turnID,
                sessionID: sessionID,
                reason: reason,
                isFirstMessage: isFirstMessage
            )
            return nil
        }

        let context = GenerationTurnContext(
            turnID: turnID,
            sessionID: sessionID,
            transactionID: txn.id,
            userMessageID: userMessageID,
            createdAt: Date()
        )
        activeTurnContext = context
        activeTurnTask = nil
        activeStreamConsumerTask = nil
        cancelDrainObserverTask?.cancel()
        cancelDrainObserverTask = nil
        abortSettlementGate.resetForNewTurn()
        PCLog.event(
            "turn_started",
            detail: "turn_id=\(turnID.uuidString) session_id=\(sessionID.uuidString) txn_id=\(txn.id.uuidString) model=\(txn.modelID)"
        )
        return context
        // Don't call txn.begin() yet — that happens when inference actually starts streaming.
    }

    /// Signal that the inference stream has started for the current transaction.
    /// Call immediately before `inference.generate()` or `inference.generateMultimodal()`.
    func beginStreamAttempt(turnContext: GenerationTurnContext?) {
        if let turnContext {
            markStreamingStarted(context: turnContext)
        } else {
            coordinator.currentTransaction?.beginStreamAttempt()
        }
    }

    func markStreamingStarted(context: GenerationTurnContext) {
        guard isCurrentTurnTransactionOwner(context) else {
            PCLog.warn("turn_stream_start_ignored", detail: ownerDetail(context))
            return
        }
        coordinator.currentTransaction?.beginStreamAttempt()
    }

    func markFirstTokenReceived(context: GenerationTurnContext? = nil) {
        if let context, !isCurrentTurnTransactionOwner(context) {
            PCLog.warn("turn_first_token_ignored_non_owner", detail: ownerDetail(context))
            return
        }
        coordinator.currentTransaction?.markFirstTokenReceived()
    }

    /// Finish the current generation turn.
    ///
    /// Commits or terminates the active transaction based on its current state,
    /// then clears `isProcessing`. Safe to call even if no transaction is active
    /// (graceful no-op for the migration period).
    ///
    /// - Parameter error: If non-nil, the turn failed and the transaction is
    ///   terminated with an error reason. If nil, the turn succeeded normally.
    ///   If the transaction is in `.cancelling` state (user pressed stop),
    ///   it's terminated as cancelled regardless of this parameter.
    func finishTurn(
        context: GenerationTurnContext? = nil,
        error: String? = nil,
        abortedReason: String? = nil,
        userCancelled: Bool = false
    ) {
        if let context, !isCurrentTurnTransactionOwner(context) {
            PCLog.warn("finish_turn_ignored_non_owner", detail: ownerDetail(context))
            return
        }

        let txn = coordinator.currentTransaction
        if let txn, !txn.isTerminal {
            let wasCancelling = txn.state == .cancelling
            if userCancelled || wasCancelling {
                txn.markTerminated(reason: .userCancelled)
                if wasCancelling {
                    // Split cancel flow: cancelCurrentGeneration() still owns KV reset
                    // and the final ready transition.
                } else {
                    coordinator.completeGeneration()
                }
            } else if let abortedReason {
                if txn.state == .created {
                    txn.begin()
                }
                let reason: GenerationTransaction.TerminationReason =
                    (abortedReason == "memory_pressure") ? .memoryPressure : .error(abortedReason)
                txn.markTerminated(reason: reason)
                if reason == .memoryPressure {
                    // 内存熔断半途打断生成后底层 KV 处于半成品状态，异步重置并重建干净会话。
                    let activeInference = inference
                    Task {
                        await activeInference.resetKVSession()
                    }
                }
                coordinator.completeGeneration()
            } else if let error {
                txn.markTerminated(reason: .error(error))
                coordinator.completeGeneration()
            } else {
                // Safety fallback: if a legacy path reaches completion before
                // marking the stream attempt, transition through begin→commit.
                if txn.state == .created {
                    txn.begin()
                }
                txn.commit()
                coordinator.completeGeneration()
            }
        }
        let ownsActiveTurn: Bool
        if let context {
            ownsActiveTurn = activeTurnContext == nil || activeTurnContext?.transactionID == context.transactionID
        } else {
            ownsActiveTurn = activeTurnContext == nil
        }

        if ownsActiveTurn {
            isProcessing = false
            activeTurnTask = nil
            activeStreamConsumerTask = nil
            cancelDrainObserverTask?.cancel()
            cancelDrainObserverTask = nil
            activeTurnContext = nil
        } else {
            isProcessing = activeTurnContext != nil
        }
    }

    /// Terminates a cancelled turn immediately if the backend is already idle; otherwise waits until
    /// `inference.isGenerating` transitions to `false` (without prematurely terminating the transaction
    /// while a hung backend is still running, preserving `ModelRuntimeCoordinator` stuck-isolation).
    func finishCancelledTurnWhenBackendDrained(context: GenerationTurnContext?) {
        if !inference.isGenerating {
            finishTurn(context: context, userCancelled: true)
            return
        }
        cancelDrainObserverTask?.cancel()
        cancelDrainObserverTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                guard let txn = self.coordinator.currentTransaction,
                      !txn.isTerminal,
                      txn.state == .cancelling,
                      context == nil || txn.id == context?.transactionID else {
                    return
                }
                if !self.inference.isGenerating {
                    self.finishTurn(context: context, userCancelled: true)
                    return
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    func abandonTurnIfOwner(_ context: GenerationTurnContext?, reason: String) {
        guard let context else { return }
        guard isCurrentTurnTransactionOwner(context) else {
            PCLog.warn("turn_abandon_ignored_non_owner", detail: ownerDetail(context))
            return
        }
        PCLog.event("turn_abandoned", detail: "\(ownerDetail(context)) reason=\(reason)")
        finishTurn(context: context, error: reason)
    }

    func shouldContinuePreStreamingTurn(_ context: GenerationTurnContext) -> Bool {
        guard !Task.isCancelled,
              isActiveTurnContinuationValid(context, expectedSessionID: context.sessionID),
              coordinator.currentTransaction?.state != .cancelling else {
            return false
        }
        return true
    }

    func removeEarlyPlaceholderIfUnused(_ index: Int?) {
        guard let index,
              messages.indices.contains(index),
              messages[index].role == .assistant,
              messages[index].content == "▍" else {
            return
        }
        messages.remove(at: index)
    }

    func abortPreStreamingTurn(
        _ context: GenerationTurnContext,
        earlyPlaceholderIndex: Int?,
        reason: String
    ) {
        if sessionStore.currentSessionID == context.sessionID {
            removeEarlyPlaceholderIfUnused(earlyPlaceholderIndex)
        }
        let isCancelling = Task.isCancelled || coordinator.currentTransaction?.state == .cancelling
        if isCancelling {
            finishTurn(context: context, userCancelled: true)
        } else {
            abandonTurnIfOwner(context, reason: reason)
        }
    }

    func isCurrentTurnOwner(_ context: GenerationTurnContext) -> Bool {
        guard !Task.isCancelled else { return false }
        guard activeTurnContext?.transactionID == context.transactionID,
              sessionStore.currentSessionID == context.sessionID,
              let txn = coordinator.currentTransaction,
              txn.id == context.transactionID,
              txn.state != .cancelling,
              !txn.isTerminal else {
            return false
        }
        return true
    }

    func isActiveTurnContinuationValid(
        _ context: GenerationTurnContext?,
        expectedSessionID: UUID
    ) -> Bool {
        guard sessionStore.currentSessionID == expectedSessionID else {
            return false
        }
        guard let context else {
            return true
        }
        return coordinator.isTurnContinuationValid(
            transactionID: context.transactionID,
            activeTurnTransactionID: activeTurnContext?.transactionID,
            isCurrentSession: sessionStore.currentSessionID == context.sessionID
        )
    }

    func clearPendingHeadlessAbortState() {
        abortSettlementGate.clearPendingHeadless()
    }

    func markUIStreamAbortSettled(for context: GenerationTurnContext?) {
        abortSettlementGate.markUIStreamAbortSettled(transactionID: context?.transactionID)
    }

    func sanitizeUserVisibleAbortDraft(_ text: String) -> String {
        let cleaned = ChatSessionContentSanitizer.sanitizeUserVisibleAbortDraft(cleanOutput(text))
        guard !cleaned.isEmpty else { return "" }
        if looksLikeStructuredIntermediateOutput(cleaned)
            || looksLikePromptEcho(cleaned) {
            return ""
        }
        return cleaned
    }

    func settleAbortedHeadlessTurnIfNeeded(
        for context: GenerationTurnContext?,
        targetMessageIndex: Int? = nil,
        draftFallback: String? = nil
    ) {
        guard let context,
              let txn = coordinator.currentTransaction,
              txn.id == context.transactionID else {
            return
        }

        let isCancelled = txn.state == .cancelling || txn.terminationReason == .userCancelled
        let isMemoryPressure = txn.terminationReason == .memoryPressure
        let sanitizedFallbackDraft = draftFallback.map { sanitizeUserVisibleAbortDraft($0) } ?? ""
        let decision = abortSettlementGate.consumeSettlement(
            transactionID: context.transactionID,
            isCancelled: isCancelled,
            isMemoryPressure: isMemoryPressure,
            sanitizedFallbackDraft: sanitizedFallbackDraft
        )
        guard decision != .skip else { return }

        let placeholderIndex: Int? = {
            if let targetMessageIndex,
               messages.indices.contains(targetMessageIndex),
               messages[targetMessageIndex].role == .assistant {
                return targetMessageIndex
            }
            // 仅就地复用位于消息列表末尾的汇总 "▍" 占位符；
            // 若是 Planner 在插入技能卡片之前的早期 "▍" 占位符（非末尾），保持其原样交由外层自动移除，
            // 避免把错误横幅插到已执行技能卡片之前或将早期 "▍" 改为空串残留空白气泡。
            if let lastPlaceholder = messages.lastIndex(where: { $0.role == .assistant && $0.content == "▍" }),
               lastPlaceholder == messages.count - 1 {
                return lastPlaceholder
            }
            return nil
        }()

        switch decision {
        case .skip:
            return

        case .settleCancelled(let preferredDraft):
            if let placeholderIndex {
                if !preferredDraft.isEmpty {
                    messages[placeholderIndex].update(
                        role: .assistant,
                        content: preferredDraft,
                        skillName: messages[placeholderIndex].skillName
                    )
                }
                settleCancelledMessage(at: placeholderIndex)
            } else if !preferredDraft.isEmpty {
                messages.append(ChatMessage(role: .assistant, content: preferredDraft))
            }

        case .settleMemoryPressure(let preferredDraft, let capturedAbortDescription):
            let floorMB = catalog.availableModels
                .first(where: { $0.id == config.selectedModelID })?
                .runtimeProfile.headroomFloorMB ?? MLXModelProfiles.gemma4_e2b.headroomFloorMB
            let fallbackDesc = capturedAbortDescription
                ?? LiteRTMemoryGuardError.headroomExhausted(
                    availableMB: MemoryStats.headroomMB,
                    floorMB: floorMB
                ).localizedDescription
            if let placeholderIndex {
                _ = settleMemoryAbortedMessage(
                    at: placeholderIndex,
                    streamedBuffer: preferredDraft,
                    fallbackErrorDescription: fallbackDesc
                )
            } else {
                if !preferredDraft.isEmpty {
                    messages.append(ChatMessage(role: .assistant, content: preferredDraft))
                } else {
                    let errorBanner = "❌ \(fallbackDesc)"
                    if messages.last?.role != .system || messages.last?.content != errorBanner {
                        messages.append(ChatMessage(role: .system, content: errorBanner))
                    }
                }
            }
        }
    }

    func isCurrentTurnTransactionOwner(_ context: GenerationTurnContext) -> Bool {
        coordinator.currentTransaction?.id == context.transactionID
            && (activeTurnContext == nil || activeTurnContext?.transactionID == context.transactionID)
    }

    func ownerDetail(_ context: GenerationTurnContext) -> String {
        "turn_id=\(context.turnID.uuidString) session_id=\(context.sessionID.uuidString) txn_id=\(context.transactionID.uuidString) current_session=\(sessionStore.currentSessionID.uuidString) current_txn=\(coordinator.currentTransaction?.id.uuidString ?? "none")"
    }

    func generationRejectionReason() -> String {
        if let currentTransaction = coordinator.currentTransaction,
           !currentTransaction.isTerminal {
            return "active_transaction"
        }
        if !coordinator.sessionState.canGenerate {
            return "not_ready"
        }
        return "unknown"
    }

    func recordTurnRejected(
        turnID: UUID,
        sessionID: UUID,
        reason: String,
        isFirstMessage: Bool
    ) {
        let txn = coordinator.currentTransaction
        PCLog.turnRejected(
            turnID: turnID,
            sessionID: sessionID,
            reason: reason,
            runtimeState: String(describing: coordinator.sessionState),
            transactionID: txn?.id,
            transactionAgeMs: txn.map { Int($0.elapsed * 1000) },
            modelID: coordinator.sessionState.activeModelID,
            backend: coordinator.sessionState.activeBackend,
            isFirstMessage: isFirstMessage
        )
    }

    func appendGenerationRejectedMessage() {
        let message: String
        if let txn = coordinator.currentTransaction, !txn.isTerminal {
            message = tr(
                "上一轮还在收尾，请稍后重试。",
                "The previous turn is still finishing. Please try again shortly.",
                "前の応答がまだ終了処理中です。少し待ってからもう一度お試しください。"
            )
            PCLog.warn(
                "turn_rejected_active_transaction",
                detail: "txn_id=\(txn.id.uuidString) age_ms=\(Int(txn.elapsed * 1000))"
            )
        } else {
            message = tr(
                "模型还在启动，请稍后重试。",
                "The model is still starting. Please try again shortly.",
                "モデルを起動中です。少し待ってからもう一度お試しください。"
            )
        }
        messages.append(ChatMessage(role: .system, content: message))
    }

    func appendGenerationBusyMessage() {
        let message = tr(
            "上一轮还在生成，请稍后重试。",
            "The previous response is still generating. Please try again shortly.",
            "前の応答を生成中です。少し待ってからもう一度お試しください。"
        )
        if messages.last?.role == .system,
           messages.last?.content == message {
            return
        }
        messages.append(ChatMessage(role: .system, content: message))
    }

    // MARK: - Helpers

    func isUserCancellationError(_ error: Error) -> Bool {
        if coordinator.currentTransaction?.state == .cancelling {
            return true
        }
        if error is CancellationError {
            return true
        }

        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled {
            return true
        }
        if nsError.domain == NSCocoaErrorDomain, nsError.code == NSUserCancelledError {
            return true
        }

        let message = error.localizedDescription.lowercased()
        return message.contains("cancelled")
            || message.contains("canceled")
            || message.contains("process canceled")
    }

    func isMemoryPressureAbortError(_ error: Error) -> Bool {
        if classifyMemoryFloorHit(error) {
            return true
        }
        let reflectedType = String(reflecting: type(of: error))
        if reflectedType.contains("LiteRTMemoryGuardError") {
            return true
        }
        let localizedText = ((error as? LocalizedError)?.errorDescription ?? error.localizedDescription).lowercased()
        let rawText = String(describing: error).lowercased()
        let combined = localizedText + " " + rawText
        let markers = [
            "litertmemoryguarderror",
            "memory_pressure",
            "memory pressure",
            "memory floor",
            "memory guard",
            "low memory",
            "insufficient memory",
            "out of memory",
            "内存不足",
            "内存吃紧",
            "内存过低",
            "可用内存不足",
            "内存保护",
            "メモリ不足"
        ]
        return markers.contains { combined.contains($0) }
    }

    @discardableResult
    func settleMemoryAbortedMessage(
        at index: Int,
        streamedBuffer: String,
        fallbackErrorDescription: String
    ) -> String {
        guard messages.indices.contains(index) else { return "" }
        flushPendingStreamingMessageContentUpdates()
        guard messages.indices.contains(index) else { return "" }

        let cleanedBuffer = cleanOutput(streamedBuffer)
            .replacingOccurrences(of: "▍", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let existingContent = messages[index].content
            .replacingOccurrences(of: "▍", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let preserved: String
        if !cleanedBuffer.isEmpty, cleanedBuffer.count >= existingContent.count {
            preserved = cleanedBuffer
        } else {
            preserved = existingContent
        }

        if !preserved.isEmpty {
            messages[index].update(
                role: .assistant,
                content: preserved,
                skillName: messages[index].skillName
            )
            return preserved
        }

        messages[index].update(
            role: .system,
            content: "❌ \(fallbackErrorDescription)"
        )
        return ""
    }

    func settleCancelledMessage(at index: Int) {
        guard messages.indices.contains(index) else { return }
        flushPendingStreamingMessageContentUpdates()
        guard messages.indices.contains(index) else { return }
        let content = messages[index].content
            .replacingOccurrences(of: "▍", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        messages[index].update(role: .assistant, content: content, skillName: messages[index].skillName)
    }

    func promptImages(
        historyDepth: Int,
        currentImages: [ChatImageAttachment]
    ) -> [CIImage] {
        _ = historyDepth
        return Array(currentImages.prefix(1).compactMap(\.ciImage))
    }
}
