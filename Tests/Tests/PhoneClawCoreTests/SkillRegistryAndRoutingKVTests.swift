import XCTest
@testable import PhoneClawCore

final class SkillRegistryAndRoutingKVTests: XCTestCase {

    // MARK: - DisabledSkillDefaultsStore 持久化与归一化契约

    func testDisabledSkillDefaultsStorePersistsNormalizedSortedIDsAcrossInstances() throws {
        let suiteName = "PhoneClawTests.DisabledSkillDefaultsStore.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(DisabledSkillDefaultsStore.defaultDisabledSkillIDsKey, "PhoneClaw.disabledSkillIDs")

        // 预设含空白与别名的历史持久化数据，验证启动即归一化并保持准确启用态
        defaults.set(
            ["  web-search  ", "contacts_delete", "", "   "],
            forKey: DisabledSkillDefaultsStore.defaultDisabledSkillIDsKey
        )

        var store = DisabledSkillDefaultsStore(userDefaults: defaults)
        XCTAssertEqual(store.disabledSkillIDs, Set(["web-search", "contacts"]))
        XCTAssertFalse(store.isSkillEnabled(skillID: "web-search", metadataDisabled: false))
        XCTAssertFalse(store.isSkillEnabled(skillID: "contacts", metadataDisabled: false))
        XCTAssertFalse(store.isSkillEnabled(skillID: "contacts-delete", metadataDisabled: false))
        XCTAssertTrue(store.isSkillEnabled(skillID: "calendar", metadataDisabled: false))

        // 元数据显式 disabled: true 时始终保持禁用
        XCTAssertFalse(store.isSkillEnabled(skillID: "calendar", metadataDisabled: true))

        // 切换开关后立即按字典序写回 UserDefaults
        store.setEnabled("calendar", enabled: false)
        store.setEnabled("contacts_delete", enabled: true)
        let persistedAfterToggle = defaults.stringArray(forKey: DisabledSkillDefaultsStore.defaultDisabledSkillIDsKey)
        XCTAssertEqual(persistedAfterToggle, ["calendar", "web-search"])

        // 跨新实例重加载后精确恢复禁用状态
        let reloadedStore = DisabledSkillDefaultsStore(userDefaults: defaults)
        XCTAssertEqual(reloadedStore.disabledSkillIDs, Set(["calendar", "web-search"]))
        XCTAssertFalse(reloadedStore.isSkillEnabled(skillID: "calendar", metadataDisabled: false))
        XCTAssertFalse(reloadedStore.isSkillEnabled(skillID: "web-search", metadataDisabled: false))
        XCTAssertTrue(reloadedStore.isSkillEnabled(skillID: "contacts", metadataDisabled: false))

        // 对抗回归（P2-3）：对于 SKILL.md 默认 disabled: true 的技能，用户未操作时默认禁用，
        // 但一旦用户显式调用 setEnabled(true)，启用偏好必须持久生效（跨实例重启不丢失）
        XCTAssertFalse(reloadedStore.isSkillEnabled(skillID: "experimental-skill", metadataDisabled: true))
        var mutableReloaded = reloadedStore
        mutableReloaded.setEnabled("experimental-skill", enabled: true)
        XCTAssertTrue(mutableReloaded.isSkillEnabled(skillID: "experimental-skill", metadataDisabled: true))

        let thirdInstance = DisabledSkillDefaultsStore(userDefaults: defaults)
        XCTAssertTrue(thirdInstance.isSkillEnabled(skillID: "experimental-skill", metadataDisabled: true))

        // 二次复审回归（P2-4）：默认启用的技能（metadataDisabled == false）被关闭后再重新开启时，
        // 仅应从 disabledSkillIDs 移除，绝不能污染写入 enabledSkillIDs，确保后续版本若将该技能下架（metadataDisabled 变更为 true）仍能正常禁用。
        var fourthInstance = thirdInstance
        fourthInstance.setEnabled("notes", enabled: false, metadataDisabled: false)
        XCTAssertFalse(fourthInstance.isSkillEnabled(skillID: "notes", metadataDisabled: false))
        fourthInstance.setEnabled("notes", enabled: true, metadataDisabled: false)
        XCTAssertTrue(fourthInstance.isSkillEnabled(skillID: "notes", metadataDisabled: false))
        XCTAssertFalse(fourthInstance.enabledSkillIDs.contains("notes"))
        XCTAssertFalse(fourthInstance.isSkillEnabled(skillID: "notes", metadataDisabled: true))
    }

    // MARK: - 第 3 层 FoundationModels 前置筛查解除死锁测试

