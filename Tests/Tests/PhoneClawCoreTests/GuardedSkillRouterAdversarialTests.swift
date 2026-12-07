import XCTest
@testable import PhoneClawCore

final class GuardedSkillRouterAdversarialTests: XCTestCase {

    // MARK: - 已通过基线守卫的典型混合指代与边界标点（必须放行第 4 层与上下文分类）

    func testMixedLanguageHybridReferencesAndPunctuationNeverBypassIntentOrContextProbes() {
        let prompts = [
            "帮我check下schedule",
            "remember this to notes",
            "请继续帮我查下刚刚提到的联系人电话",
            "把上面那段翻译成日文",
            "さっきの内容をメモに保存して？",
            "  帮我check下schedule！！  ",
            "Remember THIS to Notes."
        ]

        for prompt in prompts {
            XCTAssertFalse(
                GuardedSkillRouter.shouldBypassModelIntentProbeForActiveConversation(prompt),
                "混合指代「\(prompt)」严禁跳过第 4 层意图探测"
            )
            XCTAssertTrue(
                GuardedSkillRouter.shouldAttemptModelIntentProbe(
                    userQuestion: prompt,
                    kvSessionActive: true,
                    sessionHasContext: true
                ),
                "混合指代「\(prompt)」在活跃 KV 会话下必须放行进入第 4 层探测"
            )
            XCTAssertTrue(
                GuardedSkillRouter.shouldClassifyContextArtifactInActiveConversation(
                    userQuestion: prompt,
                    artifactKind: .assistantAnswer,
                    artifactSupportsRefresh: false,
                    hasForcedContextAct: false,
                    hasMatchedSkills: false,
                    hasStickySkill: false,
                    kvSessionActive: true,
                    sessionHasContext: true
                ),
                "混合指代「\(prompt)」必须放行上下文操作分类"
            )
        }
    }

    func testActiveFollowUpWithTraditionalChineseAndMixedPunctuationBypassesSafeChitchat() {
        let safeFollowUps = [
            "為什麼？",
            "为什么？！",
            "好，谢谢啦！"
        ]

        for prompt in safeFollowUps {
            XCTAssertTrue(
                GuardedSkillRouter.shouldBypassModelIntentProbeForActiveConversation(prompt),
                "纯礼貌续接「\(prompt)」应安全跳过第 4 层探针以保护 KV 缓存"
            )
        }
    }

    // MARK: - 真实复现缺陷回归测试（待产品源码修复后转绿）

    /// 缺陷 1：containsAsWord 对 ASCII 词使用 \b，在 ICU 正则中汉字被视为词字符，
    /// 导致中英紧邻粘连（如 "check下schedule？"、"translate成日文？"）无法命中词边界而被漏判跳过。
    func testCJKAsciiAdjacencyMustNotEvadeWordBoundaryToolDetection() {
        let adjacentMixedPrompts = [
            "check下schedule？",
            "open一下notes？",
            "translate成日文？",
            "check_schedule?"
        ]

        for prompt in adjacentMixedPrompts {
            XCTAssertTrue(
                GuardedSkillRouter.containsModelIntentToolOrActionCue(prompt),
                "中英粘连工具请求「\(prompt)」必须命中工具线索，不能因 \\b 与汉字粘连漏判"
            )
            XCTAssertFalse(
                GuardedSkillRouter.shouldBypassModelIntentProbeForActiveConversation(prompt),
                "中英粘连工具请求「\(prompt)」严禁在带问号时误跳过第 4 层探针"
            )
            XCTAssertTrue(
                GuardedSkillRouter.shouldAttemptModelIntentProbe(
                    userQuestion: prompt,
                    kvSessionActive: true,
                    sessionHasContext: true
                )
            )
            XCTAssertTrue(
                GuardedSkillRouter.shouldClassifyContextArtifactInActiveConversation(
                    userQuestion: prompt,
                    artifactKind: .assistantAnswer,
                    artifactSupportsRefresh: false,
                    hasForcedContextAct: false,
                    hasMatchedSkills: false,
                    hasStickySkill: false,
                    kvSessionActive: true,
                    sessionHasContext: true
                )
            )
        }
    }

