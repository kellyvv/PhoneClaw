import Foundation
import PhoneClawActivityContract
import PhoneClawCore
import PhoneClawRemoteProtocol
import XCTest

final class SkillRouterCompatibilityContractTests: XCTestCase {
    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // PhoneClawCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
    }

    private func fileExists(_ relativePath: String) -> Bool {
        FileManager.default.fileExists(atPath: repoRoot.appendingPathComponent(relativePath).path)
    }

    private func loadSkillMarkdown(id: String) throws -> ParsedSkillDefinition {
        let url = repoRoot
            .appendingPathComponent("Skills")
            .appendingPathComponent("Library")
            .appendingPathComponent(id)
            .appendingPathComponent("SKILL.md")
        let content = try String(contentsOf: url, encoding: .utf8)
        return try XCTUnwrap(SkillMarkdownParser.parse(id: id, content: content))
    }

    // MARK: - 保留静态红线：零裸导入 iOS 27 专属框架

    func testProductionSourcesDoNotImportIOS27OnlyFrameworksWithoutGuards() throws {
        let productionDirectories = [
            "Agent", "LLM", "Shared", "Skills", "Tools", "UI", "Live", "LiveLand", "App",
            "LocalPackages/PhoneClawShared/Sources"
        ]
        let forbiddenImports = ["import FoundationModels", "import CoreAI"]
        let fileManager = FileManager.default

        for directory in productionDirectories {
            let root = repoRoot.appendingPathComponent(directory)
            guard let enumerator = fileManager.enumerator(
                at: root,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }

            for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
                let content = try String(contentsOf: fileURL, encoding: .utf8)
                for forbiddenImport in forbiddenImports {
                    guard content.contains(forbiddenImport) else { continue }
                    XCTAssertTrue(
                        content.contains("#if canImport(") && content.contains("@available(iOS 27.0"),
                        "\(fileURL.path) must guard \(forbiddenImport) behind an iOS 27 compatibility boundary"
                    )
                }
            }
        }
    }

    // MARK: - 保留结构化资源包核验：桌面/锁屏小组件资源与 Info.plist

    func testLiveLandLauncherAndAppIconAssetsArePackagedForSystemSurfaces() throws {
        XCTAssertTrue(fileExists("LiveLand/Widget/Assets.xcassets/liveland_launcher.imageset/liveland_launcher.png"))
        XCTAssertTrue(fileExists("Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png"))
        XCTAssertTrue(fileExists("Assets.xcassets/AppIcon.appiconset/AppIcon-Dark.png"))

        let widgetContentsURL = repoRoot.appendingPathComponent("LiveLand/Widget/Assets.xcassets/liveland_launcher.imageset/Contents.json")
        let widgetJSON = try JSONSerialization.jsonObject(with: Data(contentsOf: widgetContentsURL)) as? [String: Any]
        let widgetImages = widgetJSON?["images"] as? [[String: Any]] ?? []
        XCTAssertTrue(widgetImages.contains { ($0["filename"] as? String) == "liveland_launcher.png" })

        let appIconContentsURL = repoRoot.appendingPathComponent("Assets.xcassets/AppIcon.appiconset/Contents.json")
        let appIconJSON = try JSONSerialization.jsonObject(with: Data(contentsOf: appIconContentsURL)) as? [String: Any]
        let appIconImages = appIconJSON?["images"] as? [[String: Any]] ?? []
        XCTAssertTrue(appIconImages.contains {
            ($0["idiom"] as? String) == "universal"
                && ($0["platform"] as? String) == "ios"
                && ($0["size"] as? String) == "1024x1024"
                && ($0["filename"] as? String) == "AppIcon-1024.png"
        })
        XCTAssertTrue(appIconImages.contains {
            ($0["filename"] as? String) == "AppIcon-Dark.png"
        })

        let infoPlistURL = repoRoot.appendingPathComponent("LiveLand/Widget/Info.plist")
        let plistObject = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: infoPlistURL),
            format: nil
        ) as? [String: Any]
        XCTAssertEqual(plistObject?["CFBundleDisplayName"] as? String, "LiveLand")
    }

    // MARK: - 主题 4：iOS 27 候选描述、决策映射与工具 Schema 行为

    func testIOS27FoundationRouterCandidatePromptAndDecisionMapping() {
        let candidates = [
            IOS27FoundationSkillCandidate(
                id: "calendar",
                displayName: "日历",
                description: "查看和创建本地日程事件",
                type: "device",
                triggers: ["日程", "会议"],
                exampleQueries: ["明天下午开会"],
                tools: [
                    IOS27FoundationSkillToolCandidate(
                        name: "calendar-create-event",
                        description: "创建日程事件",
                        parameters: "title: 标题, start: 开始时间",
                        isParameterless: false
                    )
                ]
            ),
            IOS27FoundationSkillCandidate(
                id: "clipboard",
                displayName: "剪贴板",
                description: "读写剪贴板文本",
                type: "device",
                triggers: ["剪贴板"],
                exampleQueries: ["读取剪贴板"],
                tools: [
                    IOS27FoundationSkillToolCandidate(
                        name: "clipboard-read",
                        description: "读取当前剪贴板内容",
                        parameters: "",
                        isParameterless: true
                    )
                ]
            )
        ]

        let prompt = IOS27SkillRouteDecisionMapper.buildPrompt(for: "帮我建一个明天的会议", candidates: candidates)
        XCTAssertTrue(prompt.contains("- id: calendar"))
        XCTAssertTrue(prompt.contains("- id: clipboard"))
        XCTAssertTrue(prompt.contains("clipboard-read (no arguments)"))
        XCTAssertEqual(IOS27SkillRouteDecisionMapper.skillIDChoices(from: candidates), ["calendar", "clipboard", "none"])
        XCTAssertEqual(IOS27SkillRouteDecisionMapper.toolChoices(from: candidates), ["calendar-create-event", "clipboard-read", "none"])

        // 正常高置信使用技能
        let useRoute = IOS27GeneratedSkillRoute(
            action: "useSkill",
            skillID: "CALENDAR",
            toolName: "calendar-create-event",
            confidence: 0.91,
            reason: "schedule meeting"
        )
        let useDecision = IOS27SkillRouteDecisionMapper.decision(from: useRoute, candidates: candidates)
        XCTAssertEqual(useDecision?.action, .useSkill)
        XCTAssertEqual(useDecision?.skillID, "calendar")
        XCTAssertEqual(useDecision?.reason, "foundation_schedule_meeting")

        // 追问补参仍映射到对应技能
        let clarifyRoute = IOS27GeneratedSkillRoute(
            action: "askClarification",
            skillID: "calendar",
            toolName: "none",
            confidence: 0.88,
            reason: "missing time"
        )
        let clarifyDecision = IOS27SkillRouteDecisionMapper.decision(from: clarifyRoute, candidates: candidates)
        XCTAssertEqual(clarifyDecision?.action, .useSkill)
        XCTAssertEqual(clarifyDecision?.skillID, "calendar")
        XCTAssertEqual(clarifyDecision?.reason, "foundation_clarification_missing_time")

        // 普通问答映射到直接回答
        let directRoute = IOS27GeneratedSkillRoute(
            action: "answerDirectly",
            skillID: "none",
            toolName: "none",
            confidence: 0.90,
            reason: "general question"
        )
        let directDecision = IOS27SkillRouteDecisionMapper.decision(from: directRoute, candidates: candidates)
        XCTAssertEqual(directDecision?.action, .answerDirectly)
        XCTAssertNil(directDecision?.skillID)
        XCTAssertEqual(directDecision?.reason, "foundation_direct_answer")

        // 低置信度或跨技能幻觉工具名必须被拒绝并给出原因
        let lowConfidenceRoute = IOS27GeneratedSkillRoute(
            action: "useSkill",
            skillID: "calendar",
            toolName: "calendar-create-event",
            confidence: 0.60,
            reason: "unsure"
        )
        XCTAssertNil(IOS27SkillRouteDecisionMapper.decision(from: lowConfidenceRoute, candidates: candidates))
        XCTAssertEqual(
            IOS27SkillRouteDecisionMapper.noDecisionReason(for: lowConfidenceRoute, candidates: candidates),
            "below_confidence"
        )

        let mismatchedToolRoute = IOS27GeneratedSkillRoute(
            action: "useSkill",
            skillID: "calendar",
            toolName: "clipboard-read",
            confidence: 0.95,
            reason: "wrong tool"
        )
        XCTAssertNil(IOS27SkillRouteDecisionMapper.decision(from: mismatchedToolRoute, candidates: candidates))

        // JSON 路由解码
        let json = #"{"action":"useSkill","skillID":"clipboard","toolName":"clipboard-read","confidence":0.93,"reason":"read clipboard"}"#
        let decoded = IOS27SkillRouteDecisionMapper.decodedRoute(fromJSONString: json)
        XCTAssertEqual(decoded?.skillID, "clipboard")
        XCTAssertEqual(decoded?.toolName, "clipboard-read")
    }

    func testIOS27ToolSchemaBuilderAndRuntimeToolScope() {
        let jsonTool = ToolContractDescriptor(
            name: "health-query",
            description: "查询单项健康指标",
            parameters: #"{"metric":{"type":"string","description":"指标名称","required":true},"days":{"type":"integer","description":"天数","required":false},"include_raw":{"type":"boolean","description":"含明细"}}"#,
            requiredParameters: ["metric"]
        )
        let descriptor = IOS27ToolSchemaBuilder.buildDescriptor(for: jsonTool)
        XCTAssertEqual(descriptor.schemaName, "PhoneClawToolArguments_health_query")
        XCTAssertEqual(descriptor.properties.count, 3)
        XCTAssertEqual(descriptor.properties.first(where: { $0.name == "metric" })?.isOptional, false)
        XCTAssertEqual(descriptor.properties.first(where: { $0.name == "days" })?.type, .integer)
        XCTAssertEqual(descriptor.properties.first(where: { $0.name == "include_raw" })?.type, .boolean)

        let colonTool = ToolContractDescriptor(
            name: "calendar-create-event",
            description: "创建日程",
            parameters: "title: 会议标题, start: 开始时间, notes: 备注",
            requiredParameters: ["title", "start"]
        )
        let colonProps = IOS27ToolSchemaBuilder.schemaProperties(for: colonTool)
        XCTAssertEqual(colonProps.map(\.name), ["title", "start", "notes"])
        XCTAssertEqual(colonProps.map(\.isOptional), [false, false, true])

        let parameterlessTool = ToolContractDescriptor(
            name: "clipboard-read",
            description: "读取剪贴板",
            parameters: "",
            isParameterless: true
        )
        XCTAssertTrue(IOS27ToolSchemaBuilder.schemaProperties(for: parameterlessTool).isEmpty)

        let scope = RuntimeToolScope(toolNames: [" health-query ", "calendar-create-event", "health-query", ""])
        XCTAssertEqual(scope.toolNames, ["calendar-create-event", "health-query"])
        XCTAssertFalse(scope.isEmpty)
    }

    // MARK: - 主题 5：技能契约 V2、工具解析与守卫路由

    func testSkillContractV2MetadataFeedsRuntimePoliciesAndHealthToolAllowlist() throws {
        let health = try loadSkillMarkdown(id: "health")
        XCTAssertEqual(health.metadata.type, .device)
        XCTAssertEqual(
            Set(health.metadata.allowedTools),
            ["health-activity-summary", "health-query", "health-report"]
        )
        XCTAssertEqual(health.metadata.allowedTools.count, 3)

        let clipboard = try loadSkillMarkdown(id: "clipboard")
        XCTAssertEqual(clipboard.metadata.type, .device)
        XCTAssertEqual(Set(clipboard.metadata.allowedTools), ["clipboard-read", "clipboard-write"])
        let readPolicy = clipboard.metadata.sideEffects.effectivePolicy(forTool: "clipboard-read")
        XCTAssertEqual(readPolicy.level, .read)
        let writePolicy = clipboard.metadata.sideEffects.effectivePolicy(forTool: "clipboard-write")
        XCTAssertEqual(writePolicy.level, .write)
        XCTAssertTrue(writePolicy.requiresExplicitIntent)

        let translate = try loadSkillMarkdown(id: "translate")
        XCTAssertEqual(translate.metadata.type, .content)
        XCTAssertTrue(translate.metadata.allowedTools.isEmpty)

        let calendar = try loadSkillMarkdown(id: "calendar")
        XCTAssertTrue(calendar.metadata.history.keepActiveSkill)
        XCTAssertTrue(calendar.metadata.history.preservePendingClarification)
    }

    func testRuntimeToolContractsRegistryAndTextProtocolParser() {
        let clipboardContract = PhoneGroundToolContract(
            evidenceTypes: [.clipboard],
            answerContract: .groundedDataSummary,
            freshness: .userScopedData,
            supportsRecovery: false
        )
        let healthContract = PhoneGroundToolContract(
            evidenceTypes: [.health],
            answerContract: .groundedDataSummary,
            freshness: .userScopedData,
            supportsRecovery: true
        )

        let registry = ToolContractRegistry(descriptors: [
            ToolContractDescriptor(
                name: "clipboard-read",
                description: "读取剪贴板",
                parameters: "",
                phoneGroundContract: clipboardContract,
                aliases: ["read_clipboard"],
                isParameterless: true
            ),
            ToolContractDescriptor(
                name: "health-query",
                description: "查询健康指标",
                parameters: "metric: 指标名",
                phoneGroundContract: healthContract,
                requiredParameters: ["metric"]
            ),
            ToolContractDescriptor(
                name: "web-search",
                description: "联网搜索",
                parameters: "query: 搜索词",
                requiredParameters: ["query"],
                aliases: ["web_search", "search-web", "search_web"]
            ),
            ToolContractDescriptor(
                name: "web-fetch",
                description: "读取网页",
                parameters: "url: 网址",
                requiredParameters: ["url"],
                aliases: ["web_fetch", "fetch-web", "fetch_web", "read-url"]
            ),
            ToolContractDescriptor(
                name: "contacts-delete",
                description: "删除联系人",
                parameters: "name: 姓名",
                requiredParameters: ["name"],
                aliases: ["contacts_delete", "contacts-delete-contact"]
            )
        ])

        XCTAssertEqual(registry.phoneGroundContract(for: "clipboard-read"), clipboardContract)
        XCTAssertEqual(registry.phoneGroundContract(for: "read_clipboard"), clipboardContract)
        XCTAssertEqual(registry.phoneGroundContract(for: "health-query"), healthContract)
        XCTAssertEqual(registry.canonicalName(for: "search_web"), "web-search")
        XCTAssertEqual(registry.canonicalName(for: "  SEARCH_WEB  "), "web-search")
        XCTAssertEqual(registry.canonicalName(for: "fetch_web"), "web-fetch")
        XCTAssertEqual(registry.canonicalName(for: "read_url"), "web-fetch")
        XCTAssertEqual(registry.canonicalName(for: "contacts_delete"), "contacts-delete")
        XCTAssertTrue(registry.validatesArguments([:], for: "clipboard-read"))
        XCTAssertFalse(registry.validatesArguments(["metric": "   "], for: "health-query"))
        XCTAssertTrue(registry.validatesArguments(["metric": "steps"], for: "health-query"))

        // 文本协议往返：从 RuntimeToolCall 生成协议包再用 ToolCallTextParser 还原
        let call = RuntimeToolCall(
            name: "health-query",
            arguments: ["metric": "steps", "range": "today"],
            source: .textProtocol
        )
        let envelope = call.textProtocolEnvelope
        let parsed = ToolCallTextParser.parseRuntimeToolCalls(envelope, registry: registry)
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed.first?.name, "health-query")
        XCTAssertEqual(parsed.first?.arguments["metric"] as? String, "steps")
        XCTAssertEqual(parsed.first?.arguments["range"] as? String, "today")

        // 协议别名与规范化
        let aliasOutput = "<tool_call>{\"name\":\"read_clipboard\",\"arguments\":{}}</tool_call>"
        let aliasParsed = ToolCallTextParser.parseRuntimeToolCalls(aliasOutput, registry: registry)
        XCTAssertEqual(aliasParsed.first?.name, "clipboard-read")

        let loadSkillText = "<tool_call>{\"name\":\"load-skill\",\"arguments\":{\"skill\":\"health\"}}</tool_call>"
        let loadSkillParsed = ToolCallTextParser.parseRuntimeToolCalls(loadSkillText, registry: registry)
        XCTAssertEqual(loadSkillParsed.first?.name, "load_skill")
    }

    func testGuardedRouterDirectAnswerAndSkillDecisionReasons() {
        let enabledSkills: Set<String> = ["contacts", "calendar", "reminders", "translate"]

        // 解释/定义类提问必须走 directAnswer 阻断模型回退
        let explainDecision = GuardedSkillRouter.route(
            for: "什么是本地端侧大模型？",
            enabledSkillIDs: enabledSkills
        )
        XCTAssertEqual(explainDecision?.action, .answerDirectly)
        XCTAssertNil(explainDecision?.skillID)
        XCTAssertEqual(explainDecision?.reason, "direct_answer")

        // 明确设备请求路由到对应技能并给出标准原因
        let calendarDecision = GuardedSkillRouter.route(
            for: "帮我创建一个明天下午三点的会议",
            enabledSkillIDs: enabledSkills
        )
        XCTAssertEqual(calendarDecision?.action, .useSkill)
        XCTAssertEqual(calendarDecision?.skillID, "calendar")
        XCTAssertFalse(calendarDecision?.reason.isEmpty ?? true)

        // 禁用技能不会被路由命中
        let disabledCalendar = GuardedSkillRouter.route(
            for: "帮我创建一个明天下午三点的会议",
            enabledSkillIDs: ["contacts"]
        )
        XCTAssertNil(disabledCalendar)
    }

    // MARK: - 主题 6：生成事务、卡死恢复协议替身、冷完成下载重水合与防抖保存

    @MainActor
    private final class MockGenerationBackend: GenerationBackendControlling {
        var isGenerating = false
        var cancelCallCount = 0
        var resetKVCount = 0
        var abandonReasons: [String] = []
        var unloadCallCount = 0
        var onCancel: (() -> Void)?

        func cancel() {
            cancelCallCount += 1
            onCancel?()
        }

        func resetKVSession() async {
            resetKVCount += 1
        }

        func abandonActiveRuntime(reason: String) async {
            abandonReasons.append(reason)
        }

        func unloadAsync() async {
            unloadCallCount += 1
        }
    }

    @MainActor
    func testStuckGenerationRecoveryAndCancellationWithMockBackend() async throws {
        // 1. 后端已空闲时，恢复直接终止卡住事务并重置 KV（仅当开始过流式输出）
        let idleBackend = MockGenerationBackend()
        let coordinator1 = GenerationRecoveryCoordinator(backend: idleBackend, terminationTimeout: 0.2)
        coordinator1.setReady(modelID: "gemma-e4b", backend: "gpu")
        let txn1 = try XCTUnwrap(coordinator1.beginGenerationIfPossible())
        txn1.beginStreamAttempt()
        let recovered1 = await coordinator1.recoverStuckGenerationIfBackendIdle(minimumAge: 0, reason: "watchdog_idle")
        XCTAssertEqual(recovered1?.id, txn1.id)
        XCTAssertTrue(txn1.isTerminal)
        XCTAssertEqual(idleBackend.cancelCallCount, 0)
        XCTAssertEqual(idleBackend.resetKVCount, 1)
        XCTAssertEqual(coordinator1.sessionState, .ready(modelID: "gemma-e4b", backend: "gpu"))

        // 2. 后端仍在运行且响应 cancel() 正常停止时：先 cancel 后终止再 resetKV
        let activeBackend = MockGenerationBackend()
        activeBackend.isGenerating = true
        let coordinator2 = GenerationRecoveryCoordinator(backend: activeBackend, terminationTimeout: 0.5)
        coordinator2.setReady(modelID: "gemma-e4b", backend: "gpu")
        let txn2 = try XCTUnwrap(coordinator2.beginGenerationIfPossible())
        txn2.beginStreamAttempt()
        activeBackend.onCancel = {
            activeBackend.isGenerating = false
            txn2.markTerminated(reason: .userCancelled)
        }
        let cancelResult = await coordinator2.cancelCurrentGeneration()
        XCTAssertEqual(cancelResult, .completed)
        XCTAssertEqual(activeBackend.cancelCallCount, 1)
        XCTAssertEqual(activeBackend.resetKVCount, 1)
        XCTAssertEqual(coordinator2.sessionState, .ready(modelID: "gemma-e4b", backend: "gpu"))

        // 3. 后端卡死且完全不响应 cancel() 时：触发隔离放弃运行时，禁止排队卸载并阻断后续新推理
        let hungBackend = MockGenerationBackend()
        hungBackend.isGenerating = true
        let coordinator3 = GenerationRecoveryCoordinator(backend: hungBackend, terminationTimeout: 0.05)
        coordinator3.setReady(modelID: "gemma-e4b", backend: "gpu")
        let txn3 = try XCTUnwrap(coordinator3.beginGenerationIfPossible())
        txn3.beginStreamAttempt()
        txn3.markFirstTokenReceived()
        let timedOutResult = await coordinator3.cancelCurrentGeneration()
        XCTAssertEqual(timedOutResult, .isolated)
        XCTAssertFalse(timedOutResult.canStartNewRuntime)
        XCTAssertEqual(hungBackend.abandonReasons.count, 1)
        XCTAssertEqual(hungBackend.unloadCallCount, 0)

        let unloadOutcome = await coordinator3.unload()
        // coordinator3 已进入 failed 状态，unload 行为不得强行忽略未完成阻塞
        if case .failed(let err) = coordinator3.sessionState {
            XCTAssertTrue(err.message.contains("timed out"))
        } else if unloadOutcome == .unloaded {
            // 若先被 fail 清空 currentTransaction 后的卸载同样安全可控
            XCTAssertEqual(hungBackend.unloadCallCount, 1)
        }
    }

    func testBackgroundDownloadsCanRehydrateColdCompletedTasks() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("phoneclaw-rehydrate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let partialURL = tempDir.appendingPathComponent("weights.bin.part")
        let downloadedTempURL = tempDir.appendingPathComponent("cfnetwork-tmp.bin")
        let manifestURL = tempDir.appendingPathComponent("manifest.json")
        let resumeURL = tempDir.appendingPathComponent("resume.data")

        let context = BackgroundDownloadTaskContext(
            assetID: "gemma4-e2b",
            relativePath: "weights.bin",
            sourceLabel: "mirror",
            sourceURL: URL(string: "https://example.com/weights.bin")!,
            partialFilePath: partialURL.path,
            resumeDataFilePath: resumeURL.path,
            manifestFilePath: manifestURL.path,
            rangeOffset: 5,
            usesResumeData: false
        )

        let encoded = try XCTUnwrap(context.taskDescription)
        let decoded = BackgroundDownloadTaskContext.decode(from: encoded)
        XCTAssertEqual(decoded, context)

        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let manifest = DownloadManifest(
            assetID: "gemma4-e2b",
            createdAt: now,
            updatedAt: now,
            files: [
                DownloadManifestFile(
                    relativePath: "weights.bin",
                    state: .downloading,
                    downloadedBytes: 5,
                    expectedBytes: 10,
                    selectedSourceLabel: "mirror",
                    metadata: nil
                )
            ]
        )
        let encodedManifest = try JSONEncoder.downloadManifestEncoder.encode(manifest)
        try encodedManifest.write(to: manifestURL, options: [.atomic])

        let bgSession = BackgroundDownloadSession(configuration: .ephemeral)
        defer { bgSession.invalidateAndCancel() }

        // 写入前 5 字节分片 + 后 5 字节冷完成临时文件，以 HTTP 206 续传合并
        try Data("HELLO".utf8).write(to: partialURL)
        try Data("WORLD".utf8).write(to: downloadedTempURL)
        try bgSession.rehydrateColdCompletedFile(
            from: downloadedTempURL,
            context: context,
            statusCode: 206
        )
        let merged = try Data(contentsOf: partialURL)
        XCTAssertEqual(String(decoding: merged, as: UTF8.self), "HELLOWORLD")

        let updatedData = try Data(contentsOf: manifestURL)
        let updatedManifest = try JSONDecoder.downloadManifestDecoder.decode(DownloadManifest.self, from: updatedData)
        XCTAssertEqual(updatedManifest.files.first?.downloadedBytes, 10)

        // Range 偏移与本地分片不一致时必须拒绝合并以免文件损坏
        try Data("ABC".utf8).write(to: partialURL)
        let mismatchedTemp = tempDir.appendingPathComponent("cfnetwork-mismatch.bin")
        try Data("WORLD".utf8).write(to: mismatchedTemp)
        XCTAssertThrowsError(
            try bgSession.rehydrateColdCompletedFile(
                from: mismatchedTemp,
                context: context,
                statusCode: 206
            )
        )
    }

    func testStreamingSessionSaveHasBoundedDebounceAndCleansCursor() {
        let t0 = Date(timeIntervalSince1970: 1_780_000_000)
        let first = SessionSaveDebouncePolicy.delaySeconds(pendingStartedAt: nil, now: t0)
        XCTAssertEqual(first.delay, SessionSaveDebouncePolicy.defaultDebounceInterval, accuracy: 0.001)
        XCTAssertEqual(first.updatedPendingStartedAt, t0)

        // 超过 maxPendingInterval (3.0s) 后延迟归零立即落盘，杜绝无限延后
        let capped = SessionSaveDebouncePolicy.delaySeconds(
            pendingStartedAt: t0,
            now: t0.addingTimeInterval(3.1)
        )
        XCTAssertEqual(capped.delay, 0, accuracy: 0.001)

        // 清理末尾流式光标但不误伤正常文本
        XCTAssertEqual(ChatSessionContentSanitizer.strippingStreamingCursor(from: "正在生成▍"), "正在生成")
        XCTAssertEqual(ChatSessionContentSanitizer.strippingStreamingCursor(from: "完整回复"), "完整回复")
    }

    // MARK: - 主题 7：远端密钥隔离、配对来源策略与结构化 Token 预算

    func testRemoteGatewaySecretsStayOutOfUserDefaultsAndPairingChecksOrigin() throws {
        let suiteName = "ai.phoneclaw.tests.binding.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let credentialStore = InMemoryCredentialStore()
        let bindingStore = BindingStore(defaults: defaults, credentialStore: credentialStore)

        let binding = MacBinding(
            macID: "mac-studio-01",
            name: "Work Mac",
            secret: "top-secret-token-xyz",
            boundAt: Date(timeIntervalSince1970: 1_780_000_000),
            endpoint: "http://192.168.1.10:8080"
        )
        bindingStore.save(binding)

        // UserDefaults 中的原始持久化 JSON 绝不能包含明文 secret
        let rawData = try XCTUnwrap(defaults.data(forKey: BindingStore.defaultsKey))
        let rawJSON = String(decoding: rawData, as: UTF8.self)
        XCTAssertFalse(rawJSON.contains("top-secret-token-xyz"))

        // 凭证存储保留真实密钥，读取绑定可完整回水合 secret
        XCTAssertEqual(
            credentialStore.load(service: KeychainServiceNames.remoteBindings, account: "mac-studio-01"),
            "top-secret-token-xyz"
        )
        XCTAssertEqual(bindingStore.binding(macID: "mac-studio-01")?.secret, "top-secret-token-xyz")

        // 删除后凭证存储同步清除
        bindingStore.remove(macID: "mac-studio-01")
        XCTAssertNil(credentialStore.load(service: KeychainServiceNames.remoteBindings, account: "mac-studio-01"))

        // PairedDevice 编码同样刻意排除 token
        let device = PairedDevice(id: "dev-1", name: "iPhone 17", pairedAt: Date(), token: "device-secret-abc")
        let deviceData = try JSONEncoder().encode(device)
        let deviceJSON = String(decoding: deviceData, as: UTF8.self)
        XCTAssertFalse(deviceJSON.contains("device-secret-abc"))

        // PairOriginPolicy 仅放行回环来源，拦截跨站源
        XCTAssertTrue(PairOriginPolicy.allows(origin: nil, referer: nil))
        XCTAssertTrue(PairOriginPolicy.allows(origin: "http://localhost:3000", referer: nil))
        XCTAssertTrue(PairOriginPolicy.allows(origin: "http://127.0.0.1:8080", referer: "http://[::1]:8080/pair"))
        XCTAssertFalse(PairOriginPolicy.allows(origin: "https://evil.example.com", referer: nil))
        XCTAssertFalse(PairOriginPolicy.allows(origin: "http://localhost:3000", referer: "https://evil.example.com/attack"))
    }

    func testStructuredTranscriptBudgetingFeedsRuntimeObservability() {
        let prompt = """
        <|turn>system
        你是本地助手。
        <turn|>
        <|turn>user
        第一轮问题
        <turn|>
        <|turn>model
        第一轮回答内容很长很长用来消耗一部分预算
        <turn|>
        <|turn>user
        当前问题
        <turn|>
        <|turn>model
        """
        let profile = PromptRuntimeProfile.fromGemmaPrompt(prompt, baseInstructions: "基础规则")
        XCTAssertTrue(profile.instructions?.contains("基础规则") ?? false)
        XCTAssertTrue(profile.instructions?.contains("你是本地助手。") ?? false)
        XCTAssertEqual(profile.transcript.turns.count, 4)
        XCTAssertGreaterThan(profile.tokenBreakdown.totalTokens, 0)

        let budgeted = profile.applyingTokenBudget(maxInputTokens: 20)
        XCTAssertLessThanOrEqual(budgeted.transcript.turns.count, profile.transcript.turns.count)
        XCTAssertTrue(budgeted.prompt.contains("当前问题"))
    }

    // MARK: - 主题 8：Live / LiveLand 事件契约、音频配置、路由与灵动岛投影

    func testLiveOutputEventAndAudioIOConfigurationContracts() {
        let events: [LiveOutputEventModel] = [
            .marker(.complete),
            .marker(.interrupted),
            .marker(.thinking),
            .speechToken("你好"),
            .skillCall(name: "calendar-query-events", argumentsJSON: #"{"period":"today"}"#),
            .skillResult("今天有 2 个日程"),
            .done
        ]
        XCTAssertEqual(events.count, 7)

        // 双工主 Live 语音聊天与纯录音测量配置相互独立
        XCTAssertEqual(LiveAudioIOConfiguration.duplexVoiceChat.sessionMode, .voiceChat)
        XCTAssertTrue(LiveAudioIOConfiguration.duplexVoiceChat.enableVoiceProcessing)
        XCTAssertTrue(LiveAudioIOConfiguration.duplexVoiceChat.enableOutputPlayback)
        XCTAssertEqual(LiveAudioIOConfiguration.duplexVoiceChat.playbackSampleRate, 22050)

        XCTAssertEqual(LiveAudioIOConfiguration.inputOnlyMeasurement.sessionMode, .measurement)
        XCTAssertFalse(LiveAudioIOConfiguration.inputOnlyMeasurement.enableVoiceProcessing)
        XCTAssertFalse(LiveAudioIOConfiguration.inputOnlyMeasurement.enableOutputPlayback)
        XCTAssertTrue(LiveAudioIOConfiguration.inputOnlyMeasurement.activateSessionOffMainThread)
    }

    func testLiveLandLaunchRoutingAndRequestStoreIsolation() {
        XCTAssertEqual(LiveLaunchRoute.liveLandURL.absoluteString, "phoneclaw://liveland")
        XCTAssertEqual(LiveLaunchRoute.voiceURL.absoluteString, "phoneclaw://live?mode=voice")
        XCTAssertEqual(LiveLaunchRoute.parse(LiveLaunchRoute.liveLandURL), .liveLand)
        XCTAssertEqual(LiveLaunchRoute.parse(LiveLaunchRoute.voiceURL), .voice)
        XCTAssertNil(LiveLaunchRoute.parse(URL(string: "https://example.com/liveland")!))

        // 消费彼此独立的启动请求标识
        _ = LiveLaunchRequestStore.consumeLiveLandLaunchRequest()
        _ = LiveLaunchRequestStore.consumeVoiceLaunchRequest()

        LiveLaunchRequestStore.requestLiveLandLaunch()
        XCTAssertFalse(LiveLaunchRequestStore.consumeVoiceLaunchRequest())
        XCTAssertTrue(LiveLaunchRequestStore.consumeLiveLandLaunchRequest())
        XCTAssertFalse(LiveLaunchRequestStore.consumeLiveLandLaunchRequest())

        LiveLaunchRequestStore.requestVoiceLaunch()
        XCTAssertFalse(LiveLaunchRequestStore.consumeLiveLandLaunchRequest())
        XCTAssertTrue(LiveLaunchRequestStore.consumeVoiceLaunchRequest())
    }

    func testLiveLandSkillPromptPolicyStateTransitions() {
        let accepted = LiveLandSkillPromptPolicy.makeSkillPrompt(
            phase: .accepted,
            detail: "   "
        )
        XCTAssertEqual(accepted.status, .understanding)
        XCTAssertEqual(accepted.phase, "understanding")
        XCTAssertEqual(accepted.detail, "已收到，正在理解")

        let searching = LiveLandSkillPromptPolicy.makeSkillPrompt(
            phase: .searching,
            detail: "正在搜索今日天气",
            skillID: "web-search",
            toolName: "web-search"
        )
        XCTAssertEqual(searching.status, .querying)
        XCTAssertEqual(searching.phase, "searching")
        XCTAssertEqual(searching.skillID, "web-search")

        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let remaining = LiveLandSkillPromptPolicy.remainingDwellSeconds(
            visibleStartedAt: now.addingTimeInterval(-0.3),
            now: now
        )
        XCTAssertEqual(remaining, LiveLandSkillPromptPolicy.minimumDwellSeconds - 0.3, accuracy: 0.001)

        XCTAssertEqual(
            LiveLandSkillPromptPolicy.formatResultDialog("未能连接服务器", success: false),
            "未完成\n未能连接服务器"
        )
        XCTAssertEqual(
            LiveLandSkillPromptPolicy.formatResultDialog("", success: false),
            "未完成"
        )
    }

    func testLiveIslandPresentationModelSeparatesVoiceSkillAndResultSurfaces() {
        let voiceModel = LiveIslandPresentationModel(
            state: LiveIslandStateSnapshot(phase: "listening", detail: "请讲")
        )
        XCTAssertEqual(voiceModel.stage, .voice)
        XCTAssertEqual(voiceModel.visualPhase, .voice)
        XCTAssertEqual(voiceModel.accent, .amber)
        XCTAssertEqual(voiceModel.compactGlyphDiameter, 22)
        XCTAssertEqual(voiceModel.expandedGlyphDiameter, 28)
        XCTAssertFalse(voiceModel.showsCompactTrailingStatus)

        let skillModel = LiveIslandPresentationModel(
            state: LiveIslandStateSnapshot(
                phase: "searching",
                detail: "正在查询",
                skillID: "web-search",
                toolName: "web-search"
            )
        )
        XCTAssertEqual(skillModel.stage, .searching)
        XCTAssertEqual(skillModel.visualPhase, .skill)
        XCTAssertEqual(skillModel.moodText, "正在查询")
        XCTAssertEqual(skillModel.compactGlyphDiameter, 24)
        XCTAssertEqual(skillModel.expandedGlyphDiameter, 32)
        XCTAssertTrue(skillModel.showsCompactTrailingStatus)

        let failedResultModel = LiveIslandPresentationModel(
            state: LiveIslandStateSnapshot(
                phase: "result",
                headline: "日程查询",
                detail: "总结\n- 今天无日程\n来源：本地日历",
                success: false
            )
        )
        XCTAssertEqual(failedResultModel.stage, .result)
        XCTAssertEqual(failedResultModel.visualPhase, .result)
        XCTAssertEqual(failedResultModel.accent, .red)
        XCTAssertEqual(failedResultModel.moodText, "未完成")
        XCTAssertEqual(failedResultModel.resultHeadline, "- 今天无日程")
        XCTAssertEqual(failedResultModel.resultPlainText, "今天无日程")
        XCTAssertEqual(failedResultModel.resultAccessibilityText, "未完成，今天无日程")

        // English & Japanese Dynamic Island localization regression checks
        let enSkill = LiveIslandPresentationModel(
            state: LiveIslandStateSnapshot(
                phase: "searching",
                detail: "",
                skillID: "web-search",
                toolName: "web-search"
            ),
            languageCode: "en-US"
        )
        XCTAssertEqual(enSkill.skillStatusText, "Searching")
        XCTAssertEqual(enSkill.moodText, "Searching")

        let enFailed = LiveIslandPresentationModel(
            state: LiveIslandStateSnapshot(
                phase: "result",
                headline: "",
                detail: "Summary\n- No events today\nSource: Local Calendar",
                success: false
            ),
            languageCode: "en-US"
        )
        XCTAssertEqual(enFailed.moodText, "Incomplete")
        XCTAssertEqual(enFailed.resultPlainText, "No events today")
        XCTAssertEqual(enFailed.resultAccessibilityText, "Incomplete, No events today")

        let jaFallback = LiveIslandPresentationModel(
            state: LiveIslandStateSnapshot(phase: "result", headline: "", detail: "", success: true),
            languageCode: "ja-JP"
        )
        XCTAssertEqual(jaFallback.moodText, "結果")
        XCTAssertEqual(jaFallback.resultPlainText, "結果の準備ができました")

        XCTAssertEqual(
            LiveLandSkillPromptPolicy.formatResultDialog("Network error", success: false, incompletePrefix: "Incomplete"),
            "Incomplete\nNetwork error"
        )
    }

    func testLiveLandPreBackgroundBackendPolicyNeverPromotesCPUWithVisionGPU() {
        // CPU 主后端 + 前台发图升级多模态导致 usesMetalGPU == true：绝不能误记为 "gpu"
        XCTAssertNil(
            LiveLandSkillPromptPolicy.preBackgroundBackendToRestore(
                sessionState: .ready(modelID: "gemma4-e2b", backend: "cpu"),
                preferredBackend: "cpu",
                usesMetalGPU: true
            )
        )
        XCTAssertNil(
            LiveLandSkillPromptPolicy.preBackgroundBackendToRestore(
                sessionState: .ready(modelID: "gemma4-e2b", backend: "cpu"),
                preferredBackend: "gpu",
                usesMetalGPU: true
            )
        )
        // 远程 / Apple 后端即便标志位异常亦不得误记为本地 GPU
        XCTAssertNil(
            LiveLandSkillPromptPolicy.preBackgroundBackendToRestore(
                sessionState: .ready(modelID: "remote::mac::m", backend: "remote"),
                preferredBackend: "gpu",
                usesMetalGPU: true
            )
        )
        // 真实 GPU 主后端就绪态：必须登记待恢复 "gpu"
        XCTAssertEqual(
            LiveLandSkillPromptPolicy.preBackgroundBackendToRestore(
                sessionState: .ready(modelID: "gemma4-e2b", backend: "gpu"),
                preferredBackend: "gpu",
                usesMetalGPU: true
            ),
            "gpu"
        )
        // 切换目标为 CPU 时不登记，切换目标为 GPU 时登记
        XCTAssertNil(
            LiveLandSkillPromptPolicy.preBackgroundBackendToRestore(
                sessionState: .switching(
                    from: BackendSwitch(modelID: "gemma4-e2b", backend: "gpu"),
                    to: BackendSwitch(modelID: "gemma4-e2b", backend: "cpu")
                ),
                preferredBackend: "gpu",
                usesMetalGPU: true
            )
        )
        XCTAssertEqual(
            LiveLandSkillPromptPolicy.preBackgroundBackendToRestore(
                sessionState: .switching(
                    from: BackendSwitch(modelID: "gemma4-e2b", backend: "cpu"),
                    to: BackendSwitch(modelID: "gemma4-e2b", backend: "gpu")
                ),
                preferredBackend: "cpu",
                usesMetalGPU: false
            ),
            "gpu"
        )
        // 生成中过渡态：权威主后端为 CPU 且开启视觉 GPU，即便用户刚改偏好为 GPU（尚未重载生效），绝不误记为 "gpu"
        XCTAssertNil(
            LiveLandSkillPromptPolicy.preBackgroundBackendToRestore(
                sessionState: .generating(modelID: "gemma4-e2b", txnID: UUID()),
                activePrimaryBackend: "cpu",
                preferredBackend: "gpu",
                usesMetalGPU: true
            )
        )
        // 生成中过渡态：权威主后端为 GPU 时必须登记 "gpu"
        XCTAssertEqual(
            LiveLandSkillPromptPolicy.preBackgroundBackendToRestore(
                sessionState: .generating(modelID: "gemma4-e2b", txnID: UUID()),
                activePrimaryBackend: "gpu",
                preferredBackend: "cpu",
                usesMetalGPU: false
            ),
            "gpu"
        )
        // 加载中过渡态：正在加载 GPU 主后端但尚未点亮 usesMetalGPU 时，依据权威 activePrimaryBackend 仍须登记 "gpu"
        XCTAssertEqual(
            LiveLandSkillPromptPolicy.preBackgroundBackendToRestore(
                sessionState: .loading(modelID: "gemma4-e2b", phase: .preparingAccelerator),
                activePrimaryBackend: "gpu",
                preferredBackend: "cpu",
                usesMetalGPU: false
            ),
            "gpu"
        )
        XCTAssertNil(
            LiveLandSkillPromptPolicy.preBackgroundBackendToRestore(
                sessionState: .loading(modelID: "gemma4-e2b", phase: .loadingWeights),
                activePrimaryBackend: "cpu",
                preferredBackend: "gpu",
                usesMetalGPU: true
            )
        )
        // 未提供权威主后端时回退偏好与 Metal 占用组合判定
        XCTAssertNil(
            LiveLandSkillPromptPolicy.preBackgroundBackendToRestore(
                sessionState: .generating(modelID: "gemma4-e2b", txnID: UUID()),
                preferredBackend: "cpu",
                usesMetalGPU: true
            )
        )
        XCTAssertEqual(
            LiveLandSkillPromptPolicy.preBackgroundBackendToRestore(
                sessionState: .generating(modelID: "gemma4-e2b", txnID: UUID()),
                preferredBackend: "gpu",
                usesMetalGPU: true
            ),
            "gpu"
        )
        // 空闲态未占用 GPU 时不登记
        XCTAssertNil(
            LiveLandSkillPromptPolicy.preBackgroundBackendToRestore(
                sessionState: .idle,
                preferredBackend: "gpu",
                usesMetalGPU: false
            )
        )
    }

    func testHeadlessAbortSettlementGateAndDraftSanitizerPreventDuplicateBannerAndIntermediateLeaks() {
        // 1. 中止草稿清洗：必须拦截半截 JSON 对象/数组、代码块围栏及任意位置的未闭合 <tool_call
        XCTAssertEqual(ChatSessionContentSanitizer.sanitizeUserVisibleAbortDraft(#"{"city": "Bei"#), "")
        XCTAssertEqual(ChatSessionContentSanitizer.sanitizeUserVisibleAbortDraft(#"[{"step": 1, "skill": "wea"#), "")
        XCTAssertEqual(ChatSessionContentSanitizer.sanitizeUserVisibleAbortDraft("[\n  \"weather\", \"cal"), "")
        XCTAssertEqual(ChatSessionContentSanitizer.sanitizeUserVisibleAbortDraft("```json\n{\"a\": 1"), "")
        XCTAssertEqual(ChatSessionContentSanitizer.sanitizeUserVisibleAbortDraft("<tool_call"), "")
        XCTAssertEqual(ChatSessionContentSanitizer.sanitizeUserVisibleAbortDraft("正在查询天气<tool_call"), "")
        // 合法自然语言答复与带引用编号开头不得被误伤
        XCTAssertEqual(
            ChatSessionContentSanitizer.sanitizeUserVisibleAbortDraft("[1] 北京今日晴转多云，最高 24℃▍"),
            "[1] 北京今日晴转多云，最高 24℃"
        )

        // 2. 带界面流已完成内存熔断结算后，外层同交易再调 consumeSettlement 必须返回 .skip，杜绝二次弹重复 ❌ 横幅
        var gate = HeadlessAbortSettlementGate()
        let uiTxnID = UUID()
        gate.markUIStreamAbortSettled(transactionID: uiTxnID)
        XCTAssertEqual(
            gate.consumeSettlement(
                transactionID: uiTxnID,
                isCancelled: false,
                isMemoryPressure: true,
                sanitizedFallbackDraft: ""
            ),
            .skip,
            "带界面流已结算的交易绝不可二次误入无界面熔断结算"
        )

        // 3. 内部控制面无界面流（capturesUserVisibleDraft: false）内存熔断不得泄漏半截 JSON，且仅消费一次
        gate.resetForNewTurn()
        let jsonTxnID = UUID()
        gate.recordHeadlessAbort(
            isMemoryPressure: true,
            capturesUserVisibleDraft: false,
            containsToolCall: false,
            sanitizedDraft: #"{"city": "Bei"#,
            abortDescription: "内存不足"
        )
        XCTAssertEqual(
            gate.consumeSettlement(
                transactionID: jsonTxnID,
                isCancelled: false,
                isMemoryPressure: true
            ),
            .settleMemoryPressure(draft: "", abortDescription: "内存不足")
        )
        XCTAssertEqual(
            gate.consumeSettlement(
                transactionID: jsonTxnID,
                isCancelled: false,
                isMemoryPressure: true
            ),
            .skip,
            "同一笔无界面熔断交易最多只允许消费结算一次"
        )

        // 4. 面向用户无界面流（capturesUserVisibleDraft: true）保留合法自然语言草稿，但拦截未闭合 <tool_call
        gate.resetForNewTurn()
        let webTxnID = UUID()
        gate.recordHeadlessAbort(
            isMemoryPressure: true,
            capturesUserVisibleDraft: true,
            containsToolCall: false,
            sanitizedDraft: "今日上海天气晴朗，气温 22℃",
            abortDescription: "内存不足"
        )
        XCTAssertEqual(
            gate.consumeSettlement(
                transactionID: webTxnID,
                isCancelled: false,
                isMemoryPressure: true
            ),
            .settleMemoryPressure(draft: "今日上海天气晴朗，气温 22℃", abortDescription: "内存不足")
        )

        gate.resetForNewTurn()
        let leakedToolTxnID = UUID()
        gate.recordHeadlessAbort(
            isMemoryPressure: true,
            capturesUserVisibleDraft: true,
            containsToolCall: false,
            sanitizedDraft: "正在查询<tool_call",
            abortDescription: "内存不足"
        )
        XCTAssertEqual(
            gate.consumeSettlement(
                transactionID: leakedToolTxnID,
                isCancelled: false,
                isMemoryPressure: true
            ),
            .settleMemoryPressure(draft: "", abortDescription: "内存不足"),
            "无界面草稿包含未闭合 <tool_call 时必须清空草稿，避免吞掉内存报错"
        )

        // 5. 同回合非流挂起阶段（无 pending 无界面标记）用户取消仍须放行一次以清理占位光标，二次幂等跳过
        gate.resetForNewTurn()
        let nonStreamCancelTxnID = UUID()
        XCTAssertEqual(
            gate.consumeSettlement(
                transactionID: nonStreamCancelTxnID,
                isCancelled: true,
                isMemoryPressure: false,
                sanitizedFallbackDraft: "已生成的部分网页答复"
            ),
            .settleCancelled(draft: "已生成的部分网页答复")
        )
        XCTAssertEqual(
            gate.consumeSettlement(
                transactionID: nonStreamCancelTxnID,
                isCancelled: true,
                isMemoryPressure: false,
                sanitizedFallbackDraft: "已生成的部分网页答复"
            ),
            .skip
        )
    }
}