    func testFoundationSkillRouteUnlocksImplicitNaturalLanguageWithoutLiteralSignal() {
        let implicitRequests = [
            "帮我查一下张总电话",
            "把刚才那段话记到备忘录里",
            "这周安排满吗",
            "看看 https://example.com 写了什么",
            "帮我处理一下这件事",
            "remind me to call Alice tomorrow"
        ]

        for request in implicitRequests {
            XCTAssertTrue(
                GuardedSkillRouter.shouldAttemptFoundationSkillRoute(
                    for: request,
                    hasEnabledCandidates: true,
                    isSystemModelAvailable: true
                ),
                "隐式请求「\(request)」不应再被字面信号前置条件锁死"
            )
        }

        XCTAssertFalse(
            GuardedSkillRouter.shouldAttemptFoundationSkillRoute(
                for: "帮我查一下张总电话",
                hasEnabledCandidates: false,
                isSystemModelAvailable: true
            )
        )
        XCTAssertFalse(
            GuardedSkillRouter.shouldAttemptFoundationSkillRoute(
                for: "帮我查一下张总电话",
                hasEnabledCandidates: true,
                isSystemModelAvailable: false
            )
        )
    }

    func testFoundationSkillRouteSkipsMinimalChitchatAndAllowsHybridPrompt() {
        let minimalAcknowledgments = [
            "",
            "   ",
            "谢谢",
            "好的！",
            "继续",
            "为什么？",
            "ok",
            "thanks"
        ]

        for phrase in minimalAcknowledgments {
            XCTAssertFalse(
                GuardedSkillRouter.shouldAttemptFoundationSkillRoute(
                    for: phrase,
                    hasEnabledCandidates: true,
                    isSystemModelAvailable: true
                ),
                "极短确认/纯续聊「\(phrase)」应跳过系统模型路由"
            )
        }

        XCTAssertTrue(
            GuardedSkillRouter.shouldAttemptFoundationSkillRoute(
                for: "好，顺便帮我查明天日程",
                hasEnabledCandidates: true,
                isSystemModelAvailable: true
            )
        )
    }

    // MARK: - 第 4 层活跃 KV 会话跳过白名单（正例：必须跳过，保护 lightDelta KV）

    func testActiveKVFollowUpAndPureKnowledgeWhitelistBypassesIntentProbe() {
        let followUps = [
            "继续",
            "继续说下去",
            "展开说说",
            "举个例子",
            "谢谢",
            "为什么",
            "为什么？",
            "好的。",
            "明白了",
            "还有吗？",
            "然后呢",
            "Go on",
            "Elaborate",
            "For example"
        ]

        for text in followUps {
            XCTAssertTrue(
                GuardedSkillRouter.shouldBypassModelIntentProbeForActiveConversation(text),
                "纯续聊/礼貌追问「\(text)」应跳过第 4 层探针以保护 KV 缓存"
            )
            XCTAssertFalse(
                GuardedSkillRouter.shouldAttemptModelIntentProbe(
                    userQuestion: text,
                    kvSessionActive: true,
                    sessionHasContext: true
                )
            )
        }

        let pureKnowledgeQuestions = [
            "什么是量子纠缠？",
            "为什么天空是蓝色的？",
            "牛顿三大定律的原理是什么",
            "解释一下TCP和UDP的区别",
            "宇宙是如何起源和发展的？",
            "地球上为什么存在生命？",
            "讲详细点好吗？",
            "Explain how TLS handshake works?"
        ]

        for question in pureKnowledgeQuestions {
            XCTAssertTrue(
                GuardedSkillRouter.shouldBypassModelIntentProbeForActiveConversation(question),
                "不含工具线索的纯知识问句「\(question)」应跳过第 4 层探针以保护 KV 缓存"
            )
            XCTAssertFalse(
                GuardedSkillRouter.shouldAttemptModelIntentProbe(
                    userQuestion: question,
                    kvSessionActive: true,
                    sessionHasContext: true
                )
            )
        }
    }

    // MARK: - 第 4 层工具线索与隐式混合意图对抗用例（反例：必须放行，绝不误跳过）