    /// 缺陷 2：缺少日语及繁体中文实体/动作词，导致日语与繁体工具请求在带问号时全部漏判跳过第 4 层。
    func testJapaneseAndTraditionalChineseToolPromptsMustNotBypassIntentProbe() {
        let toolPrompts = [
            "明日の予定を確認して？",
            "今日の天気は？",
            "日本語に翻訳して？",
            "連絡先の電話番号を調べて？",
            "記錄到備忘錄？"
        ]

        for prompt in toolPrompts {
            XCTAssertFalse(
                GuardedSkillRouter.shouldBypassModelIntentProbeForActiveConversation(prompt),
                "日/繁工具请求「\(prompt)」严禁误判为纯知识问句而跳过第 4 层"
            )
            XCTAssertTrue(
                GuardedSkillRouter.shouldAttemptModelIntentProbe(
                    userQuestion: prompt,
                    kvSessionActive: true,
                    sessionHasContext: true
                )
            )
        }
    }

    /// 缺陷 3：英文复数实体/控制动作漏判，且 isPureKnowledgeQuestion 宽泛将所有 ?/？/吗/呢 结尾句归为纯知识问句。
    func testEnglishPluralEntitiesAndImplicitControlQuestionsMustNotBypassIntentProbe() {
        let englishToolQuestions = [
            "any alarms?",
            "show all timers?",
            "turn off the lights?",
            "dim the brightness?",
            "remember to buy milk?",
            "how do you say that in Japanese?"
        ]

        for prompt in englishToolQuestions {
            XCTAssertFalse(
                GuardedSkillRouter.shouldBypassModelIntentProbeForActiveConversation(prompt),
                "英文工具/控制问句「\(prompt)」严禁被宽泛问号规则误跳过第 4 层"
            )
            XCTAssertTrue(
                GuardedSkillRouter.shouldAttemptModelIntentProbe(
                    userQuestion: prompt,
                    kvSessionActive: true,
                    sessionHasContext: true
                )
            )
        }
    }

    /// 缺陷 4：第 2 层已判定为翻译意图（translate），第 4 层与上下文分类守卫却将其视为纯知识问句而跳过。
    func testSecondLayerTranslateIntentMustNotBeBypassedByFourthLayerGuard() {
        let translateQuestions = [
            "日语怎么说？",
            "英文怎么说？"
        ]

        for prompt in translateQuestions {
            let layer2 = GuardedSkillRouter.route(for: prompt, enabledSkillIDs: ["translate"])
            XCTAssertEqual(layer2?.skillID, "translate")
            XCTAssertFalse(
                GuardedSkillRouter.shouldBypassModelIntentProbeForActiveConversation(prompt),
                "第 2 层已识别为翻译技能的「\(prompt)」不得被第 4 层守卫判定为纯百科问句跳过"
            )
        }
    }

    /// 缺陷 5：单字动作动词（存/发/加/写）及高频词误杀纯百科问答与纯鼓励续聊，导致上下文分类触发探针销毁 KV 缓存。
    func testPureEncyclopedicQuestionsAndPoliteEncouragementPreserveKVCache() {
        let pureNonToolPrompts = [
            "写得很好，继续",
            "什么是内存？",
            "什么是缓存？",
            "为什么会发烧？",
            "什么是加速度？",
            "什么是二分查找？",
            "什么是文件系统？",
            "什么是电子邮件？"
        ]

        for prompt in pureNonToolPrompts {
            XCTAssertTrue(
                GuardedSkillRouter.shouldBypassModelIntentProbeForActiveConversation(prompt),
                "纯知识问句/续聊「\(prompt)」不应被单字动词误杀而触发破坏性探针"
            )
            XCTAssertFalse(
                GuardedSkillRouter.shouldClassifyContextArtifactInActiveConversation(
                    userQuestion: prompt,
                    artifactKind: .assistantAnswer,
                    artifactSupportsRefresh: false,
                    hasForcedContextAct: false,
                    hasMatchedSkills: false,
                    hasStickySkill: false,
                    kvSessionActive: true,
                    sessionHasContext: true
                ),
                "普通回答后的纯百科/鼓励「\(prompt)」应跳过上下文分类探针以保护 lightDelta KV"
            )
        }
    }

