import CoreImage
import Foundation
import PhoneClawCore
import PhoneClawRemoteProtocol
import XCTest
@testable import PhoneClaw

@MainActor
final class LiveModeAndLiveLandRuntimeTests: XCTestCase {

    private var tempDirs: [URL] = []
    private var isolatedSuites: [String] = []
    private var savedLanguage: AppLanguage = .auto

    override func setUp() {
        super.setUp()
        savedLanguage = LanguageService.shared.current.raw
        LanguageService.shared.setTemporaryLanguageForCurrentProcess(.zhHans)
    }

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        for suite in isolatedSuites {
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        isolatedSuites.removeAll()
        LanguageService.shared.setTemporaryLanguageForCurrentProcess(savedLanguage)
        super.tearDown()
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "ai.phoneclaw.tests.liveland.\(UUID().uuidString)"
        isolatedSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func makeReadyAgentEngine() async throws -> (engine: AgentEngine, inference: ScriptedInferenceService) {
        let inference = ScriptedInferenceService()
        let catalog = InMemoryModelCatalog(localModels: [.gemma4E2B])
        let installer = InMemoryModelInstaller()
        installer.setInstalled(modelID: ModelDescriptor.gemma4E2B.id)
        let lan = LANConnectionManager(
            bindings: BindingStore(defaults: makeIsolatedDefaults(), credentialStore: InMemoryCredentialStore()),
            session: StubURLProtocol.makeSession()
        )
        let dir = try TestTempDirectory.make(prefix: "LiveLandAgent")
        tempDirs.append(dir)
        let sessionStore = ChatSessionStore(sessionsDirectory: dir, defaults: makeIsolatedDefaults())
        let engine = AgentEngine(
            inference: inference,
            catalog: catalog,
            installer: installer,
            lan: lan,
            sessionStore: sessionStore
        )
        engine.setSessionPersistenceEnabled(false)
        engine.config.selectedModelID = ModelDescriptor.gemma4E2B.id
        engine.config.preferredBackend = "gpu"
        try await engine.coordinator.load(modelID: ModelDescriptor.gemma4E2B.id, backend: "gpu")
        return (engine, inference)
    }

    // MARK: - 1. LiveTurnCompletionParser 与 LiveModeEngine 纯文本/分段辅助

    func testLiveTurnCompletionParserHandlesMarkersCrossChunkAndRegressionOnInlineIncompleteSymbol() {
        // 正常 ✓ 标记分片到达
        var complete = LiveTurnCompletionParser()
        XCTAssertTrue(complete.consume("  ").speakableText.isEmpty)
        let r1 = complete.consume("✓ 你好")
        XCTAssertEqual(r1.markerText, "✓")
        XCTAssertEqual(r1.speakableText, "你好")
        XCTAssertTrue(complete.sawCompleteMarker)
        XCTAssertEqual(complete.consume("世界").speakableText, "世界")

        // 回归测试：✓ 在前且正文包含 ○ 或 ◐ 时，必须按最早出现的标记判定为 .complete，不得误抑制！
        var inlineSymbol = LiveTurnCompletionParser()
        let rInline = inlineSymbol.consume("✓ 圆圈符号是 ○ 而半圆是 ◐")
        XCTAssertEqual(rInline.markerText, "✓")
        XCTAssertNil(rInline.incompleteType)
        XCTAssertEqual(rInline.speakableText, "圆圈符号是 ○ 而半圆是 ◐")
        XCTAssertTrue(inlineSymbol.sawCompleteMarker)

        // ○ 短停顿抑制与 ◐ 长思考抑制
        var shortParser = LiveTurnCompletionParser()
        let rShort = shortParser.consume(" ○ 忽略")
        XCTAssertEqual(rShort.incompleteType, .short)
        XCTAssertEqual(rShort.markerText, "○")
        XCTAssertEqual(LiveIncompleteTurnType.short.timeout, 5.0)
        XCTAssertTrue(shortParser.consume("后续也忽略").speakableText.isEmpty)

        var longParser = LiveTurnCompletionParser()
        let rLong = longParser.consume("◐ 思考中")
        XCTAssertEqual(rLong.incompleteType, .long)
        XCTAssertEqual(LiveIncompleteTurnType.long.timeout, 10.0)

        // 无标记 finalizeWithoutMarker
        var noMarker = LiveTurnCompletionParser()
        _ = noMarker.consume("直接开口")
        XCTAssertEqual(noMarker.finalizeWithoutMarker(), "直接开口")
        XCTAssertEqual(noMarker.finalizeWithoutMarker(), "")

        // 开场白去标记回归：纯 "✓" 或 "✓ " 必须回退到 fallback 而非空字符串
        XCTAssertEqual(LiveModeEngine.normalizeGreetingSpeech("✓", fallback: "我在听。"), "我在听。")
        XCTAssertEqual(LiveModeEngine.normalizeGreetingSpeech("✓   ", fallback: "我在听。"), "我在听。")
        XCTAssertEqual(LiveModeEngine.normalizeGreetingSpeech("✓ 你好呀", fallback: "我在听。"), "你好呀")
    }

    func testLiveModeEngineStripForTTSAndSpeakableSegmentExtraction() {
        let engine = LiveModeEngine()

        // stripForTTS：清理 Markdown、括号、冒号转逗号、列表横杠、Emoji/ZWJ/变体选择符
        let raw = "**标题**：(补充) - `code` 你好😀👨‍👩‍👧‍👦世界！"
        let stripped = engine.stripForTTS(raw)
        XCTAssertFalse(stripped.contains("**"))
        XCTAssertFalse(stripped.contains("`"))
        XCTAssertFalse(stripped.contains("("))
        XCTAssertFalse(stripped.contains("😀"))
        XCTAssertTrue(stripped.contains("标题，"))
        XCTAssertTrue(stripped.contains("你好世界！"))

        // extractSpeakableSegments：中文硬/软标点阈值、小数点保护、英文句末空格切分
        let (zhSegs, zhRem) = engine.extractSpeakableSegments(from: "好，短。今天天气很不错，适合出去走走，未完")
        XCTAssertEqual(zhSegs, ["好，短。", "今天天气很不错，", "适合出去走走，"])
        XCTAssertEqual(zhRem, "未完")

        let (enSegs, enRem) = engine.extractSpeakableSegments(from: "Pi is 3.14 today. Next part")
        XCTAssertEqual(enSegs, ["Pi is 3.14 today."])
        XCTAssertEqual(enRem, " Next part")
    }

    // MARK: - 2. LiveModeEngine 全状态机：正常对话、打断抢占、未说完追问、相机/低内存与错误

    func testLiveModeEngineFullVoiceTurnCameraTrackingLowMemoryAndFallbackPaths() async {
        let inference = ScriptedInferenceService()
        inference.isLoaded = true
        let sleeper = ManualSleeper()
        let controller = VoiceTurnController(sleeper: sleeper)
        let engine = LiveModeEngine(turnController: controller)
        engine.setup(inference: inference)

        let spokenChunks = LockedBox<[String]>([])
        engine.asrTranscribeOverride = { _ in "今天天气怎么样" }
        engine.ttsEnqueueOverride = { text, _ in spokenChunks.withValue { $0.append(text) } }
        engine.ttsResetOverride = {}
        engine.ttsWaitUntilDoneOverride = {}
        engine.ttsFlushOverride = {}

        // 1) 启动前缺少 LIVE 模型 → 回到 idle 并展示缺失文案
        engine.liveModelsAvailableProvider = { false }
        await engine.start()
        XCTAssertEqual(engine.state, .idle)
        XCTAssertEqual(engine.statusMessage, LiveLocale.zhCN.config.statusStrings.liveModelMissing)

        // 2) 进入监听态 → 正常一轮语音（含分句 TTS 合成与回监听）
        engine.enterListeningForTesting()
        XCTAssertEqual(engine.state, .listening)

        inference.enqueueChunks(["✓ 今天晴朗，", "最高气温二十五度。"])
        await engine.runProcessAudioForTesting([0.1, 0.2, 0.3])

        XCTAssertEqual(engine.lastTranscript, "今天天气怎么样")
        XCTAssertEqual(engine.lastReply, "今天晴朗，最高气温二十五度。")
        XCTAssertEqual(spokenChunks.value, ["今天晴朗，", "最高气温二十五度。"])
        XCTAssertEqual(engine.state, .listening)

        // 3) 摄像头状态跟踪：先开后关 → 非视觉轮必须注入 cameraOff 提示；低内存时跳过抓帧并设置低内存字幕
        let dummyFrame = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: 16, height: 16))
        engine.frameProvider = { dummyFrame }
        engine.notifyCameraStateChanged(isOn: true)
        engine.headroomProvider = { 800 }
        inference.enqueueResponse("✓ 我看到了红色画面。")
        await engine.runProcessAudioForTesting([0.1])
        XCTAssertEqual(inference.recordedLivePrompts.last?.imageCount, 1)