    func testActiveKVAdversarialToolAndHybridCuesNeverBypassIntentProbe() {
        let adversarialToolPrompts = [
            // 混合指代与隐式工具意图
            "那顺便帮我查一下明天日程",
            "把刚才那段话记到备忘录里",
            "好，谢谢，顺便翻译成英文",
            "帮我总结一下刚才的回答",
            "把这段改写润色一下",
            // 设备/系统实体词
            "我今天走了多少步数？",
            "帮我看看心率和睡眠",
            "查张总电话",
            "删掉刚才那条提醒",
            "打开剪贴板看看",
            "给老王发封邮件",
            "今天北京天气怎么样？",
            // 时间词与时间表达式
            "今天下午3点提醒我开会",
            "下周二有空吗",
            "明天有什么安排",
            "14:30有个会议",
            "10分钟后叫我",
            // 动作动词
            "写一段Swift代码",
            "查一下",
            "搜一下",
            "找找看",
            "加个待办",
            "存下来",
            "复制这句话",
            // URL / 外链 / 域名 / 邮箱
            "看看 https://example.com 讲了什么",
            "打开 github.com",
            "发消息到 foo@example.com",
            // 第一人称私有状态询问
            "我的密码在哪？",
            "where is my package?"
        ]

        for prompt in adversarialToolPrompts {
            XCTAssertFalse(
                GuardedSkillRouter.shouldBypassModelIntentProbeForActiveConversation(prompt),
                "含工具/混合意图的对抗用例「\(prompt)」严禁跳过第 4 层探针"
            )
            XCTAssertTrue(
                GuardedSkillRouter.shouldAttemptModelIntentProbe(
                    userQuestion: prompt,
                    kvSessionActive: true,
                    sessionHasContext: true
                ),
                "含工具/混合意图的对抗用例「\(prompt)」必须放行进入第 3/4 层"
            )
        }
    }

    // MARK: - 非活跃 KV 会话与探针 KV 重置守卫契约

    func testInactiveKVSessionNeverBypassesModelIntentProbe() {
        XCTAssertTrue(
            GuardedSkillRouter.shouldAttemptModelIntentProbe(
                userQuestion: "继续说下去",
                kvSessionActive: false,
                sessionHasContext: false
            )
        )
        XCTAssertTrue(
            GuardedSkillRouter.shouldAttemptModelIntentProbe(
                userQuestion: "什么是量子纠缠？",
                kvSessionActive: true,
                sessionHasContext: false
            )
        )
    }

    func testIsolatedProbeKVResetRespectsBackendCapability() {
        XCTAssertTrue(GuardedSkillRouter.shouldResetKVAfterIsolatedProbe(probeSharesPrimaryKVSession: true))
        XCTAssertFalse(GuardedSkillRouter.shouldResetKVAfterIsolatedProbe(probeSharesPrimaryKVSession: false))
    }

    func testContextClassificationGuardPreservesKVForPlainChatAndAllowsToolArtifacts() {
        // 普通闲聊多轮追问/纯百科：避免 DialogueAct 探针破坏主 KV
        XCTAssertFalse(
            GuardedSkillRouter.shouldClassifyContextArtifactInActiveConversation(
                userQuestion: "展开说说",
                artifactKind: .assistantAnswer,
                artifactSupportsRefresh: false,
                hasForcedContextAct: false,
                hasMatchedSkills: false,
                hasStickySkill: false,
                kvSessionActive: true,
                sessionHasContext: true
            )
        )
        XCTAssertFalse(
            GuardedSkillRouter.shouldClassifyContextArtifactInActiveConversation(
                userQuestion: "为什么天空是蓝色的？",
                artifactKind: .assistantAnswer,
                artifactSupportsRefresh: false,
                hasForcedContextAct: false,
                hasMatchedSkills: false,
                hasStickySkill: false,
                kvSessionActive: true,
                sessionHasContext: true
            )
        )

        // 普通回答后出现隐式工具/变换指令：必须放行分类
        XCTAssertTrue(
            GuardedSkillRouter.shouldClassifyContextArtifactInActiveConversation(
                userQuestion: "把刚才那段话记到备忘录里",
                artifactKind: .assistantAnswer,
                artifactSupportsRefresh: false,
                hasForcedContextAct: false,
                hasMatchedSkills: false,
                hasStickySkill: false,
                kvSessionActive: true,
                sessionHasContext: true
            )
        )

        // 上一轮是工具产物 / 图片回答 / 强制动作 / 粘性技能：必须放行分类
        XCTAssertTrue(
            GuardedSkillRouter.shouldClassifyContextArtifactInActiveConversation(
                userQuestion: "展开说说",
                artifactKind: .toolResult,
                artifactSupportsRefresh: true,
                hasForcedContextAct: false,
                hasMatchedSkills: false,
                hasStickySkill: false,
                kvSessionActive: true,
                sessionHasContext: true
            )
        )
        XCTAssertTrue(
            GuardedSkillRouter.shouldClassifyContextArtifactInActiveConversation(
                userQuestion: "为什么",
                artifactKind: .assistantAnswer,
                artifactSupportsRefresh: false,
                hasForcedContextAct: true,
                hasMatchedSkills: false,
                hasStickySkill: false,
                kvSessionActive: true,
                sessionHasContext: true
            )
        )
        XCTAssertTrue(
            GuardedSkillRouter.shouldClassifyContextArtifactInActiveConversation(
                userQuestion: "继续",
                artifactKind: .assistantAnswer,
                artifactSupportsRefresh: false,
                hasForcedContextAct: false,
                hasMatchedSkills: false,
                hasStickySkill: true,
                kvSessionActive: true,
                sessionHasContext: true
            )
        )
    }
}