    // MARK: - 复检新增边角探测：百科短路与词形变体回归缺陷

    /// 缺陷 6：isPureEncyclopedicDefinitionOrExplanationQuery 排在设备实体检查之前过早短路，
    /// 导致包含容器/内容/实时查询语义的 "what is in/on/the..." 与中文"讲讲/介绍一下...里的..."绕过实体检查直接漏判。
    func testEncyclopedicShortCircuitMustNotSwallowContainerContentOrRealtimeQueries() {
        // 真·概念定义提问仍应安全跳过（对比基线）
        let pureConceptDefinitions = [
            "什么是剪贴板？",
            "what is a clipboard?",
            "what is TLS?"
        ]
        for prompt in pureConceptDefinitions {
            XCTAssertTrue(
                GuardedSkillRouter.shouldBypassModelIntentProbeForActiveConversation(prompt),
                "纯概念定义「\(prompt)」应跳过第 4 层探针"
            )
        }

        // 查询容器内部内容、状态或实时信息绝不可被百科前缀/结构短路放行
        let containerOrRealtimeQueries = [
            "what is in the clipboard?",
            "what is on the schedule?",
            "what are the reminders?",
            "what are the alarms?",
            "what's in notes?",
            "what is the exchange rate?",
            "what is the stock price of Apple?",
            "what is the current time?",
            "讲讲备忘录里的内容",
            "介绍一下通讯录里的联系人",
            "科普一下健康步数",
            "为什么闹钟没响？"
        ]

        for prompt in containerOrRealtimeQueries {
            XCTAssertFalse(
                GuardedSkillRouter.shouldBypassModelIntentProbeForActiveConversation(prompt),
                "含容器内容或实时查询意图的「\(prompt)」严禁被百科短路规则误跳过第 4 层"
            )
            XCTAssertTrue(
                GuardedSkillRouter.shouldAttemptModelIntentProbe(
                    userQuestion: prompt,
                    kvSessionActive: true,
                    sessionHasContext: true
                )
            )
        }
    }

    /// 缺陷 7：日语常见口语动词（訳して/リマインド）与英语进行时分词（translating/summarizing）在带问号时漏判跳过。
    func testColloquialJapaneseVerbsAndEnglishParticiplesMustNotBypassIntentProbe() {
        let prompts = [
            "さっきのを英語に訳して？",
            "リマインドして？",
            "translating this?",
            "summarizing that?"
        ]

        for prompt in prompts {
            XCTAssertFalse(
                GuardedSkillRouter.shouldBypassModelIntentProbeForActiveConversation(prompt),
                "高频口语/分词工具问句「\(prompt)」严禁误跳过第 4 层"
            )
            XCTAssertTrue(
                GuardedSkillRouter.shouldAttemptModelIntentProbe(
                    userQuestion: prompt,
                    kvSessionActive: true,
                    sessionHasContext: true
                )
            )
        }
    }