        // 关掉摄像头且移除 frameProvider → prompt 应带 cameraOff 提示
        engine.notifyCameraStateChanged(isOn: false)
        engine.frameProvider = nil
        inference.enqueueResponse("✓ 好的，我知道摄像头已关闭。")
        await engine.runProcessAudioForTesting([0.1])
        XCTAssertEqual(inference.recordedLivePrompts.last?.imageCount, 0)
        XCTAssertTrue(inference.recordedLivePrompts.last?.prompt.contains("摄像头") == true)

        // 低内存（headroom < 500）跳过帧抓取并提示
        engine.frameProvider = { dummyFrame }
        engine.notifyCameraStateChanged(isOn: true)
        engine.headroomProvider = { 200 }
        inference.enqueueResponse("✓ 好的。")
        await engine.runProcessAudioForTesting([0.1])
        XCTAssertEqual(inference.recordedLivePrompts.last?.imageCount, 0)
        XCTAssertTrue(engine.liveCaption.contains("内存不足"))

        // 4) 空 ASR 结果静默回监听
        engine.asrTranscribeOverride = { _ in "" }
        await engine.runProcessAudioForTesting([0.0])
        XCTAssertEqual(engine.state, .listening)
        XCTAssertEqual(engine.liveCaption, "")

        // 5) 内存保护错误：保留 statusMessage 通知并回监听
        engine.frameProvider = nil
        engine.asrTranscribeOverride = { _ in "你好" }
        inference.enqueueError(LiteRTMemoryGuardError.headroomExhausted(availableMB: 90, floorMB: 300))
        await engine.runProcessAudioForTesting([0.1])
        XCTAssertEqual(engine.state, .listening)
        XCTAssertTrue(engine.statusMessage.contains("内存"))

