import CoreImage
import Foundation
import PhoneClawCore
import PhoneClawRemoteProtocol
import UIKit
import XCTest
@testable import PhoneClaw

@MainActor
final class AgentEngineOrchestrationTests: XCTestCase {

    private var tempDirs: [URL] = []
    private var isolatedSuites: [String] = []
    private var registeredToolsToRestore: [(name: String, original: RegisteredTool?)] = []
    private var savedEnableThinking: Any?
    private var savedLanguage: AppLanguage = .auto

    override func setUp() {
        super.setUp()
        savedEnableThinking = UserDefaults.standard.object(forKey: ModelConfig.enableThinkingDefaultsKey)
        savedLanguage = LanguageService.shared.current.raw
        LanguageService.shared.setTemporaryLanguageForCurrentProcess(.zhHans)
    }

    override func tearDown() {
        for (name, original) in registeredToolsToRestore.reversed() {
            if let original {
                ToolRegistry.shared.register(original)
            } else {
                ToolRegistry.shared.unregister(name: name)
            }
        }
        registeredToolsToRestore.removeAll()

        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()

        for suite in isolatedSuites {
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        isolatedSuites.removeAll()

        if let savedEnableThinking {
            UserDefaults.standard.set(savedEnableThinking, forKey: ModelConfig.enableThinkingDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: ModelConfig.enableThinkingDefaultsKey)
        }
        LanguageService.shared.setTemporaryLanguageForCurrentProcess(savedLanguage)
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeTempDir(prefix: String = "AgentOrchestration") throws -> URL {
        let dir = try TestTempDirectory.make(prefix: prefix)
        tempDirs.append(dir)
        return dir
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "ai.phoneclaw.tests.orchestration.\(UUID().uuidString)"
        isolatedSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func registerTemporaryTool(_ tool: RegisteredTool) {
        let existing = ToolRegistry.shared.find(name: tool.name)
        registeredToolsToRestore.append((tool.name, existing))
        ToolRegistry.shared.register(tool)
    }

    private func makeReadyEngine(
        persistenceEnabled: Bool = false,
        extraModels: [ModelDescriptor] = [],
        selectedModelID: String = ModelDescriptor.gemma4E2B.id
    ) async throws -> (engine: AgentEngine, inference: ScriptedInferenceService, sessionStore: ChatSessionStore) {
        let inference = ScriptedInferenceService()
        let models = extraModels.isEmpty ? [ModelDescriptor.gemma4E2B] : ([ModelDescriptor.gemma4E2B] + extraModels)
        let catalog = InMemoryModelCatalog(localModels: models)
        _ = catalog.select(modelID: selectedModelID)
        let installer = InMemoryModelInstaller()
        for model in models where model.requiresLocalArtifact {
            installer.setInstalled(modelID: model.id)
        }

        let lanDefaults = makeIsolatedDefaults()
        let lan = LANConnectionManager(
            bindings: BindingStore(defaults: lanDefaults, credentialStore: InMemoryCredentialStore()),
            session: StubURLProtocol.makeSession()
        )
        let sessionsDir = try makeTempDir(prefix: "Sessions")
        let sessionStore = ChatSessionStore(
            sessionsDirectory: sessionsDir,
            defaults: makeIsolatedDefaults()
        )
        let engine = AgentEngine(
            inference: inference,
            catalog: catalog,
            installer: installer,
            lan: lan,
            sessionStore: sessionStore
        )
        engine.setSessionPersistenceEnabled(persistenceEnabled)
        engine.config.selectedModelID = selectedModelID
        engine.config.preferredBackend = "cpu"
        engine.config.enableThinking = false
        try await engine.coordinator.load(modelID: selectedModelID, backend: "cpu")
        return (engine, inference, sessionStore)
    }

    /// 把 `ScriptedInferenceService` 包装成区分"路由/行为分类探针"与"主回答生成"的响应器，
    /// 既让 `ProcessInput` 完整走过 `modelIntentRoutedSkillIds` / `classifyContextOperation` 链路，
    /// 又避免测试队列和内部探针次数耦合。
    private func installDirectChatResponder(
        on inference: ScriptedInferenceService
    ) -> LockedBox<[[String]]> {
        let queue = LockedBox<[[String]]>([])
        inference.generateHandler = { prompt in
            if prompt.contains("你只做路由分类") || prompt.contains("You only classify routing") {
                return AsyncThrowingStream { c in
                    c.yield("none")
                    c.finish()
                }
            }
            if prompt.contains("你只做对话行为分类") || prompt.contains("dialogue act") {
                return AsyncThrowingStream { c in
                    c.yield("{\"act\":\"new_task\",\"target_previous_result\":false}")
                    c.finish()
                }
            }
            let chunks = queue.withValue { items -> [String] in
                items.isEmpty ? [] : items.removeFirst()
            }
            return AsyncThrowingStream { c in
                for chunk in chunks {
                    c.yield(chunk)
                }
                c.finish()
            }
        }
        return queue
    }

    private func waitUntilNotProcessing(_ engine: AgentEngine, timeoutSeconds: TimeInterval = 3.0) async {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if !engine.isProcessing && !engine.isModelGenerating && engine.activeTurnTask == nil {
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func makeSolidImage(size: CGSize, color: UIColor = .systemBlue) -> UIImage {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            color.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
    }

    // MARK: - 1. ProcessInput 端到端主循环、拒入、多模态、中止与结算

    func testProcessInputIgnoresWhitespaceAndRejectsNotReadyOrBusyWithDedup() async throws {
        let inference = ScriptedInferenceService()
        let catalog = InMemoryModelCatalog(localModels: [.gemma4E2B])
        let installer = InMemoryModelInstaller()
        let lan = LANConnectionManager(
            bindings: BindingStore(defaults: makeIsolatedDefaults(), credentialStore: InMemoryCredentialStore()),
            session: StubURLProtocol.makeSession()
        )
        let sessionStore = ChatSessionStore(
            sessionsDirectory: try makeTempDir(prefix: "ProcessInputReject"),
            defaults: makeIsolatedDefaults()
        )
        let engine = AgentEngine(
            inference: inference,
            catalog: catalog,
            installer: installer,
            lan: lan,
            sessionStore: sessionStore
        )
        engine.setSessionPersistenceEnabled(false)

        // 纯空白输入直接忽略
        await engine.processInput("   \n\t  ")
        XCTAssertTrue(engine.messages.isEmpty)
        XCTAssertFalse(engine.isProcessing)

        // 未加载模型时拒绝生成并提示模型仍在启动
        await engine.processInput("你好")
        XCTAssertEqual(engine.messages.count, 2)
        XCTAssertEqual(engine.messages[0].role, .user)
        XCTAssertEqual(engine.messages[1].role, .system)
        XCTAssertTrue(engine.messages[1].content.contains("模型还在启动"))
        XCTAssertFalse(engine.isProcessing)

        // 正在处理时并发重入：写入忙碌提示且连续重复调用不刷屏
        engine.isProcessing = true
        await engine.processInput("第二次输入")
        let countAfterFirstBusy = engine.messages.count
        XCTAssertEqual(engine.messages.last?.role, .system)
        XCTAssertTrue(engine.messages.last?.content.contains("上一轮还在生成") == true)

        await engine.processInput("第三次输入")
        XCTAssertEqual(engine.messages.count, countAfterFirstBusy, "Identical busy banners must be deduplicated")
        engine.isProcessing = false
    }

    func testProcessInputHappyPathStreamingThinkingCleanupEmptyFallbackAndToolChain() async throws {
        let (engine, inference, _) = try await makeReadyEngine()
        let replyQueue = installDirectChatResponder(on: inference)

        // 1) 流式分片包含前置空白与完整回答
        replyQueue.withValue { $0.append(["   ", "你好，", "我是", " PhoneClaw。"]) }
        await engine.processInput("简单打个招呼")
        await waitUntilNotProcessing(engine)
        engine.flushPendingStreamingMessageContentUpdates()

        XCTAssertEqual(engine.messages.count, 2)
        XCTAssertEqual(engine.messages[0].role, .user)
        XCTAssertEqual(engine.messages[0].content, "简单打个招呼")
        XCTAssertEqual(engine.messages[1].role, .assistant)
        XCTAssertEqual(engine.messages[1].content, "你好，我是 PhoneClaw。")
        XCTAssertEqual(engine.coordinator.sessionState, .ready(modelID: ModelDescriptor.gemma4E2B.id, backend: "cpu"))

        // 2) 空输出回退到 emptyReplyPlaceholder
        replyQueue.withValue { $0.append(["   \n  "]) }
        await engine.processInput("再回答一次")
        await waitUntilNotProcessing(engine)
        XCTAssertEqual(engine.messages.last?.role, .assistant)
        XCTAssertEqual(engine.messages.last?.content, PromptLocale.current.emptyReplyPlaceholder)

        // 3) <tool_call> 完整闭环：流式输出工具调用 → ToolChain 执行 → 汇总最终答案
        // 使用已归属 enabled skill ("clipboard") 的工具名并由 tearDown 自动还原，确保通过 ownerSkillId 校验
        let executedCalls = LockedBox<Int>(0)
        registerTemporaryTool(RegisteredTool(
            name: "clipboard-read",
            description: "测试剪贴板读取桩",
            parameters: "",
            execute: { _ in
                executedCalls.withValue { $0 += 1 }
                return successPayload(result: "剪贴板测试内容: hello")
            }
        ))

        replyQueue.withValue {
            $0.append([
                "<tool_",
                "call>{\"name\":\"clipboard-read\",\"arguments\":{}}</tool_call>"
            ])
            $0.append(["已完成回显：hello。"])
        }

        await engine.processInput("请调用测试回显")
        await waitUntilNotProcessing(engine)

        XCTAssertEqual(executedCalls.value, 1)
        XCTAssertTrue(engine.messages.contains(where: { $0.role == .skillResult && $0.skillName == "clipboard-read" }))
        XCTAssertEqual(engine.messages.last?.role, .assistant)
        XCTAssertEqual(engine.messages.last?.content, "已完成回显：hello。")
    }

    func testProcessInputMultimodalImageAudioCancellationMemoryPressureAndError() async throws {
        let sampleImage = makeSolidImage(size: CGSize(width: 64, height: 64))

        // 0) 本地模型在低余量内存（如模拟器 headroom == 0）下必须走内存准入拒入分支而不触发底层多模态解码
        let (localEngine, localInference, _) = try await makeReadyEngine()
        if localEngine.runtimeMemoryRiskMessage(for: ModelDescriptor.gemma4E2B.id, context: .multimodalInput) != nil {
            await localEngine.processInput("", images: [sampleImage])
            await waitUntilNotProcessing(localEngine)
            XCTAssertEqual(localEngine.messages.last?.role, .system)
            XCTAssertTrue(localEngine.messages.last?.content.hasPrefix("❌ ") == true)
            XCTAssertTrue(localInference.recordedMultimodalCalls.isEmpty)
        }

        // 远程模型（requiresLocalArtifact == false）不受本机物理内存准入拦截，可完整验证多模态主循环全部分支
        let remoteMultimodal = ModelDescriptor(
            id: "remote::test-multimodal",
            displayName: "Remote Test Multimodal",
            family: .gemma4,
            artifactKind: .remoteEndpoint,
            downloadURLs: [URL(string: "https://example.com/remote-mm")!],
            fileName: "remote-mm",
            expectedFileSize: 0,
            capabilities: ModelDescriptor.gemma4E2B.capabilities,
            runtimeProfile: ModelDescriptor.gemma4E2B.runtimeProfile
        )
        let (engine, inference, _) = try await makeReadyEngine(
            extraModels: [remoteMultimodal],
            selectedModelID: remoteMultimodal.id
        )

        // 1) 纯图片无文本：使用 describeImagePromptFallback，并记录最近图片追问上下文
        inference.enqueueChunks(["这是一张", "蓝色方块图。"])
        await engine.processInput("", images: [sampleImage])
        await waitUntilNotProcessing(engine)

        XCTAssertEqual(inference.recordedMultimodalCalls.last?.imageCount, 1)
        XCTAssertEqual(inference.recordedMultimodalCalls.last?.audioCount, 0)
        XCTAssertEqual(inference.recordedMultimodalCalls.last?.prompt, PromptLocale.current.describeImagePromptFallback)
        XCTAssertEqual(engine.messages.last?.content, "这是一张蓝色方块图。")
        XCTAssertNotNil(engine.latestActiveImageFollowUpContext())

        // 2) 音频输入：注入 audioContextFormat 锚点
        let audioSnapshot = AudioCaptureSnapshot(
            pcm: [0.1, -0.2, 0.3, -0.1],
            sampleRate: 16_000,
            channelCount: 1,
            duration: 1.0
        )
        inference.enqueueResponse("音频转写完成。")
        await engine.processInput("", audio: audioSnapshot)
        await waitUntilNotProcessing(engine)

        XCTAssertEqual(inference.recordedMultimodalCalls.last?.audioCount, 1)
        XCTAssertEqual(
            inference.recordedMultimodalCalls.last?.prompt,
            String(format: PromptLocale.current.audioContextFormat, PromptLocale.current.transcribeAudioIntentFallback)
        )
        XCTAssertEqual(engine.messages.last?.content, "音频转写完成。")

        // 3) 多模态内存熔断：保留已流式输出的半截正文，并触发 KV 重置
        let kvBefore = inference.resetKVCount
        inference.generateMultimodalHandler = { _, _, _, _ in
            AsyncThrowingStream { continuation in
                Task {
                    continuation.yield("图片前半段描述")
                    continuation.finish(throwing: LiteRTMemoryGuardError.headroomExhausted(availableMB: 120, floorMB: 300))
                }
            }
        }
        await engine.processInput("看下细节", images: [sampleImage])
        await waitUntilNotProcessing(engine)
        try? await Task.sleep(for: .milliseconds(30))

        XCTAssertEqual(engine.messages.last?.role, .assistant)
        XCTAssertEqual(engine.messages.last?.content, "图片前半段描述")
        XCTAssertGreaterThan(inference.resetKVCount, kvBefore)

        // 4) 多模态空缓冲内存熔断：回退为 system 错误横幅
        inference.generateMultimodalHandler = { _, _, _, _ in
            AsyncThrowingStream { continuation in
                continuation.finish(throwing: LiteRTMemoryGuardError.headroomExhausted(availableMB: 90, floorMB: 300))
            }
        }
        await engine.processInput("再看一次", images: [sampleImage])
        await waitUntilNotProcessing(engine)
        XCTAssertEqual(engine.messages.last?.role, .system)
        XCTAssertTrue(engine.messages.last?.content.hasPrefix("❌ ") == true)

        // 5) 多模态取消错误：清空游标保留干净 assistant 状态
        inference.generateMultimodalHandler = { _, _, _, _ in
            AsyncThrowingStream { continuation in
                continuation.finish(throwing: CancellationError())
            }
        }
        await engine.processInput("取消这次看图", images: [sampleImage])
        await waitUntilNotProcessing(engine)
        XCTAssertEqual(engine.messages.last?.role, .assistant)
        XCTAssertFalse(engine.messages.last?.content.contains("▍") == true)

        // 6) 多模态普通错误：转为 system 错误提示
        inference.generateMultimodalHandler = { _, _, _, _ in
            AsyncThrowingStream { continuation in
                continuation.finish(throwing: NSError(domain: "TestMM", code: 9, userInfo: [NSLocalizedDescriptionKey: "decoder exploded"]))
            }
        }
        await engine.processInput("触发错误", images: [sampleImage])
        await waitUntilNotProcessing(engine)
        XCTAssertEqual(engine.messages.last?.role, .system)
        XCTAssertTrue(engine.messages.last?.content.contains("decoder exploded") == true)
    }

    func testProcessInputTextCancellationMemoryAbortAndErrorClassificationHelpers() async throws {
        let (engine, inference, _) = try await makeReadyEngine()

        // 错误分类辅助矩阵
        XCTAssertTrue(engine.isUserCancellationError(CancellationError()))
        XCTAssertTrue(engine.isUserCancellationError(URLError(.cancelled)))
        XCTAssertTrue(engine.isUserCancellationError(NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)))
        XCTAssertTrue(engine.isUserCancellationError(NSError(domain: "X", code: 1, userInfo: [NSLocalizedDescriptionKey: "Request was canceled by user"])))
        XCTAssertFalse(engine.isUserCancellationError(NSError(domain: "X", code: 2, userInfo: [NSLocalizedDescriptionKey: "network timeout"])))

        XCTAssertTrue(engine.isMemoryPressureAbortError(LiteRTMemoryGuardError.headroomExhausted(availableMB: 100, floorMB: 300)))
        XCTAssertTrue(engine.isMemoryPressureAbortError(NSError(domain: "M", code: 1, userInfo: [NSLocalizedDescriptionKey: "可用内存不足，已中止"])))
        XCTAssertTrue(engine.isMemoryPressureAbortError(NSError(domain: "M", code: 2, userInfo: [NSLocalizedDescriptionKey: "out of memory"])))
        XCTAssertFalse(engine.isMemoryPressureAbortError(NSError(domain: "M", code: 3, userInfo: [NSLocalizedDescriptionKey: "bad gateway"])))

        // runtimeToolScope
        let sampleSkill = PromptBuilder.PreloadedSkill(
            id: "s1",
            displayName: "S1",
            type: .device,
            activationMode: .prompt,
            body: "body",
            allowedTools: ["t1", "t2"],
            compactSchema: "schema"
        )
        XCTAssertTrue(engine.runtimeToolScope(for: [sampleSkill], shouldUseFullAgentPrompt: false).toolNames.isEmpty)
        XCTAssertEqual(engine.runtimeToolScope(for: [sampleSkill], shouldUseFullAgentPrompt: true).toolNames, ["t1", "t2"])

        // 文本路径内存压力中止（保留正文，若正在流式输出 <tool_call> 则不把半截工具调用泄漏给用户）
        inference.generateHandler = { _ in
            AsyncThrowingStream { continuation in
                Task {
                    continuation.yield("<tool_call>{\"name\":\"web-search\"")
                    continuation.finish(throwing: LiteRTMemoryGuardError.headroomExhausted(availableMB: 80, floorMB: 300))
                }
            }
        }
        await engine.processInput("内存测试")
        await waitUntilNotProcessing(engine)
        XCTAssertEqual(engine.messages.last?.role, .system)
        XCTAssertFalse(engine.messages.last?.content.contains("<tool_call>") == true)

        // Headless streamLLM 取消 + settleAbortedHeadlessTurnIfNeeded 幂等结算
        let turnContext = await engine.beginGenerationTracking(
            turnID: UUID(),
            sessionID: engine.sessionStore.currentSessionID,
            userMessageID: UUID(),
            isFirstMessage: false
        )
        XCTAssertNotNil(turnContext)
        engine.messages.append(ChatMessage(role: .assistant, content: "▍"))
        let placeholderIdx = engine.messages.count - 1

        inference.generateHandler = { _ in
            AsyncThrowingStream { continuation in
                Task {
                    continuation.yield("可见草稿内容")
                    continuation.finish(throwing: CancellationError())
                }
            }
        }
        let headlessResult = await engine.streamLLM(
            prompt: "headless",
            images: [],
            turnContext: turnContext,
            capturesUserVisibleDraft: true
        )
        XCTAssertNil(headlessResult)

        engine.settleAbortedHeadlessTurnIfNeeded(for: turnContext, targetMessageIndex: placeholderIdx)
        XCTAssertEqual(engine.messages[placeholderIdx].content, "可见草稿内容")
        // 再次调用必须被幂等闸门跳过
        let countBeforeSecond = engine.messages.count
        engine.settleAbortedHeadlessTurnIfNeeded(for: turnContext, targetMessageIndex: placeholderIdx, draftFallback: "不应覆写")
        XCTAssertEqual(engine.messages[placeholderIdx].content, "可见草稿内容")
        XCTAssertEqual(engine.messages.count, countBeforeSecond)
    }

    // MARK: - 2. WebResearchCoordinator 查询规划、重搜、策展与源降级

    func testWebResearchCoordinatorQueryPlanSanitizationAndEvidenceCuration() async throws {
        let (engine, inference, _) = try await makeReadyEngine()

        // sanitizedWebQueryPlan：空白归一、长度上下界、拦截控制块与花括号、大小写去重、上限 4、全过滤时回退
        let cleaned = engine.sanitizedWebQueryPlan(
            [
                "a",
                "  Swift   6\nConcurrency  ",
                "swift 6 concurrency",
                "<tool_call>{\"x\":1}</tool_call>",
                "bad {json} query",
                String(repeating: "x", count: 121),
                "Query Two",
                "Query Three",
                "Query Four",
                "Query Five Capped",
            ],
            userQuestion: "用户问题",
            initialQuery: "初始查询"
        )
        XCTAssertEqual(cleaned, ["Swift 6 Concurrency", "Query Two", "Query Three", "Query Four"])

        let fallback = engine.sanitizedWebQueryPlan(["x", "{bad}"], userQuestion: "备选问题", initialQuery: "")
        XCTAssertEqual(fallback, ["备选问题"])

        // modelPlannedWebQueries：空入参直接短路不调 LLM
        let emptyPlan = await engine.modelPlannedWebQueries(userQuestion: "  ", initialQuery: "", images: [])
        XCTAssertTrue(emptyPlan.isEmpty)
        XCTAssertTrue(inference.recordedPrompts.isEmpty)

        // 合法 JSON 规划与非法输出降级
        inference.enqueueResponse("{\"queries\": [\"Apple M5 specs\", \"M5 benchmark\"]}")
        let validPlan = await engine.modelPlannedWebQueries(userQuestion: "M5 芯片规格", initialQuery: "M5", images: [])
        XCTAssertEqual(validPlan, ["Apple M5 specs", "M5 benchmark"])

        inference.enqueueResponse("not json at all")
        let badPlan = await engine.modelPlannedWebQueries(userQuestion: "M5", initialQuery: "M5", images: [])
        XCTAssertTrue(badPlan.isEmpty)

        // webEvidenceCandidatesText：优先 evidence_pack.chunks + 补充 results、去重、短文本过滤
        let detail = jsonString([
            "success": true,
            "evidence_pack": [
                "sufficiency": "partial",
                "chunks": [
                    [
                        "title": "主文章",
                        "host": "news.example.com",
                        "published_at": "2026-12-07",
                        "text": "这是一段足够长的正文证据内容，明确说明新版本支持端侧多线程调度与低内存推理。",
                        "url": "https://news.example.com/article?utm=1"
                    ],
                    [
                        "title": "太短被过滤",
                        "host": "short.example.com",
                        "text": "太短",
                        "url": "https://short.example.com/x"
                    ]
                ]
            ],
            "results": [
                [
                    // 与 chunk 同 URL（仅 query 不同）且前 48 字相同 → 去重
                    "title": "主文章重复",
                    "host": "news.example.com",
                    "snippet": "这是一段足够长的正文证据内容，明确说明新版本支持端侧多线程调度与低内存推理。",
                    "url": "http://news.example.com/article#top"
                ],
                [
                    "title": "第二来源",
                    "host": "docs.example.org",
                    "snippet": "官方文档进一步补充了新版本的兼容性矩阵与内存占用指标，可供综合汇总。",
                    "url": "https://docs.example.org/spec"
                ]
            ]
        ])
        let candidates = engine.webEvidenceCandidatesText(fromToolResultDetail: detail)
        XCTAssertTrue(candidates.contains("[来源1] 主文章"))
        XCTAssertTrue(candidates.contains("[来源2] 第二来源"))
        XCTAssertFalse(candidates.contains("主文章重复"))
        XCTAssertFalse(candidates.contains("太短被过滤"))

        // curateWebEvidence：正常摘要 / 无相关事实 / 含 <tool_call> / 过短候选短路
        inference.enqueueResponse("新版本支持端侧多线程调度与低内存推理 [来源1]。")
        let digest = await engine.curateWebEvidence(userQuestion: "新版本特性", toolResultDetail: detail, images: [])
        XCTAssertEqual(digest, "新版本支持端侧多线程调度与低内存推理 [来源1]。")

        inference.enqueueResponse("无相关事实")
        let noFacts = await engine.curateWebEvidence(userQuestion: "无关问题", toolResultDetail: detail, images: [])
        XCTAssertNil(noFacts)

        inference.enqueueResponse("<tool_call>{\"name\":\"web-search\"}</tool_call>")
        let toolLeak = await engine.curateWebEvidence(userQuestion: "测试", toolResultDetail: detail, images: [])
        XCTAssertNil(toolLeak)

        let tooShort = await engine.curateWebEvidence(userQuestion: "短", toolResultDetail: "{}", images: [])
        XCTAssertNil(tooShort)
    }

    func testWebResearchCoordinatorReplanAndFallbackFetchIncludingSessionGuard() async throws {
        let (engine, inference, _) = try await makeReadyEngine()

        // webSearchResultNeedsReplan & webSearchResultNeedsFetch & compactWebSearchDetailForReplan
        let directDetail = jsonString(["success": true, "answerability": "direct", "direct_answer_result_count": 0])
        XCTAssertFalse(engine.webSearchResultNeedsReplan(directDetail))
        XCTAssertFalse(engine.webSearchResultNeedsFetch(directDetail))

        let sufficientPack = jsonString([
            "success": true,
            "answerability": "needs_fetch",
            "evidence_pack": ["sufficiency": "sufficient", "chunk_count": 3, "fetched_document_count": 2]
        ])
        XCTAssertFalse(engine.webSearchResultNeedsReplan(sufficientPack))

        let weakDetail = jsonString([
            "success": true,
            "answerability": "needs_fetch",
            "direct_answer_result_count": 0,
            "query_plan": ["planner": "tool_default", "queries": ["old query"]],
            "evidence_pack": ["sufficiency": "weak", "chunk_count": 1, "fetched_document_count": 0],
            "results": [
                ["title": "Site A", "host": "a.example.com", "url": "https://a.example.com/1?ref=x", "confidence": "medium", "needs_fetch": true, "rank": 1],
                ["title": "Site B", "host": "b.example.com", "url": "https://b.example.com/2", "confidence": "medium", "needs_fetch": true, "rank": 2]
            ]
        ])
        XCTAssertTrue(engine.webSearchResultNeedsReplan(weakDetail))
        XCTAssertTrue(engine.webSearchResultNeedsFetch(weakDetail))
        XCTAssertEqual(engine.webSearchQueries(fromDetail: weakDetail), ["old query"])
        let compact = engine.compactWebSearchDetailForReplan(weakDetail)
        XCTAssertTrue(compact.contains("queries: old query"))
        XCTAssertTrue(compact.contains("answerability: needs_fetch"))
        XCTAssertTrue(compact.contains("1. Site A"))

        // normalizedSourceKey：忽略 scheme / query / fragment 与大小写差异
        XCTAssertEqual(
            engine.normalizedSourceKey("HTTP://A.Example.com/1?ref=x#frag"),
            engine.normalizedSourceKey("https://a.example.com/1")
        )

        // 重搜过滤掉旧 query，并触发第二轮 web-search
        let secondPassQueries = LockedBox<[String]>([])
        registerTemporaryTool(RegisteredTool(
            name: "web-search",
            description: "stub web-search",
            parameters: "query: string",
            execute: { _ in successPayload(result: "二轮检索完成", extras: ["answerability": "direct"]) },
            executeCanonical: { args in
                let planned = (args["planned_queries"] as? [String]) ?? []
                secondPassQueries.value = planned
                let detail = successPayload(result: "二轮检索完成", extras: ["answerability": "direct"])
                return CanonicalToolResult(success: true, summary: "二轮检索完成", detail: detail)
            }
        ))

        inference.enqueueResponse("{\"queries\": [\"OLD QUERY\", \"better refined query\"]}")
        let retrySearch = await engine.retryWebSearchWithReplannedQueriesIfNeeded(
            searchDetail: weakDetail,
            userQuestion: "查最新价格",
            images: []
        )
        XCTAssertNotNil(retrySearch)
        XCTAssertEqual(secondPassQueries.value, ["better refined query"])

        // automaticWebFetchFromSearchResult & retryWebAnswerWithFallbackSourceIfNeeded
        let fetchedURLs = LockedBox<[String]>([])
        registerTemporaryTool(RegisteredTool(
            name: "web-fetch",
            description: "stub web-fetch",
            parameters: "url: string",
            execute: { _ in "{}" },
            executeCanonical: { args in
                let url = (args["url"] as? String) ?? ""
                fetchedURLs.withValue { $0.append(url) }
                if url.contains("a.example.com") {
                    let bad = failurePayload(error: "403 forbidden")
                    return CanonicalToolResult(success: false, summary: "失败", detail: bad)
                }
                let good = successPayload(
                    result: "详细正文内容：当前价格为 199 元，2026-12-07 官方发布完整参数说明。",
                    extras: [
                        "url": url,
                        "title": "Site B 官方说明",
                        "content": String(repeating: "详细正文内容：当前价格为 199 元，2026-12-07 官方发布完整参数说明。", count: 10),
                        "quality": "high"
                    ]
                )
                return CanonicalToolResult(success: true, summary: "当前价格为 199 元", detail: good)
            }
        ))

        let autoFetched = await engine.automaticWebFetchFromSearchResult(weakDetail, userQuestion: "当前价格是多少")
        XCTAssertNotNil(autoFetched)
        XCTAssertEqual(fetchedURLs.value, ["https://a.example.com/1?ref=x", "https://b.example.com/2"])

        // fallbackWebFetchFromRecentSearch + retryWebAnswerWithFallbackSourceIfNeeded
        fetchedURLs.value = []
        engine.messages.append(ChatMessage(role: .user, content: "当前价格是多少"))
        engine.messages.append(ChatMessage(
            role: .skillResult,
            content: weakDetail,
            skillName: "web-search",
            skillResultKind: .toolExecution
        ))
        let attemptedDetail = successPayload(
            result: "页面受限",
            extras: ["url": "https://a.example.com/1"]
        )
        inference.enqueueResponse("根据官方说明，当前价格为 199 元。")

        let retried = await engine.retryWebAnswerWithFallbackSourceIfNeeded(
            answer: "抱歉，无法获取足够信息。",
            followUpToolName: "web-fetch",
            toolResultDetail: attemptedDetail,
            userQuestion: "当前价格是多少",
            images: []
        )
        XCTAssertNotNil(retried)
        XCTAssertEqual(retried?.answer, "根据官方说明，当前价格为 199 元。")
        XCTAssertEqual(fetchedURLs.value, ["https://b.example.com/2"], "Already attempted URL must be excluded")

        // 会话切换守卫：fallback web-fetch 挂起期间切换新会话，严禁把旧会话 .skillResult 写入新会话
        let fetchEntered = AsyncSignal()
        let allowFetchComplete = AsyncSignal()
        registerTemporaryTool(RegisteredTool(
            name: "web-fetch",
            description: "blocking stub web-fetch",
            parameters: "url: string",
            execute: { _ in "{}" },
            executeCanonical: { args in
                let url = (args["url"] as? String) ?? ""
                fetchEntered.signal()
                await allowFetchComplete.wait()
                let good = successPayload(
                    result: "挂起后返回的内容",
                    extras: [
                        "url": url,
                        "content": String(repeating: "详细正文内容：当前价格为 199 元，2026-12-07 官方发布完整参数说明。", count: 10)
                    ]
                )
                return CanonicalToolResult(success: true, summary: "挂起返回", detail: good)
            }
        ))

        let retryTask = Task { @MainActor in
            await engine.retryWebAnswerWithFallbackSourceIfNeeded(
                answer: "抱歉，无法获取足够信息。",
                followUpToolName: "web-fetch",
                toolResultDetail: attemptedDetail,
                userQuestion: "当前价格是多少",
                images: []
            )
        }
        let entered = await fetchEntered.wait(timeoutSeconds: 2.0)
        XCTAssertTrue(entered)

        engine.startNewSession()
        let newSessionMessageCount = engine.messages.count
        allowFetchComplete.signal()
        let abortedRetry = await retryTask.value
        XCTAssertNil(abortedRetry)
        XCTAssertEqual(engine.messages.count, newSessionMessageCount, "Session switch during fallback fetch must not append skillResult to new session")
    }

    // MARK: - 3. ImageFollowUp 上下文管理、路由判定、修复与切换会话安全守卫

    func testImageFollowUpContextLifecycleRoutingRepairAndStaleSessionGuard() async throws {
        let (engine, inference, _) = try await makeReadyEngine()

        let img1 = ChatImageAttachment(image: makeSolidImage(size: CGSize(width: 24, height: 24), color: .red))!
        let img2 = ChatImageAttachment(image: makeSolidImage(size: CGSize(width: 24, height: 24), color: .green))!
        let img3 = ChatImageAttachment(image: makeSolidImage(size: CGSize(width: 24, height: 24), color: .blue))!
        let img4 = ChatImageAttachment(image: makeSolidImage(size: CGSize(width: 24, height: 24), color: .yellow))!

        // 空附件忽略；同附件原地刷新；上限 3 条；消耗 3 次后弹出
        engine.recordRecentImageFollowUpContext(attachments: [], assistantSummary: "ignored")
        XCTAssertNil(engine.latestActiveImageFollowUpContext())

        engine.recordRecentImageFollowUpContext(attachments: [img1], assistantSummary: "  图1初版  ")
        engine.recordRecentImageFollowUpContext(attachments: [img1], assistantSummary: "图1更新")
        XCTAssertEqual(engine.recentImageFollowUpContexts.count, 1)
        XCTAssertEqual(engine.latestActiveImageFollowUpContext()?.assistantSummary, "图1更新")

        engine.recordRecentImageFollowUpContext(attachments: [img2], assistantSummary: "图2")
        engine.recordRecentImageFollowUpContext(attachments: [img3], assistantSummary: "图3")
        engine.recordRecentImageFollowUpContext(attachments: [img4], assistantSummary: "图4")
        XCTAssertEqual(engine.recentImageFollowUpContexts.count, 3)
        XCTAssertEqual(engine.latestActiveImageFollowUpContext()?.assistantSummary, "图4")

        engine.consumeActiveImageFollowUpContext()
        engine.consumeActiveImageFollowUpContext()
        XCTAssertEqual(engine.latestActiveImageFollowUpContext()?.remainingTextFollowUps, 1)
        engine.consumeActiveImageFollowUpContext()
        XCTAssertEqual(engine.latestActiveImageFollowUpContext()?.assistantSummary, "图3")

        // classifyImageFollowUpRoute 全部分支
        let cases: [(String, ImageFollowUpRoute)] = [
            ("RE_MULTIMODAL", .reMultimodal),
            ("IMAGE_TEXT", .imageText),
            ("NORMAL_TEXT", .normalText),
            ("YES", .reMultimodal),
            ("NO", .imageText),
            ("UNEXPECTED_TOKEN", .normalText),
        ]
        for (raw, expected) in cases {
            inference.enqueueResponse(raw)
            let route = await engine.classifyImageFollowUpRoute(assistantSummary: "图里有只猫", userQuestion: "什么颜色")
            XCTAssertEqual(route, expected, "Failed for raw decision \(raw)")
        }

        // needsImageFollowUpTextRepair & imageFollowUpFallbackReply
        XCTAssertFalse(engine.needsImageFollowUpTextRepair(""))
        XCTAssertFalse(engine.needsImageFollowUpTextRepair("这是一个完整句子。"))
        XCTAssertFalse(engine.needsImageFollowUpTextRepair("Complete sentence!"))
        XCTAssertTrue(engine.needsImageFollowUpTextRepair("半截句子，"))
        XCTAssertTrue(engine.needsImageFollowUpTextRepair("缺少标点结尾"))

        XCTAssertEqual(engine.imageFollowUpFallbackReply(from: "完整回答。", assistantSummary: "旧摘要"), "完整回答。")
        XCTAssertEqual(engine.imageFollowUpFallbackReply(from: "半截，", assistantSummary: "旧摘要"), "旧摘要")
        XCTAssertEqual(engine.imageFollowUpFallbackReply(from: "半截，", assistantSummary: ""), "半截。")
        XCTAssertEqual(engine.imageFollowUpFallbackReply(from: "半截无标点", assistantSummary: ""), "半截无标点。")
        XCTAssertEqual(engine.imageFollowUpFallbackReply(from: "", assistantSummary: ""), PromptLocale.current.cannotDetermineFromLastImage)

        // streamImageFollowUpStableReply：成功修复、含 <tool_call> 回退、修复仍不完整回退
        engine.messages = [ChatMessage(role: .assistant, content: "▍")]
        inference.enqueueResponse("猫是橘白色的。")
        let repaired = await engine.streamImageFollowUpStableReply(
            cleanedDraft: "猫是橘白",
            assistantSummary: "图里有一只橘白猫",
            userQuestion: "它是什么颜色",
            msgIndex: 0
        )
        XCTAssertEqual(repaired, "猫是橘白色的。")

        inference.enqueueResponse("<tool_call>{\"name\":\"web-search\",\"arguments\":{\"query\":\"cat\"}}</tool_call>")
        let toolFallback = await engine.streamImageFollowUpStableReply(
            cleanedDraft: "猫是橘白",
            assistantSummary: "图里有一只橘白猫",
            userQuestion: "颜色",
            msgIndex: 0
        )
        XCTAssertEqual(toolFallback, "图里有一只橘白猫")

        // 回归测试：processInput 走 imageText 修复分支时，若修复等待期间切换了会话，严禁覆盖新会话消息
        engine.clearRecentImageFollowUpContexts()
        engine.messages = []
        engine.recordRecentImageFollowUpContext(attachments: [img1], assistantSummary: "图里有蓝天白云。")

        let repairStarted = AsyncSignal()
        let allowRepairFinish = AsyncSignal()
        let callIndex = LockedBox<Int>(0)
        inference.generateHandler = { _ in
            let idx = callIndex.withValue { value -> Int in
                value += 1
                return value
            }
            if idx == 1 {
                // classifyImageFollowUpRoute
                return AsyncThrowingStream { c in c.yield("IMAGE_TEXT"); c.finish() }
            } else if idx == 2 {
                // imageFollowUp text draft
                return AsyncThrowingStream { c in c.yield("图里主要是蓝天"); c.finish() }
            } else {
                // streamImageFollowUpStableReply 挂起，等待测试中途切会话
                return AsyncThrowingStream { c in
                    Task {
                        repairStarted.signal()
                        await allowRepairFinish.wait()
                        c.yield("不应写入新会话的修复结果。")
                        c.finish()
                    }
                }
            }
        }

        await engine.processInput("天空是什么颜色")
        let enteredRepair = await repairStarted.wait(timeoutSeconds: 2.0)
        XCTAssertTrue(enteredRepair)

        // 修复在途期间切换新会话，并放入一条新消息
        engine.startNewSession()
        engine.messages = [ChatMessage(role: .assistant, content: "新会话原有消息")]
        allowRepairFinish.signal()
        try? await Task.sleep(for: .milliseconds(80))

        XCTAssertEqual(engine.messages.count, 1)
        XCTAssertEqual(engine.messages[0].content, "新会话原有消息", "Stale image follow-up repair must never overwrite new session messages")
    }

    // MARK: - 4. PhoneGroundPayloadNormalizer 载荷校验、补全与失败标记

    func testPhoneGroundPayloadNormalizerRecoversMissingMetadataEvidencePackAndFlagsInvalid() async throws {
        let (engine, _, _) = try await makeReadyEngine()

        // 1) 无契约 / .none 契约透传不变
        let passthrough = engine.normalizePhoneGroundPayload(toolName: "calendar-create-event", detail: "plain text")
        XCTAssertEqual(passthrough.detail, "plain text")
        XCTAssertTrue(passthrough.recoveredIssues.isEmpty)
        XCTAssertTrue(passthrough.remainingIssues.isEmpty)

        // 2) 注册 groundedDataSummary 与 groundedSources 测试工具
        let dataContract = PhoneGroundToolContract(
            evidenceTypes: [.health],
            answerContract: .groundedDataSummary,
            freshness: .userScopedData
        )
        let webContract = PhoneGroundToolContract(
            evidenceTypes: [.web],
            answerContract: .groundedSources,
            freshness: .realtime
        )
        registerTemporaryTool(RegisteredTool(
            name: "pg-test-health",
            description: "test",
            parameters: "",
            phoneGroundContract: dataContract,
            execute: { _ in "{}" }
        ))
        registerTemporaryTool(RegisteredTool(
            name: "pg-test-web",
            description: "test",
            parameters: "",
            phoneGroundContract: webContract,
            execute: { _ in "{}" }
        ))

        // 3) 非 JSON 载荷返回 remainingIssues
        let nonJSON = engine.normalizePhoneGroundPayload(toolName: "pg-test-health", detail: "not-json")
        XCTAssertEqual(nonJSON.remainingIssues, ["payload is not JSON"])

        // 4) 缺失 phone_ground 与 evidence_pack 时自动补全并恢复合法
        let rawHealth = jsonString(["success": true, "result": "今日步数 8000 步"])
        let recoveredHealth = engine.normalizePhoneGroundPayload(toolName: "pg-test-health", detail: rawHealth)
        XCTAssertEqual(recoveredHealth.recoveredIssues, ["missing phone_ground metadata", "groundedDataSummary missing evidence_pack"])
        XCTAssertTrue(recoveredHealth.remainingIssues.isEmpty)

        let parsedHealth = try XCTUnwrap(engine.parsedToolPayload(from: recoveredHealth.detail))
        let pg = try XCTUnwrap(parsedHealth["phone_ground"] as? [String: Any])
        XCTAssertEqual(pg["privacy"] as? String, "device_local")
        XCTAssertEqual(pg["evidence_type"] as? String, "health")
        let pack = try XCTUnwrap(parsedHealth["evidence_pack"] as? [String: Any])
        XCTAssertEqual(pack["item_count"] as? Int, 1)

        // 5) groundedSources 缺少 URL → 不可恢复，附加 phone_ground_validation.status = "invalid"
        let webNoURL = jsonString(["success": true, "result": "没有来源链接的结果"])
        let invalidWeb = engine.normalizePhoneGroundPayload(toolName: "pg-test-web", detail: webNoURL)
        XCTAssertFalse(invalidWeb.remainingIssues.isEmpty)
        XCTAssertTrue(invalidWeb.remainingIssues.contains(where: { $0.contains("no source URL") }))
        let parsedWeb = try XCTUnwrap(engine.parsedToolPayload(from: invalidWeb.detail))
        let validationObj = try XCTUnwrap(parsedWeb["phone_ground_validation"] as? [String: Any])
        XCTAssertEqual(validationObj["status"] as? String, "invalid")

        // 6) validatePhoneGroundPayload 字段错配检测
        let mismatchedPayload: [String: Any] = [
            "success": true,
            "phone_ground": [
                "evidence_type": "contacts",
                "answer_contract": "grounded_sources",
                "freshness": "current_web"
            ],
            "evidence_pack": [
                "source_type": "contacts",
                "item_count": 2,
                "items": []
            ]
        ]
        let validation = engine.validatePhoneGroundPayload(
            toolName: "pg-test-health",
            contract: dataContract,
            payload: mismatchedPayload
        )
        XCTAssertFalse(validation.isValid)
        XCTAssertGreaterThanOrEqual(validation.issues.count, 5)

        // 7) privacy 分类与 finalizeExecutedToolResultDetail 串联请求注解
        XCTAssertEqual(engine.phoneGroundPrivacy(for: webContract), "public_web")
        XCTAssertEqual(engine.phoneGroundPrivacy(for: dataContract), "device_local")
        XCTAssertEqual(
            engine.phoneGroundPrivacy(for: PhoneGroundToolContract(evidenceTypes: [.calendar], answerContract: .none)),
            "local_or_user_scoped"
        )
        let finalized = engine.finalizeExecutedToolResultDetail(
            rawHealth,
            toolName: "pg-test-health",
            arguments: ["days": 7]
        )
        let finalizedObj = try XCTUnwrap(engine.parsedToolPayload(from: finalized))
        let req = try XCTUnwrap(finalizedObj["phoneclaw_tool_request"] as? [String: Any])
        XCTAssertEqual(req["tool"] as? String, "pg-test-health")
    }

    // MARK: - 5. PreloadedSkillToolFallback 参数提取、数字修正与回退执行

    func testPreloadedSkillToolFallbackAutoCallIntegerCorrectionAndExtraction() async throws {
        let (engine, inference, _) = try await makeReadyEngine()

        // lastIntegerMention 边界：提取最后一个 1-3 位整数，忽略小数和 4 位以上数字
        XCTAssertEqual(engine.lastIntegerMention(in: "体温 36.5 改成看最近 14 天"), 14)
        XCTAssertEqual(engine.lastIntegerMention(in: "从 7 天改成 30 天"), 30)
        XCTAssertNil(engine.lastIntegerMention(in: "2026年 3.14 没整数"))

        // correctableIntegerArgumentKey：优先 days，否则唯一数字键，多个数字键返 nil
        XCTAssertEqual(engine.correctableIntegerArgumentKey(in: ["days": 7, "limit": 20]), "days")
        XCTAssertEqual(engine.correctableIntegerArgumentKey(in: ["metric": "steps", "count": 5]), "count")
        XCTAssertNil(engine.correctableIntegerArgumentKey(in: ["a": 1, "b": 2]))
        XCTAssertNil(engine.correctableIntegerArgumentKey(in: ["metric": "steps"]))

        // fallbackReplyAfterPreloadedSkillFallbackFailure：过滤空串/结构化中间 JSON/提示回显；保留普通回答
        XCTAssertEqual(engine.fallbackReplyAfterPreloadedSkillFallbackFailure(""), PromptLocale.current.emptyReplyPlaceholder)
        XCTAssertEqual(
            engine.fallbackReplyAfterPreloadedSkillFallbackFailure("{\"tool\":\"health-report\",\"arguments\":{\"days\":7}}"),
            PromptLocale.current.emptyReplyPlaceholder
        )
        XCTAssertEqual(engine.fallbackReplyAfterPreloadedSkillFallbackFailure("普通自然语言答复。"), "普通自然语言答复。")

        // annotateToolResultDetailWithRequest + priorToolRequest 往返
        let annotated = engine.annotateToolResultDetailWithRequest(
            jsonString(["success": true, "result": "最近 7 天步数"]),
            toolName: "health-report",
            arguments: ["days": 7]
        )
        let artifact = RecentContextArtifact(
            id: UUID(),
            kind: .toolResult,
            skillId: "health",
            skillDisplayName: "Health",
            toolName: "health-report",
            visibleAnswer: "最近 7 天步数",
            summary: "最近 7 天步数",
            detail: annotated,
            supportsRefresh: true
        )
        let priorReq = try XCTUnwrap(engine.priorToolRequest(from: artifact))
        XCTAssertEqual(priorReq.toolName, "health-report")
        XCTAssertEqual(priorReq.arguments["days"] as? Int, 7)

        // 把带 phoneclaw_tool_request 的 skillResult 与当前轮的新 .user 消息放进 messages，
        // 检验 latestRefreshablePriorToolArtifact / inferredPriorToolScopeForCorrection / correctedPriorToolCall
        engine.messages = [
            ChatMessage(role: .user, content: "最近7天健康报告"),
            ChatMessage(role: .skillResult, content: annotated, skillName: "health-report", skillResultKind: .toolExecution),
            ChatMessage(role: .assistant, content: "最近7天健康报告已生成。"),
            ChatMessage(role: .user, content: "改成 14 天")
        ]
        let healthPreloaded = PromptBuilder.PreloadedSkill(
            id: "health",
            displayName: "Health",
            type: .device,
            activationMode: .prompt,
            body: "health body",
            allowedTools: ["health-activity-summary", "health-query", "health-report"],
            compactSchema: "schema"
        )
        XCTAssertEqual(
            engine.inferredPriorToolScopeForCorrection(
                skillIds: ["health"],
                preloadedSkills: [healthPreloaded],
                userQuestion: "改成 14 天"
            ),
            ["health-report"]
        )
        let corrected = engine.correctedPriorToolCall(userQuestion: "改成 14 天", scopedToolNames: ["health-report"])
        XCTAssertEqual(corrected?.name, "health-report")
        XCTAssertEqual(corrected?.arguments["days"] as? Int, 14)
        // 数字未变化时返回 nil，避免重复调用
        XCTAssertNil(engine.correctedPriorToolCall(userQuestion: "改成 7 天", scopedToolNames: ["health-report"]))

        // autoToolCallForLoadedSkills：单无参工具自动触发
        let singleAuto = engine.autoToolCallForLoadedSkills(
            skillIds: ["health"],
            allowedToolNames: ["health-activity-summary"]
        )
        XCTAssertEqual(singleAuto?.name, "health-activity-summary")
        XCTAssertNil(engine.autoToolCallForLoadedSkills(skillIds: ["health"], allowedToolNames: ["health-report"]))
        XCTAssertTrue(engine.canFallbackToPreloadedSkillTool(skillIds: ["health"], preloadedSkills: [healthPreloaded]))

        // extractToolCallForLoadedSkills：单工具路径（成功 / 澄清 / 非法参数失败）
        inference.enqueueResponse("{\"days\": 30}")
        let singleOK = await engine.extractToolCallForLoadedSkills(
            originalPrompt: "base",
            userQuestion: "最近30天健康报告",
            skillInstructions: "instructions",
            skillIds: ["health"],
            images: [],
            allowedToolNames: ["health-report"]
        )
        if case .toolCall(let name, let args) = singleOK {
            XCTAssertEqual(name, "health-report")
            XCTAssertEqual(args["days"] as? Int, 30)
        } else {
            XCTFail("Expected .toolCall, got \(singleOK)")
        }

        inference.enqueueResponse("{\"_needs_clarification\": \"请问要查最近几天？\"}")
        let singleClarify = await engine.extractToolCallForLoadedSkills(
            originalPrompt: "base",
            userQuestion: "查健康",
            skillInstructions: "instructions",
            skillIds: ["health"],
            images: [],
            allowedToolNames: ["health-report"]
        )
        if case .needsClarification(let q) = singleClarify {
            XCTAssertEqual(q, "请问要查最近几天？")
        } else {
            XCTFail("Expected .needsClarification, got \(singleClarify)")
        }

        inference.enqueueResponse("{}") // 缺少必填 days
        let singleFail = await engine.extractToolCallForLoadedSkills(
            originalPrompt: "base",
            userQuestion: "查健康",
            skillInstructions: "instructions",
            skillIds: ["health"],
            images: [],
            allowedToolNames: ["health-report"]
        )
        if case .failed = singleFail {} else {
            XCTFail("Expected .failed on missing required arg")
        }

        // extractToolCallForLoadedSkills：多工具选择路径
        inference.enqueueResponse("{\"name\": \"health-query\", \"arguments\": {\"metric\": \"steps\"}}")
        let multiOK = await engine.extractToolCallForLoadedSkills(
            originalPrompt: "base",
            userQuestion: "今天步数",
            skillInstructions: "instructions",
            skillIds: ["health"],
            images: [],
            allowedToolNames: ["health-query", "health-report"]
        )
        if case .toolCall(let name, let args) = multiOK {
            XCTAssertEqual(name, "health-query")
            XCTAssertEqual(args["metric"] as? String, "steps")
        } else {
            XCTFail("Expected multi-tool .toolCall, got \(multiOK)")
        }

        // executePreloadedSkillToolFallback：澄清与提取失败回退分支
        let turnCtx = await engine.beginGenerationTracking(
            turnID: UUID(),
            sessionID: engine.sessionStore.currentSessionID,
            userMessageID: UUID(),
            isFirstMessage: false
        )
        engine.messages.append(ChatMessage(role: .assistant, content: "▍"))
        let clarifyMsgIdx = engine.messages.count - 1
        inference.enqueueResponse("{\"_needs_clarification\": \"需要提供具体天数\"}")

        await engine.executePreloadedSkillToolFallback(
            extractionPromptBase: "base",
            toolChainPrompt: "chain",
            userQuestion: "健康报告",
            skillIds: ["health"],
            preloadedSkills: [
                PromptBuilder.PreloadedSkill(
                    id: "health",
                    displayName: "Health",
                    type: .device,
                    activationMode: .prompt,
                    body: "body",
                    allowedTools: ["health-report"],
                    compactSchema: "schema"
                )
            ],
            images: [],
            msgIndex: clarifyMsgIdx,
            fallbackText: "原始文本",
            turnContext: turnCtx
        )
        XCTAssertEqual(engine.messages[clarifyMsgIdx].content, "需要提供具体天数")
        XCTAssertFalse(engine.isProcessing)
    }

    // MARK: - 6. ChatSessionStore 多会话持久化、切换、重命名、防抖保存与删除

    func testChatSessionStoreLifecycleSwitchRenameDeleteAndDebouncedSave() async throws {
        let dir = try makeTempDir(prefix: "ChatSessionStore")
        let defaults = makeIsolatedDefaults()
        let store = ChatSessionStore(sessionsDirectory: dir, defaults: defaults)

        // 空消息列表不写入磁盘
        let firstID = store.currentSessionID
        store.saveSession(id: firstID, messages: [])
        XCTAssertNil(store.loadSessionRecord(id: firstID))
        XCTAssertTrue(store.sessionSummaries.isEmpty)

        // 保存会话 1（流式游标 "▍" 应被清理）
        let s1Messages = [
            ChatMessage(role: .user, content: "规划东京三日游"),
            ChatMessage(role: .assistant, content: "第一天浅草与晴空塔▍")
        ]
        store.saveSession(id: firstID, messages: s1Messages)
        XCTAssertEqual(store.sessionSummaries.count, 1)
        let loaded1 = try XCTUnwrap(store.loadSessionRecord(id: firstID))
        XCTAssertEqual(loaded1.messages.last?.content, "第一天浅草与晴空塔")

        // 新建会话 2 并通过 flushPendingSave 落盘
        let secondID = store.newSession()
        XCTAssertNotEqual(secondID, firstID)
        let s2Messages = [
            ChatMessage(role: .user, content: "Swift 并发最佳实践"),
            ChatMessage(role: .assistant, content: "优先使用结构化并发与 actor 隔离。")
        ]
        store.flushPendingSave(messages: s2Messages)
        XCTAssertEqual(store.sessionSummaries.count, 2)

        // 重命名/更新会话摘要
        var renamedSummary = store.makeSessionSummary(id: firstID, messages: s1Messages)
        renamedSummary.title = "东京行程自定义标题"
        store.updateSessionSummary(renamedSummary)
        XCTAssertEqual(store.sessionSummaries.first(where: { $0.id == firstID })?.title, "东京行程自定义标题")

        // 切换会话回 1，并验证不存在的会话返回 nil
        let switched = store.switchToSession(id: firstID)
        XCTAssertEqual(switched?.count, 2)
        XCTAssertEqual(store.currentSessionID, firstID)
        XCTAssertNil(store.switchToSession(id: UUID()))

        // 调度防抖保存后取消，不应覆写磁盘
        store.scheduleSave { [ChatMessage(role: .user, content: "被取消的保存")] }
        store.cancelPendingSave()
        try? await Task.sleep(for: .milliseconds(420))
        XCTAssertEqual(store.loadSessionRecord(id: firstID)?.messages.first?.content, "规划东京三日游")

        // 调度防抖保存自然触发，验证落盘
        store.scheduleSave {
            [
                ChatMessage(role: .user, content: "规划东京三日游"),
                ChatMessage(role: .assistant, content: "防抖落盘新内容")
            ]
        }
        try? await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(store.loadSessionRecord(id: firstID)?.messages.last?.content, "防抖落盘新内容")

        // 删除非当前会话（返回 nil，当前会话不变）
        XCTAssertNil(store.deleteSession(id: secondID))
        XCTAssertEqual(store.currentSessionID, firstID)
        XCTAssertEqual(store.sessionSummaries.count, 1)

        // 重新从磁盘加载（跨实例重启恢复）
        let reloadedStore = ChatSessionStore(sessionsDirectory: dir, defaults: defaults)
        let restored = reloadedStore.loadPersistedSessions()
        XCTAssertEqual(reloadedStore.currentSessionID, firstID)
        XCTAssertEqual(restored.last?.content, "防抖落盘新内容")

        // 删除最后一个当前会话：切到全新空白会话
        let afterDeleteLast = reloadedStore.deleteSession(id: firstID)
        XCTAssertEqual(afterDeleteLast, [])
        XCTAssertNotEqual(reloadedStore.currentSessionID, firstID)
        XCTAssertTrue(reloadedStore.sessionSummaries.isEmpty)
    }

    // MARK: - 7. ChatAttachments 图片缩放编码与音频波形/时长生命周期

    func testChatImageAndAudioAttachmentsEncodingScalingWaveformAndEdgeCases() throws {
        // 小图原尺寸保留，大图按 1024 等比缩放
        let small = makeSolidImage(size: CGSize(width: 200, height: 100), color: .orange)
        let preparedSmall = ChatImageAttachment.preparedImage(small)
        XCTAssertEqual(preparedSmall.size, CGSize(width: 200, height: 100))

        let huge = makeSolidImage(size: CGSize(width: 2048, height: 1024), color: .purple)
        let preparedHuge = ChatImageAttachment.preparedImage(huge)
        XCTAssertEqual(preparedHuge.size.width, 1024, accuracy: 1.0)
        XCTAssertEqual(preparedHuge.size.height, 512, accuracy: 1.0)

        let attachment = try XCTUnwrap(ChatImageAttachment(image: huge))
        XCTAssertFalse(attachment.data.isEmpty)
        XCTAssertNotNil(attachment.uiImage)
        let ci = try XCTUnwrap(attachment.ciImage)
        XCTAssertLessThanOrEqual(max(ci.extent.width, ci.extent.height), 1024)

        // 损坏字节不能崩溃且 ciImage 返回 nil
        let corruptImage = ChatImageAttachment(id: UUID(), data: Data([0xDE, 0xAD, 0xBE, 0xEF]))
        XCTAssertNil(corruptImage.uiImage)
        XCTAssertNil(corruptImage.ciImage)

        // 音频附件：非法采样率 / 空 PCM + 空 rawFileData 返回 nil
        XCTAssertNil(ChatAudioAttachment(snapshot: AudioCaptureSnapshot(pcm: [0.1], sampleRate: 0, channelCount: 1, duration: 1)))
        XCTAssertNil(ChatAudioAttachment(snapshot: AudioCaptureSnapshot(pcm: [], sampleRate: 16_000, channelCount: 1, duration: 0, rawFileData: nil)))
        XCTAssertNil(ChatAudioAttachment(snapshot: AudioCaptureSnapshot(pcm: [], sampleRate: 16_000, channelCount: 1, duration: 0, rawFileData: Data())))

        // PCM 编码生成合法 RIFF WAV + 36 桶归一化波形
        let pcm = (0..<360).map { Float(sin(Double($0) * 0.2)) * 0.8 }
        let pcmAttachment = try XCTUnwrap(ChatAudioAttachment(
            snapshot: AudioCaptureSnapshot(pcm: pcm, sampleRate: 16_000, channelCount: 1, duration: 65.2)
        ))
        XCTAssertEqual(String(data: pcmAttachment.wavData.prefix(4), encoding: .ascii), "RIFF")
        XCTAssertEqual(pcmAttachment.waveform.count, 36)
        XCTAssertTrue(pcmAttachment.waveform.allSatisfy { $0 >= 0.08 && $0 <= 1.0001 })
        XCTAssertEqual(pcmAttachment.formattedDuration, "1′05″")

        // rawFileData 路径原样透传字节 + 默认 36x0.5 波形
        let rawBytes = Data("MOCKWAV".utf8)
        let rawAttachment = try XCTUnwrap(ChatAudioAttachment(
            snapshot: AudioCaptureSnapshot(pcm: [], sampleRate: 16_000, channelCount: 1, duration: 9.4, rawFileData: rawBytes)
        ))
        XCTAssertEqual(rawAttachment.wavData, rawBytes)
        XCTAssertEqual(rawAttachment.waveform, Array(repeating: Float(0.5), count: 36))
        XCTAssertEqual(rawAttachment.formattedDuration, "9″")

        // 边界时长：0、负数、NaN、Infinity、greatestFiniteMagnitude 均安全格式化不崩
        XCTAssertEqual(ChatAudioAttachment(id: UUID(), wavData: rawBytes, duration: 0, sampleRate: 16_000, waveform: []).formattedDuration, "0″")
        XCTAssertEqual(ChatAudioAttachment(id: UUID(), wavData: rawBytes, duration: -5, sampleRate: 16_000, waveform: []).formattedDuration, "0″")
        XCTAssertEqual(ChatAudioAttachment(id: UUID(), wavData: rawBytes, duration: .nan, sampleRate: 16_000, waveform: []).formattedDuration, "0″")
        XCTAssertEqual(ChatAudioAttachment(id: UUID(), wavData: rawBytes, duration: .infinity, sampleRate: 16_000, waveform: []).formattedDuration, "0″")
        XCTAssertFalse(ChatAudioAttachment(id: UUID(), wavData: rawBytes, duration: .greatestFiniteMagnitude, sampleRate: 16_000, waveform: []).formattedDuration.isEmpty)

        // 回归测试：非有限/超大 sampleRate 返回 nil；非有限 maxDimension 返回原图；NaN/Inf PCM 波形保持有限
        XCTAssertNil(ChatAudioAttachment(snapshot: AudioCaptureSnapshot(pcm: [0.1], sampleRate: .infinity, channelCount: 1, duration: 1)))
        XCTAssertNil(ChatAudioAttachment(snapshot: AudioCaptureSnapshot(pcm: [0.1], sampleRate: .nan, channelCount: 1, duration: 1)))
        XCTAssertEqual(ChatImageAttachment.preparedImage(small, maxDimension: 0).size, small.size)
        XCTAssertEqual(ChatImageAttachment.preparedImage(small, maxDimension: .nan).size, small.size)
        let noisyAttachment = try XCTUnwrap(ChatAudioAttachment(
            snapshot: AudioCaptureSnapshot(pcm: [.nan, .infinity, 0.4, -0.2], sampleRate: 16_000, channelCount: 1, duration: 1)
        ))
        XCTAssertTrue(noisyAttachment.waveform.allSatisfy(\.isFinite))
    }

    // MARK: - 8. 对抗复审回归：ProcessInput 预流式守卫、思考流清洗、Replay/ContextAct 与类型边界修复

    func testProcessInputPreStreamingSessionSwitchCancelReplayThinkingAndContextActCleanup() async throws {
        // 1) 预流式探针挂起期间切换会话：旧轮次必须立刻放弃，严禁向新会话追加 "▍" 或启动 inference.generate
        let (engine, inference, _) = try await makeReadyEngine()
        let probeEntered = AsyncSignal()
        let allowProbeFinish = AsyncSignal()
        let streamCallsAfterProbe = LockedBox<Int>(0)
        inference.generateHandler = { prompt in
            if prompt.contains("你只做路由分类") || prompt.contains("You only classify routing") {
                return AsyncThrowingStream { c in
                    Task {
                        probeEntered.signal()
                        await allowProbeFinish.wait()
                        c.yield("none")
                        c.finish()
                    }
                }
            }
            streamCallsAfterProbe.withValue { $0 += 1 }
            return AsyncThrowingStream { c in
                c.yield("不应写入新会话")
                c.finish()
            }
        }

        let inputTask = Task { await engine.processInput("测试预流式切会话") }
        let entered = await probeEntered.wait(timeoutSeconds: 2.0)
        XCTAssertTrue(entered)

        engine.startNewSession()
        engine.messages = [ChatMessage(role: .assistant, content: "新会话保留消息")]
        allowProbeFinish.signal()
        await inputTask.value

        XCTAssertEqual(engine.messages.count, 1)
        XCTAssertEqual(engine.messages[0].content, "新会话保留消息", "Pre-streaming session switch must not append placeholder into new session")
        XCTAssertEqual(streamCallsAfterProbe.value, 0, "Abandoned pre-streaming turn must not invoke main generation")

        // 2) enableThinking == true 跨分片 <|channel>thought\n...<channel|> 转换与保留
        let (thinkEngine, thinkInference, _) = try await makeReadyEngine()
        thinkEngine.config.enableThinking = true
        let thinkReplies = installDirectChatResponder(on: thinkInference)
        thinkReplies.withValue {
            $0.append(["<|chan", "nel>thought\n先分析一下", "<chan", "nel|>最终清晰答案。"])
        }
        await thinkEngine.processInput("带思考模式回答")
        await waitUntilNotProcessing(thinkEngine)
        thinkEngine.flushPendingStreamingMessageContentUpdates()
        XCTAssertEqual(thinkEngine.messages.last?.role, .assistant)
        XCTAssertEqual(thinkEngine.messages.last?.content, "[[PHONECLAW_THINK]]先分析一下[[/PHONECLAW_THINK]]最终清晰答案。")

        // 3) replayImageAttachments + attachReplayImagesToMessage == false：模型看到图但用户气泡不重复挂图
        let remoteMM = ModelDescriptor(
            id: "remote::test-replay",
            displayName: "Remote Replay",
            family: .gemma4,
            artifactKind: .remoteEndpoint,
            downloadURLs: [URL(string: "https://example.com/replay")!],
            fileName: "replay",
            expectedFileSize: 0,
            capabilities: ModelDescriptor.gemma4E2B.capabilities,
            runtimeProfile: ModelDescriptor.gemma4E2B.runtimeProfile
        )
        let (replayEngine, replayInference, _) = try await makeReadyEngine(
            extraModels: [remoteMM],
            selectedModelID: remoteMM.id
        )
        let replayAttachment = try XCTUnwrap(ChatImageAttachment(image: makeSolidImage(size: CGSize(width: 32, height: 32))))
        replayInference.enqueueResponse("重放图片解析结果。")
        await replayEngine.processInput(
            "帮我再看下细节",
            replayImageAttachments: [replayAttachment],
            attachReplayImagesToMessage: false
        )
        await waitUntilNotProcessing(replayEngine)
        XCTAssertEqual(replayInference.recordedMultimodalCalls.last?.imageCount, 1)
        XCTAssertTrue(replayEngine.messages.first(where: { $0.role == .user })?.images.isEmpty == true)
        XCTAssertEqual(replayEngine.messages.last?.content, "重放图片解析结果。")

        // 4) forcedContextAct == .explainLastResult 且同时存在 pendingImageFollowUpContext 返回 NORMAL_TEXT：
        //    必须移除早期 "▍" 占位符，不能残留空白占位气泡
        let (ctxEngine, ctxInference, _) = try await makeReadyEngine()
        ctxEngine.messages = [
            ChatMessage(role: .user, content: "上一轮查询"),
            ChatMessage(
                role: .skillResult,
                content: jsonString(["success": true, "result": "今日步数 6500 步"]),
                skillName: "health-query",
                skillResultKind: .toolExecution
            ),
            ChatMessage(role: .assistant, content: "今天一共走了 6500 步。")
        ]
        ctxEngine.recordRecentImageFollowUpContext(attachments: [replayAttachment], assistantSummary: "上一张图的摘要")
        ctxInference.generateHandler = { prompt in
            if prompt.contains("RE_MULTIMODAL") || prompt.contains("IMAGE_TEXT") {
                return AsyncThrowingStream { c in c.yield("NORMAL_TEXT"); c.finish() }
            }
            if prompt.contains("你只做路由分类") || prompt.contains("You only classify routing") {
                return AsyncThrowingStream { c in c.yield("none"); c.finish() }
            }
            return AsyncThrowingStream { c in c.yield("刚才的结果说明你今天走了 6500 步。"); c.finish() }
        }
        await ctxEngine.processInput("解释一下刚才的结果", forcedContextAct: .explainLastResult)
        await waitUntilNotProcessing(ctxEngine)
        XCTAssertFalse(ctxEngine.messages.contains(where: { $0.content == "▍" }), "Early placeholder must be removed before answerFromPriorContextArtifact")
        XCTAssertEqual(ctxEngine.messages.last?.content, "刚才的结果说明你今天走了 6500 步。")

        // 5) ImageFollowUp 词边界匹配：UNKNOWN / NONE / CANNOT / EYES 不得误命中 NO 或 YES
        let (imgEngine, imgInference, _) = try await makeReadyEngine()
        for ambiguous in ["UNKNOWN", "NONE", "CANNOT DETERMINE", "EYES ONLY"] {
            imgInference.enqueueResponse(ambiguous)
            let route = await imgEngine.classifyImageFollowUpRoute(assistantSummary: "图里有只猫", userQuestion: "无关问题")
            XCTAssertEqual(route, .normalText, "Ambiguous token '\(ambiguous)' must not false-match YES/NO substring")
        }

        // 6) PreloadedSkillToolFallback：JSON 解析出的 Bool (__NSCFBoolean) 不得被当成可修正整数键；重复 skill ID 不得崩溃
        let jsonData = Data("{\"title\":\"周会\",\"include_notes\":true}".utf8)
        let parsedJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
        XCTAssertNil(
            imgEngine.correctableIntegerArgumentKey(in: parsedJSON),
            "JSON boolean (__NSCFBoolean) must not be treated as numeric integer argument"
        )
        let dupSkillA = PromptBuilder.PreloadedSkill(
            id: "health", displayName: "Health A", type: .device, activationMode: .prompt,
            body: "a", allowedTools: ["health-query"], compactSchema: "a"
        )
        let dupSkillB = PromptBuilder.PreloadedSkill(
            id: "health", displayName: "Health B", type: .device, activationMode: .prompt,
            body: "b", allowedTools: ["health-report"], compactSchema: "b"
        )
        XCTAssertEqual(imgEngine.scopedToolNames(for: ["health"], preloadedSkills: [dupSkillA, dupSkillB]), ["health-report"])

        // 7) imageFollowUp 修复任务在同会话内被 cancelActiveGeneration() 取消：必须清掉 "▍" 并终结为 .userCancelled
        let (cancelRepairEngine, cancelRepairInference, _) = try await makeReadyEngine()
        cancelRepairEngine.recordRecentImageFollowUpContext(attachments: [replayAttachment], assistantSummary: "图里有大海。")
        let cancelRepairEntered = AsyncSignal()
        let allowCancelRepairFinish = AsyncSignal()
        let repairCallSeq = LockedBox<Int>(0)
        cancelRepairInference.generateHandler = { _ in
            let idx = repairCallSeq.withValue { v -> Int in
                v += 1
                return v
            }
            if idx == 1 {
                return AsyncThrowingStream { c in c.yield("IMAGE_TEXT"); c.finish() }
            }
            if idx == 2 {
                return AsyncThrowingStream { c in c.yield("图里主要是大海"); c.finish() }
            }
            return AsyncThrowingStream { c in
                Task {
                    cancelRepairEntered.signal()
                    await allowCancelRepairFinish.wait()
                    c.finish(throwing: CancellationError())
                }
            }
        }
        await cancelRepairEngine.processInput("海是什么颜色")
        let enteredCancelRepair = await cancelRepairEntered.wait(timeoutSeconds: 2.0)
        XCTAssertTrue(enteredCancelRepair)

        cancelRepairEngine.cancelActiveGeneration()
        allowCancelRepairFinish.signal()
        await waitUntilNotProcessing(cancelRepairEngine)
        XCTAssertFalse(cancelRepairEngine.messages.contains(where: { $0.content.contains("▍") }))

        // 8) ChatSessionStore 切换会话 / 新建会话时必须取消挂起的防抖保存，避免旧会话防抖任务残留
        let storeDir = try makeTempDir(prefix: "SessionStoreCancelOnSwitch")
        let storeDefaults = makeIsolatedDefaults()
        let switchStore = ChatSessionStore(sessionsDirectory: storeDir, defaults: storeDefaults)
        let s1 = switchStore.currentSessionID
        switchStore.saveSession(id: s1, messages: [ChatMessage(role: .user, content: "原始会话1")])
        switchStore.scheduleSave { [ChatMessage(role: .user, content: "不应落盘的覆盖内容")] }
        let s2 = switchStore.newSession()
        XCTAssertNotEqual(s2, s1)
        try? await Task.sleep(for: .milliseconds(420))
        XCTAssertEqual(switchStore.loadSessionRecord(id: s1)?.messages.first?.content, "原始会话1")
    }
}