    /// 缺陷 8（对抗审查 P1-2）：以“是什么 / Explain ...”开闭的设备个人状态与实时发布查询
    /// 绝不可被百科定义短路或第 2 层 directAnswerRequest 误拦截。
    func testDevicePersonalStatusAndLatestReleaseQuestionsNeverBypassOrDirectAnswer() {
        let mustProbePrompts = [
            "剪贴板内容是什么",
            "本周步数是什么情况",
            "Explain latest OpenAI release",
            "王总的电话是什么",
            "クリップボードの内容は何ですか？",
            "今週の歩数は何歩ですか？"
        ]

        for prompt in mustProbePrompts {
            XCTAssertFalse(
                GuardedSkillRouter.shouldBypassModelIntentProbeForActiveConversation(prompt),
                "设备/个人/实时问句「\(prompt)」严禁命中静态百科短路"
            )
            XCTAssertTrue(
                GuardedSkillRouter.shouldAttemptModelIntentProbe(
                    userQuestion: prompt,
                    kvSessionActive: true,
                    sessionHasContext: true
                )
            )
            let tier2Decision = GuardedSkillRouter.route(
                for: prompt,
                enabledSkillIDs: ["clipboard", "health", "web-search", "contacts", "calendar", "reminders", "translate"]
            )
            XCTAssertNotEqual(
                tier2Decision?.action,
                .answerDirectly,
                "设备/个人/实时问句「\(prompt)」严禁被第 2 层误判为 answerDirectly"
            )
        }

        // 对照：物理概念 "electric current" 等纯知识解释仍应安全跳过探针保护 KV
        XCTAssertTrue(GuardedSkillRouter.shouldBypassModelIntentProbeForActiveConversation("Explain electric current"))
    }

    // MARK: - 二次对抗复审回归（P1-10）：中英粘连批量破坏词边界与高优先路由词条校准

    func testSecondReviewAdversarialRoutingAndBulkDestructiveBoundaries() {
        // 1. 批量破坏意图识别：拦截中英粘连与下划线粘连，绝不误伤含子串的普通英文词
        let bulkPrompts = [
            "把all联系人干掉",
            "把both提醒删掉",
            "把every日程清掉",
            "delete_all reminders",
            "清空联系人",
            "連絡先をすべて削除して"
        ]
        for prompt in bulkPrompts {
            XCTAssertTrue(
                DestructiveIntentGuard.looksLikeBulkDestructiveIntent(prompt),
                "批量破坏请求「\(prompt)」必须被识别为批量高危意图"
            )
        }

        let singleTargetPrompts = [
            "Delete Sally from contacts",
            "delete call reminder",
            "remove bother note",
            "删掉张三的电话"
        ]
        for prompt in singleTargetPrompts {
            XCTAssertFalse(
                DestructiveIntentGuard.looksLikeBulkDestructiveIntent(prompt),
                "单目标请求「\(prompt)」严禁被英文子串误判为批量意图"
            )
        }

        let allSkills: Set<String> = [
            "notes", "voice-memos", "web-search", "web-browse",
            "translate", "health", "calendar", "reminders", "clipboard", "contacts"
        ]

        // 2. 设备个人容器与实时行情问句绝不能被第 2 层误判为 answerDirectly，也不能被第 4 层百科短路跳过
        let mustNotBypassOrDirectAnswer = [
            "备忘录内容是什么",
            "录音内容是什么",
            "目前油价是什么",
            "目前金价是什么",
            "解释一下 github.com 首页写了什么",
            "为什么备忘录没有保存会议内容？",
            "为什么提醒事项需要权限？",
            "为什么日程表会消失？",
            "为什么联系人会重复？"
        ]
        for prompt in mustNotBypassOrDirectAnswer {
            XCTAssertFalse(
                GuardedSkillRouter.shouldBypassModelIntentProbeForActiveConversation(prompt),
                "「\(prompt)」严禁被第 4 层误判为纯百科问句跳过"
            )
            let decision = GuardedSkillRouter.route(for: prompt, enabledSkillIDs: allSkills)
            XCTAssertNotEqual(
                decision?.action,
                .answerDirectly,
                "「\(prompt)」严禁被第 2 层误判为直接回答"
            )
        }
        // 裸域名问句不得在第 2 层被误判为 answerDirectly（返回 nil 交由第 3/4 层路由至网页浏览技能），且第 3/4 层必须放行
        XCTAssertNil(
            GuardedSkillRouter.route(for: "解释一下 github.com 首页写了什么", enabledSkillIDs: allSkills)
        )
        XCTAssertTrue(
            GuardedSkillRouter.shouldAttemptFoundationSkillRoute(
                for: "解释一下 github.com 首页写了什么",
                hasEnabledCandidates: true,
                isSystemModelAvailable: true
            )
        )

        // 3. 繁中日常反问、泛指生物科普与历史历法专有名词对比应保护 KV 缓存或直接回答，严禁误拉工具探针
        XCTAssertNotEqual(
            GuardedSkillRouter.route(for: "這件事該怎麼說呢？", enabledSkillIDs: allSkills)?.skillID,
            "translate",
            "繁中日常口语反问严禁误拉翻译技能"
        )
        XCTAssertTrue(
            GuardedSkillRouter.shouldBypassModelIntentProbeForActiveConversation("为什么人需要睡眠？"),
            "泛指生物学科普问句应跳过第 4 层意图探针保护 KV 缓存"
        )
        XCTAssertTrue(
            GuardedSkillRouter.shouldBypassModelIntentProbeForActiveConversation(
                "What is the difference between Julian calendar and Gregorian calendar?"
            ),
            "儒略历与公历历史概念对比严禁误触发个人日历探针"
        )
        XCTAssertEqual(
            GuardedSkillRouter.route(
                for: "What is the difference between Julian calendar and Gregorian calendar?",
                enabledSkillIDs: allSkills
            )?.action,
            .answerDirectly,
            "儒略历与公历历史概念对比在第 2 层亦不得误路由至个人日历技能"
        )
    }