        // 6) 意外 <tool_call> MVP 兜底朗读
        spokenChunks.value = []
        inference.enqueueResponse("✓ <tool_call>{\"name\":\"web-search\",\"arguments\":{\"query\":\"x\"}}</tool_call>")
        await engine.runProcessAudioForTesting([0.1])
        XCTAssertFalse(spokenChunks.value.isEmpty)
        XCTAssertEqual(engine.state, .listening)
    }

    func testLiveModeEnginePipecatBargeInInterruptionAndIncompleteTurnFollowUp() async {
        let inference = ScriptedInferenceService()
        inference.isLoaded = true
        let engine = LiveModeEngine()
        engine.setup(inference: inference)

        let spokenChunks = LockedBox<[String]>([])
        let resetCount = LockedBox<Int>(0)
        engine.ttsEnqueueOverride = { text, _ in spokenChunks.withValue { $0.append(text) } }
        engine.ttsResetOverride = { resetCount.withValue { $0 += 1 } }
        engine.ttsWaitUntilDoneOverride = {}
        engine.ttsFlushOverride = {}

        // 1) Pipecat 打断策略：助手说话期间 < 3 语义单元不打断；>= 3 单元升级为新用户轮次并取消旧推理
        engine.enterSpeakingForTesting()
        XCTAssertFalse(engine.shouldPromotePendingInterruption(transcript: "   ", unitCount: 5))
        XCTAssertFalse(engine.shouldPromotePendingInterruption(transcript: "嗯", unitCount: 1))
        XCTAssertFalse(engine.shouldPromotePendingInterruption(transcript: "等等", unitCount: 2))
        XCTAssertTrue(engine.shouldPromotePendingInterruption(transcript: "等一下停", unitCount: 3))

        var streamedChunkResult = ASRService.StreamingResult(text: "嗯", unitCount: 1)
        engine.asrBeginStreamingOverride = {}
        engine.asrAppendStreamingOverride = { _ in streamedChunkResult }
        engine.asrEndStreamingOverride = { streamedChunkResult }
        engine.asrCancelStreamingOverride = {}

        // 低于阈值：不会抢占 speaking
        engine.handleVADSpeechStart()
        engine.handleVADSpeechChunk([0.1])
        engine.handleVADSpeechEnd([0.1])
        XCTAssertEqual(engine.state, .speaking)

        // 达到 >= 3 单元：立刻抢占进入 .recording，取消推理并重置 TTS，并开启新一轮流式预览
        let cancelBefore = inference.cancelCount
        streamedChunkResult = ASRService.StreamingResult(text: "请先停一下", unitCount: 5)
        engine.handleVADSpeechStart()
        engine.handleVADSpeechChunk([0.2])
        XCTAssertEqual(engine.state, .recording)
        XCTAssertEqual(engine.liveCaption, "", "Promoted barge-in turn resets liveCaption for fresh turn preview")
        // 升级后的后续语音分片会实时写入 liveCaption
        engine.handleVADSpeechChunk([0.3])
        XCTAssertEqual(engine.liveCaption, "请先停一下")
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertGreaterThan(inference.cancelCount, cancelBefore)
        XCTAssertGreaterThan(resetCount.value, 0)

        // 2) 未说完轮次（○ 短停顿）：抑制回答，等待极短超时后自动触发追问播报
        engine.enterListeningForTesting()
        engine.asrTranscribeOverride = { _ in "我刚才想说" }
        engine.incompleteTurnTimeoutOverride = { _ in 0.03 }
        spokenChunks.value = []

        // 第一轮返回 ○（未说完），随后的追问生成返回 ✓ 提示
        inference.enqueueResponse("○")
        inference.enqueueResponse("✓ 你继续说吧。")
        await engine.runProcessAudioForTesting([0.1])
        XCTAssertEqual(engine.state, .listening)
        XCTAssertTrue(spokenChunks.value.isEmpty, "Suppressed incomplete turn must not speak immediately")

        // 等待追问触发并播完
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline && spokenChunks.value.isEmpty {
            try? await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(spokenChunks.value, ["你继续说吧。"])
        XCTAssertEqual(engine.state, .listening)

        // 模型未加载时追问回退到本地兜底文案
        inference.isLoaded = false
        let shortFallback = await engine.generateIncompleteTurnFollowUp(for: .short, transcript: "半句")
        let longFallback = await engine.generateIncompleteTurnFollowUp(for: .long, transcript: "嗯...")
        XCTAssertEqual(shortFallback, engine.fallbackIncompleteTurnFollowUp(for: .short))
        XCTAssertEqual(longFallback, engine.fallbackIncompleteTurnFollowUp(for: .long))

        // stop() 清理状态回 idle
        await engine.stop()
        XCTAssertEqual(engine.state, .idle)
    }

    // MARK: - 3. LiveLandAgentResult 与 LiveLandVoiceRuntime 结果汇总/格式化/提示调度

    func testLiveLandAgentResultSummarizationFormattingAndClipping() {
        let runtime = LiveLandVoiceRuntime(
            backgroundContinuation: LiveLandBackgroundContinuation(supportsBackgroundGPUOverride: false),
            timings: .init(
                shortPromptDwell: .milliseconds(20),
                resultDwell: .milliseconds(20),
                acceptedPromptDelay: .milliseconds(20),
                minimumDwellSeconds: 0.02,
                startupConfirmationDwell: .milliseconds(10),
                backgroundGPULaunchWaitTimeout: 0.05
            )
        )

        // 1) 无 skillName 的 system 错误优先于 assistant 回复
        let errorRes = runtime.summarize(messages: [
            ChatMessage(role: .assistant, content: "普通回复"),
            ChatMessage(role: .system, content: "模型启动失败\n\n请重试")
        ])
        XCTAssertEqual(
            errorRes,
            LiveLandAgentResult(success: false, dialog: "模型启动失败\n请重试", skillID: nil, toolName: nil)
        )
        XCTAssertEqual(runtime.islandResultDialog(for: errorRes), "未完成\n模型启动失败\n请重试")

        // 2) 带 skillName 的 system 消息不算致命错误，忽略 "▍" 占位符并取最终 assistant + tool 元数据
        let successRes = runtime.summarize(messages: [
            ChatMessage(role: .system, content: "技能状态通知", skillName: "calendar"),
            ChatMessage(role: .skillResult, content: "{\"ok\":true}", skillName: "calendar-create-event", skillResultKind: .toolExecution),
            ChatMessage(role: .assistant, content: "已创建明天下午 2 点会议。\n\n地点：3楼会议室", skillName: "calendar"),
            ChatMessage(role: .assistant, content: "▍")
        ])
        XCTAssertEqual(
            successRes,
            LiveLandAgentResult(
                success: true,
                dialog: "已创建明天下午 2 点会议。\n地点：3楼会议室",
                skillID: "calendar-create-event",
                toolName: "calendar-create-event"
            )
        )
        XCTAssertEqual(runtime.islandResultDialog(for: successRes), "已创建明天下午 2 点会议。\n地点：3楼会议室")

        // 3) 仅有 toolExecution 时回退到 tool 内容
        let toolOnly = runtime.summarize(messages: [
            ChatMessage(role: .skillResult, content: "剪贴板为空", skillName: "clipboard-read", skillResultKind: .toolExecution)
        ])
        XCTAssertTrue(toolOnly.success)
        XCTAssertEqual(toolOnly.dialog, "剪贴板为空")

        // 4) 空结果 / 全占位符返回未完成兜底
        let emptyRes = runtime.summarize(messages: [ChatMessage(role: .assistant, content: "▍")])
        XCTAssertFalse(emptyRes.success)
        XCTAssertEqual(emptyRes.dialog, "LiveLand 没有得到可显示的结果。")

        // 5) clipped 边界（含 limit <= 0 防崩溃回归）
        XCTAssertEqual(runtime.clipped("abc", limit: 0), "")
        XCTAssertEqual(runtime.clipped("abc", limit: 3), "abc")
        XCTAssertEqual(runtime.clipped("abcdef", limit: 4), "abc…")
    }

    // MARK: - 4. LiveLandVoiceRuntime 语音主流程、Skill Prompt 调度与后台 GPU/CPU 升降级恢复

    func testLiveLandVoiceRuntimeFullTurnSkillPromptAndBackgroundGPUFallbackRestore() async throws {
        let (agentEngine, inference) = try await makeReadyAgentEngine()
        let continuation = LiveLandBackgroundContinuation(supportsBackgroundGPUOverride: false)
        let fastTimings = LiveLandVoiceRuntime.DwellTimings(
            shortPromptDwell: .milliseconds(25),
            resultDwell: .milliseconds(30),
            acceptedPromptDelay: .milliseconds(15),
            minimumDwellSeconds: 0.02,
            startupConfirmationDwell: .milliseconds(10),
            backgroundGPULaunchWaitTimeout: 0.05
        )
        let runtime = LiveLandVoiceRuntime(
            backgroundContinuation: continuation,
            timings: fastTimings
        )

        var statusHistory: [String] = []
        var transcriptHistory: [String] = []
        var resultHistory: [String] = []
        var liveActivityEvents: [(phase: String, detail: String, tool: String?)] = []

        runtime.onStatusChanged = { statusHistory.append($0) }
        runtime.onTranscriptChanged = { transcriptHistory.append($0) }
        runtime.onResultChanged = { resultHistory.append($0) }
        runtime.onLiveActivityEventForTesting = { phase, detail, tool in
            liveActivityEvents.append((phase, detail, tool))
        }

        // 配置流式与整句 ASR 桩
        var streamingText = "查明天"
        runtime.asrBeginStreamingOverride = {}
        runtime.asrAppendStreamingOverride = { _ in ASRService.StreamingResult(text: streamingText, unitCount: 3) }
        runtime.asrEndStreamingOverride = { ASRService.StreamingResult(text: streamingText, unitCount: 3) }
        runtime.asrCancelStreamingOverride = {}
        runtime.asrTranscribeOverride = { _ in "简单回复一句话" }

        runtime.activateListeningForTesting(agentEngine: agentEngine)
        XCTAssertEqual(runtime.phase, .listening)

        let liveLandReplies = LockedBox<[String]>([])
        inference.generateHandler = { prompt in
            if prompt.contains("你只做路由分类") || prompt.contains("You only classify routing") {
                return AsyncThrowingStream { c in c.yield("none"); c.finish() }
            }
            if prompt.contains("你只做对话行为分类") || prompt.contains("dialogue act") {
                return AsyncThrowingStream { c in
                    c.yield("{\"act\":\"new_task\",\"target_previous_result\":false}")
                    c.finish()
                }
            }
            let reply = liveLandReplies.withValue { list in
                list.isEmpty ? "" : list.removeFirst()
            }
            return AsyncThrowingStream { c in
                if !reply.isEmpty { c.yield(reply) }
                c.finish()
            }
        }

        // 1) 前台语音完整一轮：turnStarted → partial chunk → turnConfirmed → processLiveLandCommand → result → listening
        await runtime.handleTurnStarted()
        XCTAssertEqual(runtime.phase, .recording)
        await runtime.handleSpeechChunk([0.1])
        XCTAssertEqual(transcriptHistory.last, "查明天")
        streamingText = "查明天日程"
        await runtime.handleSpeechChunk([0.2])
        XCTAssertEqual(transcriptHistory.last, "查明天日程")

        liveLandReplies.withValue { $0.append("你好，这是 LiveLand 的回答。") }
        await runtime.handleTurnConfirmed([0.1, 0.2])

        XCTAssertEqual(transcriptHistory.last, "简单回复一句话")
        XCTAssertEqual(resultHistory.last, "你好，这是 LiveLand 的回答。")
        XCTAssertEqual(runtime.phase, .listening)
        XCTAssertTrue(liveActivityEvents.contains(where: { $0.phase == "result" && $0.detail == "你好，这是 LiveLand 的回答。" }))

        // 等待 resultDwell 后自动刷新回空聆听态（轮询代替固定短 sleep，避免 TSan/高负载抖动）
        let refreshDeadline = Date().addingTimeInterval(2.0)
        while Date() < refreshDeadline && resultHistory.last != "" {
            try? await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(resultHistory.last, "")

        // 2) 整句 ASR 返回空时回退到 streamingTranscript；两者都空时静默返回监听
        runtime.asrTranscribeOverride = { _ in "   " }
        liveLandReplies.withValue { $0.append("回退到流式转录的回复。") }
        await runtime.handleTurnStarted()
        streamingText = "流式兜底问题"
        await runtime.handleSpeechChunk([0.1])
        await runtime.handleTurnConfirmed([0.1])
        XCTAssertEqual(transcriptHistory.last, "流式兜底问题")
        XCTAssertEqual(resultHistory.last, "回退到流式转录的回复。")

        await runtime.handleTurnStarted()
        streamingText = ""
        await runtime.handleTurnConfirmed([0.1])
        XCTAssertEqual(runtime.phase, .listening)
        XCTAssertEqual(transcriptHistory.last, "")

        // 3) 取消轮次静默回监听
        await runtime.handleTurnStarted()
        XCTAssertEqual(runtime.phase, .recording)
        await runtime.handleTurnCancelled()
        XCTAssertEqual(runtime.phase, .listening)

        // 4) 切入后台：无后台 GPU 续期时，应自动将 gpu 降级为 cpu 并记住 preLiveLandBackend = "gpu"
        XCTAssertEqual(agentEngine.coordinator.sessionState, .ready(modelID: ModelDescriptor.gemma4E2B.id, backend: "gpu"))
        runtime.prepareForAppBackground()
        let bgReady = await runtime.ensureRuntimeReadyForLiveLandAgent(agentEngine: agentEngine)
        XCTAssertTrue(bgReady)
        XCTAssertEqual(runtime.preLiveLandBackend, "gpu")
        XCTAssertEqual(agentEngine.coordinator.sessionState, .ready(modelID: ModelDescriptor.gemma4E2B.id, backend: "cpu"))

        // 回到前台：自动将 cpu 恢复回 gpu，并清空 preLiveLandBackend
        await runtime.restoreRuntimeForForeground()
        XCTAssertNil(runtime.preLiveLandBackend)
        XCTAssertEqual(agentEngine.coordinator.sessionState, .ready(modelID: ModelDescriptor.gemma4E2B.id, backend: "gpu"))

        // 5) 后台 GPU 续期已授予时保持在 gpu；若随后 GPU 续期被收回，再次 ensureRuntimeReady 必须重评并降级 CPU
        let gpuContinuation = LiveLandBackgroundContinuation(supportsBackgroundGPUOverride: true)
        let gpuRuntime = LiveLandVoiceRuntime(backgroundContinuation: gpuContinuation, timings: fastTimings)
        gpuRuntime.activateListeningForTesting(agentEngine: agentEngine)

        let dummyBGTask = NSObject()
        _ = gpuContinuation.gate.markSessionBeginning(canSubmit: true)
        gpuContinuation.gate.markRequestSubmitted(identifier: "gpu-req", requestsGPU: true)
        _ = gpuContinuation.gate.markTaskLaunched(dummyBGTask, fallbackIdentifier: "gpu-req", supportsBackgroundGPU: true)
        XCTAssertTrue(gpuContinuation.isGPUContinuationActive)

        gpuRuntime.prepareForAppBackground()
        let stayedOnGPU = await gpuRuntime.ensureRuntimeReadyForLiveLandAgent(agentEngine: agentEngine)
        XCTAssertTrue(stayedOnGPU)
        XCTAssertEqual(agentEngine.coordinator.sessionState, .ready(modelID: ModelDescriptor.gemma4E2B.id, backend: "gpu"))

        // 模拟后台续期被系统收回 → 不能沿用旧的 true 缓存，必须降级到 cpu
        _ = gpuContinuation.gate.endSession()
        XCTAssertFalse(gpuContinuation.isGPUContinuationActive)
        let downgradedAfterRevoke = await gpuRuntime.ensureRuntimeReadyForLiveLandAgent(agentEngine: agentEngine)
        XCTAssertTrue(downgradedAfterRevoke)
        XCTAssertEqual(agentEngine.coordinator.sessionState, .ready(modelID: ModelDescriptor.gemma4E2B.id, backend: "cpu"))

        // 停止运行时自动恢复后台降级前的 GPU 后端并复位 .idle
        await gpuRuntime.stop(endLiveActivity: false)
        XCTAssertEqual(gpuRuntime.phase, .idle)
        XCTAssertFalse(gpuRuntime.isRunning)
        XCTAssertEqual(agentEngine.coordinator.sessionState, .ready(modelID: ModelDescriptor.gemma4E2B.id, backend: "gpu"))
    }

    func testLiveLandVoiceRuntimeSkillPromptSchedulingStaleGenerationAndDisconnectedAgent() async {
        let fastTimings = LiveLandVoiceRuntime.DwellTimings(
            shortPromptDwell: .milliseconds(25),
            resultDwell: .milliseconds(25),
            acceptedPromptDelay: .milliseconds(40),
            minimumDwellSeconds: 0.02,
            startupConfirmationDwell: .milliseconds(10),
            backgroundGPULaunchWaitTimeout: 0.05
        )
        let runtime = LiveLandVoiceRuntime(
            backgroundContinuation: LiveLandBackgroundContinuation(supportsBackgroundGPUOverride: false),
            timings: fastTimings
        )

        var recorded: [(phase: String, detail: String, tool: String?)] = []
        var lastResult = ""
        runtime.onLiveActivityEventForTesting = { phase, detail, tool in
            recorded.append((phase, detail, tool))
        }
        runtime.onResultChanged = { lastResult = $0 }

        // 1) 未连接 AgentEngine 时，语音轮次应返回明确的未连接错误结果而不崩溃
        runtime.activateListeningForTesting(agentEngine: nil)
        runtime.asrTranscribeOverride = { _ in "帮我查一下天气" }
        await runtime.handleTurnStarted()
        await runtime.handleTurnConfirmed([0.1])
        XCTAssertTrue(lastResult.contains("尚未连接到 PhoneClaw Agent"))
        XCTAssertEqual(runtime.phase, .listening)

        // 2) Skill prompt 调度：.accepted 延迟内若到达 .executing 则取消 .accepted；过期 generation 必须丢弃
        recorded.removeAll()
        let currentGen = runtime.turnGeneration &+ 1
        await runtime.handleTurnStarted()
        // 触发 processing 阶段（通过挂起的 ASR 让 runtime 停在 processing 并测试 scheduleSkillPrompt）
        let asrGate = AsyncSignal()
        let asrEntered = AsyncSignal()
        runtime.asrTranscribeOverride = { _ in
            asrEntered.signal()
            await asrGate.wait()
            return ""
        }
        let turnTask = Task {
            await runtime.handleTurnConfirmed([0.1])
        }
        let entered = await asrEntered.wait(timeoutSeconds: 2.0)
        XCTAssertTrue(entered)
        XCTAssertEqual(runtime.phase, .processing)
        XCTAssertEqual(runtime.turnGeneration, currentGen)

        // 过期代际事件忽略
        await runtime.scheduleSkillPrompt(
            for: AgentActivityEvent(phase: .executing, headline: "执行", detail: "旧代际", skillID: "web", skillName: "Web", toolName: "web-search"),
            generation: currentGen - 1
        )
        XCTAssertTrue(recorded.isEmpty)

        // .accepted 延迟提交，但 10ms 后立刻到达 .executing → .accepted 被取消，展示 .executing，随后 .summarizing 等足 dwell 展示
        await runtime.scheduleSkillPrompt(
            for: AgentActivityEvent(phase: .accepted, headline: "已收到", detail: "已收到，正在理解", skillID: "web", skillName: "Web", toolName: nil),
            generation: currentGen
        )
        try? await Task.sleep(for: .milliseconds(10))
        await runtime.scheduleSkillPrompt(
            for: AgentActivityEvent(phase: .executing, headline: "执行中", detail: "正在查询网页", skillID: "web", skillName: "Web", toolName: "web-search"),
            generation: currentGen
        )
        await runtime.scheduleSkillPrompt(
            for: AgentActivityEvent(phase: .summarizing, headline: "汇总中", detail: "正在整理结果", skillID: "web", skillName: "Web", toolName: "web-search"),
            generation: currentGen
        )

        XCTAssertEqual(recorded.map(\.detail), ["正在查询网页", "正在整理结果"])
        XCTAssertTrue(runtime.liveActivitySkillSignalSeen)

        asrGate.signal()
        await turnTask.value
        await runtime.stop(endLiveActivity: false)
    }

    // MARK: - 5. 对抗复审回归：LiveModeEngine 与 LiveLand 并发竞态、停机守卫与标记泄露修复

    func testLiveModeEngineStopGuardsBargeInStaleTurnIsolationAndSuppressedFollowUpFallback() async {
        let inference = ScriptedInferenceService()
        inference.isLoaded = true
        let engine = LiveModeEngine()
        engine.setup(inference: inference)
        engine.ttsEnqueueOverride = { _, _ in }
        engine.ttsWaitUntilDoneOverride = {}
        engine.ttsResetOverride = {}

        // 1) stop() 后延迟到达的 onPlaybackStarted / onProbabilityUpdate 绝不能污染已停机的 .idle 状态
        engine.enterStartingForTesting()
        await engine.stop()
        XCTAssertEqual(engine.state, .idle)

        engine.handleGreetingPlaybackStarted()
        XCTAssertEqual(engine.state, .idle, "Late onPlaybackStarted after stop() must not resurrect .speaking")
        engine.handleVADProbabilityUpdate(0.95)
        XCTAssertEqual(engine.inputLevel, 0, "Late onProbabilityUpdate after stop() must not mutate inputLevel")

        // 2) onAudioInputIdle 在 cancelActiveGeneration 挂起期间被 stop() 打断，绝不能恢复回 .listening
        let flushEntered = AsyncSignal()
        let allowFlushFinish = AsyncSignal()
        engine.ttsFlushOverride = {
            flushEntered.signal()
            await allowFlushFinish.wait()
        }
        engine.enterListeningForTesting()
        let processingGate = AsyncSignal()
        let asrEntered = AsyncSignal()
        engine.asrTranscribeOverride = { _ in
            asrEntered.signal()
            await processingGate.wait()
            return "不会完成"
        }
        let turnTask = Task { await engine.runProcessAudioForTesting([0.1]) }
        let enteredASR = await asrEntered.wait(timeoutSeconds: 2.0)
        XCTAssertTrue(enteredASR)
        XCTAssertEqual(engine.state, .processing)

        let idleTask = Task { await engine.handleAudioInputIdle() }
        let enteredFlush = await flushEntered.wait(timeoutSeconds: 2.0)
        XCTAssertTrue(enteredFlush)

        // stop() 并发切入，释放 flush 后 engine 必须保持 .idle 而非被 idleTask 覆盖成 .listening
        engine.ttsFlushOverride = {}
        let stopTask = Task { await engine.stop() }
        allowFlushFinish.signal()
        await stopTask.value
        await idleTask.value
        processingGate.signal()
        await turnTask.value
        XCTAssertEqual(engine.state, .idle, "stop() during handleAudioInputIdle must keep engine .idle")

        // 3) Barge-in 必须同步立即 cancel 旧推理，不得因异步 ttsResetOverride 延迟而误杀下一轮推理
        let resetGate = AsyncSignal()
        engine.ttsResetOverride = { await resetGate.wait() }
        engine.asrBeginStreamingOverride = {}
        engine.asrAppendStreamingOverride = { _ in ASRService.StreamingResult(text: "请先停一下", unitCount: 5) }
        engine.asrEndStreamingOverride = { ASRService.StreamingResult(text: "请先停一下", unitCount: 5) }
        engine.asrCancelStreamingOverride = {}
        engine.enterSpeakingForTesting()

        let cancelsBefore = inference.cancelCount
        engine.handleVADSpeechStart()
        engine.handleVADSpeechChunk([0.2])
        XCTAssertEqual(engine.state, .recording)
        XCTAssertEqual(inference.cancelCount, cancelsBefore + 1, "Barge-in must cancel superseded inference synchronously before TTS reset awaits")

        // 在旧 ttsReset 仍挂起期间推进新轮次并完成，再释放旧 ttsReset → 不应追加 cancel
        let cancelsAfterBargeIn = inference.cancelCount
        resetGate.signal()
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(inference.cancelCount, cancelsAfterBargeIn, "Delayed barge-in TTS reset task must not call inference.cancel() again")

        // 4) Stale turn 在被 barge-in 取代后收尾，绝不能覆盖新轮次的 lastReply
        engine.ttsResetOverride = {}
        engine.asrTranscribeOverride = { _ in "旧轮问题" }
        let staleStreamEntered = AsyncSignal()
        let allowStaleStreamFinish = AsyncSignal()
        inference.generateLiveHandler = { prompt, _, _ in
            if prompt.contains("旧轮问题") {
                return AsyncThrowingStream { c in
                    Task {
                        c.yield("✓ 旧轮残留回复")
                        staleStreamEntered.signal()
                        await allowStaleStreamFinish.wait()
                        c.finish()
                    }
                }
            }
            return AsyncThrowingStream { c in
                c.yield("✓ 新轮正确回复")
                c.finish()
            }
        }

        engine.enterListeningForTesting()
        let staleTurnTask = Task { await engine.runProcessAudioForTesting([0.1]) }
        let staleEntered = await staleStreamEntered.wait(timeoutSeconds: 2.0)
        XCTAssertTrue(staleEntered)

        // 启动新轮次覆盖 generation，并放行旧轮次结束
        engine.asrTranscribeOverride = { _ in "新轮问题" }
        await engine.runProcessAudioForTesting([0.2])
        XCTAssertEqual(engine.lastReply, "新轮正确回复")
        allowStaleStreamFinish.signal()
        await staleTurnTask.value
        XCTAssertEqual(engine.lastReply, "新轮正确回复", "Superseded turn must not overwrite newer turn's lastReply")

        // 5) generateIncompleteTurnFollowUp 遇到模型违规输出 ○ / ◐ / 裸 ✓ 时必须回退本地兜底文案，绝不朗读控制符号
        inference.generateLiveHandler = nil
        inference.enqueueResponse("○")
        let suppressedShort = await engine.generateIncompleteTurnFollowUp(for: .short, transcript: "我刚才")
        XCTAssertEqual(suppressedShort, engine.fallbackIncompleteTurnFollowUp(for: .short))

        inference.enqueueResponse("◐")
        let suppressedLong = await engine.generateIncompleteTurnFollowUp(for: .long, transcript: "让我想想")
        XCTAssertEqual(suppressedLong, engine.fallbackIncompleteTurnFollowUp(for: .long))

        inference.enqueueResponse("✓   ")
        let emptyAfterCheck = await engine.generateIncompleteTurnFollowUp(for: .short, transcript: "嗯")
        XCTAssertEqual(emptyAfterCheck, engine.fallbackIncompleteTurnFollowUp(for: .short))
    }

    func testLiveLandRuntimeStopDuringBackgroundPrepDoesNotRunAgentOrRevertToListening() async throws {
        let (agentEngine, inference) = try await makeReadyAgentEngine()
        let continuation = LiveLandBackgroundContinuation(supportsBackgroundGPUOverride: false)
        let timings = LiveLandVoiceRuntime.DwellTimings(
            shortPromptDwell: .milliseconds(20),
            resultDwell: .milliseconds(20),
            acceptedPromptDelay: .milliseconds(20),
            minimumDwellSeconds: 0.01,
            startupConfirmationDwell: .milliseconds(10),
            backgroundGPULaunchWaitTimeout: 0.05
        )
        let runtime = LiveLandVoiceRuntime(backgroundContinuation: continuation, timings: timings)
        runtime.activateListeningForTesting(agentEngine: agentEngine)

        // 模拟后台切换 CPU 挂起期间用户调用 stop()
        let loadStarted = AsyncSignal()
        let allowLoadFinish = AsyncSignal()
        inference.loadHandler = { _, _ in
            loadStarted.signal()
            await allowLoadFinish.wait()
        }

        runtime.prepareForAppBackground()
        let prepEntered = await loadStarted.wait(timeoutSeconds: 2.0)
        XCTAssertTrue(prepEntered)

        runtime.asrTranscribeOverride = { _ in "停机期间不该执行的语音命令" }
        await runtime.handleTurnStarted()
        let promptsBefore = inference.recordedPrompts.count
        let confirmTask = Task {
            await runtime.handleTurnConfirmed([0.1])
        }
        try? await Task.sleep(for: .milliseconds(25))

        let stopTask = Task {
            await runtime.stop(endLiveActivity: false)
        }
        try? await Task.sleep(for: .milliseconds(15))
        allowLoadFinish.signal()

        await stopTask.value
        await confirmTask.value

        XCTAssertFalse(runtime.isRunning)
        XCTAssertEqual(runtime.phase, .idle, "stop() during background prep must leave LiveLand .idle, never .listening")
        XCTAssertEqual(inference.recordedPrompts.count, promptsBefore, "Stopped LiveLand runtime must not invoke AgentEngine")

        // LiveLandBackgroundContinuation override 路径 end(success:) 安全重置 gate 不触碰系统 BGTaskScheduler
        _ = continuation.gate.markSessionBeginning(canSubmit: true)
        continuation.end(success: true)
        XCTAssertFalse(continuation.isGPUContinuationActive)
    }
}