    func testCompoundScienceSearchIsNotShortCircuitedAndSlashTechTermsPreserveKV() {
        let allSkills: Set<String> = [
            "calendar", "reminders", "contacts", "clipboard",
            "translate", "health", "web-search", "web-fetch"
        ]

        // 1. P1-7: 以泛指生物科普开头但后接联网搜索/动作请求的复合指令，严禁被第 2 层提前短路为 .answerDirectly 或跳过意图探针
        let compoundPrompts = [
            "为什么人需要睡眠？请搜索相关论文",
            "人为什么需要运动，帮我查一下最新指南",
            "Why do humans need sleep? Please search recent papers"
        ]
        for prompt in compoundPrompts {
            XCTAssertNotEqual(
                GuardedSkillRouter.route(for: prompt, enabledSkillIDs: allSkills)?.action,
                .answerDirectly,
                "复合动作指令严禁被生物科普前缀提前短路为直答: \(prompt)"
            )
            XCTAssertFalse(
                GuardedSkillRouter.shouldBypassModelIntentProbeForActiveConversation(prompt),
                "复合动作指令在活跃会话中严禁跳过意图探针: \(prompt)"
            )
        }

        // 正向保持：纯单句生物科普仍走直答并跳过探针保护 KV
        XCTAssertEqual(
            GuardedSkillRouter.route(for: "为什么人需要睡眠？", enabledSkillIDs: allSkills)?.action,
            .answerDirectly
        )
        XCTAssertTrue(GuardedSkillRouter.shouldBypassModelIntentProbeForActiveConversation("Why do humans need sleep?"))

        // 2. P2-1: 带斜杠的纯技术术语（TCP/IP、HTTP/2、CI/CD、I/O、C/C++、C#/Java）严禁被误判为本地文件路径而击穿活跃会话 KV 缓存
        let slashTechPrompts = [
            "解释一下 TCP/IP 和 HTTP/2 的区别",
            "什么是 CI/CD 与异步 I/O 模型？",
            "介绍一下 C/C++ 的内存管理",
            "解释一下 C#/Java 与 F#/OCaml 的异步模型区别"
        ]
        for techPrompt in slashTechPrompts {
            XCTAssertTrue(
                GuardedSkillRouter.shouldBypassModelIntentProbeForActiveConversation(techPrompt),
                "含斜杠的纯技术概念问句应保护活跃会话 KV 缓存: \(techPrompt)"
            )
        }

        // 真实 Unix 路径引用仍不跳过意图探针
        XCTAssertFalse(GuardedSkillRouter.shouldBypassModelIntentProbeForActiveConversation("查看 /etc/hosts 内容"))
        XCTAssertFalse(GuardedSkillRouter.shouldBypassModelIntentProbeForActiveConversation("打开 ~/Desktop 目录"))
    }
}
