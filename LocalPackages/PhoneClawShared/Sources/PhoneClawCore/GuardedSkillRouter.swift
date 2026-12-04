import Foundation

public struct GuardedSkillRouteDecision: Equatable, Sendable {
    public enum Action: String, Equatable, Sendable {
        case answerDirectly
        case useSkill
    }

    public let action: Action
    public let skillID: String?
    public let reason: String

    public init(action: Action, skillID: String?, reason: String) {
        self.action = action
        self.skillID = skillID
        self.reason = reason
    }
}

public enum GuardedSkillRouter {
    public static func route(
        for userQuestion: String,
        enabledSkillIDs: Set<String>,
        canonicalSkillID: (String) -> String = { $0 }
    ) -> GuardedSkillRouteDecision? {
        let normalized = userQuestion
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }

        if directAnswerRequest(normalized) {
            return GuardedSkillRouteDecision(
                action: .answerDirectly,
                skillID: nil,
                reason: "direct_answer"
            )
        }

        let contactsSkillID = canonicalSkillID("contacts")
        if let reason = contactsRouteReason(for: normalized),
           enabledSkillIDs.contains(contactsSkillID) {
            return GuardedSkillRouteDecision(
                action: .useSkill,
                skillID: contactsSkillID,
                reason: reason
            )
        }

        let calendarSkillID = canonicalSkillID("calendar")
        if let reason = calendarRouteReason(for: normalized),
           enabledSkillIDs.contains(calendarSkillID) {
            return GuardedSkillRouteDecision(
                action: .useSkill,
                skillID: calendarSkillID,
                reason: reason
            )
        }

        let remindersSkillID = canonicalSkillID("reminders")
        if reminderRequest(normalized),
           enabledSkillIDs.contains(remindersSkillID) {
            return GuardedSkillRouteDecision(
                action: .useSkill,
                skillID: remindersSkillID,
                reason: "reminder_intent"
            )
        }

        let translateSkillID = canonicalSkillID("translate")
        if translateRequest(normalized),
           enabledSkillIDs.contains(translateSkillID) {
            return GuardedSkillRouteDecision(
                action: .useSkill,
                skillID: translateSkillID,
                reason: "translate_intent"
            )
        }

        return nil
    }

    /// 第 3 层 Apple Foundation Models 前置轻量筛选：
    /// 只要存在启用中的候选技能且系统模型可用，仅排除空白或极短确认/礼貌闲聊续接即可进入，
    /// 彻底解除旧逻辑“必须字面包含技能描述/示例/触发词”的前置悖论。
    public static func shouldAttemptFoundationSkillRoute(
        for userQuestion: String,
        hasEnabledCandidates: Bool,
        isSystemModelAvailable: Bool
    ) -> Bool {
        guard hasEnabledCandidates, isSystemModelAvailable else {
            return false
        }
        let normalized = userQuestion
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return false }

        if containsModelIntentToolOrActionCue(normalized) {
            return true
        }
        return !isMinimalChitchatOrAcknowledgment(normalized)
    }

    /// 第 4 层活跃 KV 会话意图探针跳过守卫（仅在 `kvSessionActive && sessionHasContext` 为真时调用）：
    /// 双防线策略：
    /// 1) 严密工具线索排除：凡命中设备/系统实体词、动作动词、时间词、URL/外链或混合隐式意图，必须放行（返回 false）；
    /// 2) 白名单覆盖：仅在零工具线索前提下，允许短续接/礼貌应答/纯阐释追问及纯百科/知识问句跳过第 4 层探针，
    ///    防止探针触发 `"<|turn>system\n"` 及 `resetKVSession()` 破坏普通多轮对话 `lightDelta` KV 缓存。
    public static func shouldBypassModelIntentProbeForActiveConversation(_ text: String) -> Bool {
        let normalized = text
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return false }

        if containsModelIntentToolOrActionCue(normalized) {
            return false
        }

        if isLightweightFollowUpOrPoliteReply(normalized) {
            return true
        }

        return isPureKnowledgeQuestion(normalized)
    }

    /// 活跃会话下第 4 层模型意图探测的总闸门：
    /// 当 KV 会话活跃且已有上下文时，对纯续聊与纯知识问句跳过探针；无活跃 KV 上下文时正常放行。
    public static func shouldAttemptModelIntentProbe(
        userQuestion: String,
        kvSessionActive: Bool,
        sessionHasContext: Bool
    ) -> Bool {
        guard kvSessionActive && sessionHasContext else {
            return true
        }
        return !shouldBypassModelIntentProbeForActiveConversation(userQuestion)
    }

    /// 隔离探针结束后是否需要重置 KV 会话：仅与主会话共享 KV 的后端才需要重置。
    public static func shouldResetKVAfterIsolatedProbe(probeSharesPrimaryKVSession: Bool) -> Bool {
        probeSharesPrimaryKVSession
    }

    /// 上下文操作分类探针守卫：
    /// 仅当上轮产物不是普通文本闲聊（例如工具结果/生成内容/图片回答）、存在强制动作/匹配技能/粘性技能，
    /// 或不满足活跃会话安全跳过条件时才执行 `DialogueAct` 探针，防止普通多轮对话误毁 `lightDelta` KV 缓存。
    public static func shouldClassifyContextArtifactInActiveConversation(
        userQuestion: String,
        artifactKind: RecentContextArtifactKind,
        artifactSupportsRefresh: Bool,
        hasForcedContextAct: Bool,
        hasMatchedSkills: Bool,
        hasStickySkill: Bool,
        kvSessionActive: Bool,
        sessionHasContext: Bool
    ) -> Bool {
        if hasForcedContextAct
            || hasMatchedSkills
            || hasStickySkill
            || artifactSupportsRefresh
            || artifactKind != .assistantAnswer {
            return true
        }
        guard kvSessionActive && sessionHasContext else {
            return true
        }
        return !shouldBypassModelIntentProbeForActiveConversation(userQuestion)
    }

    /// 供活跃会话判断是否包含任何工具、实体、动作、时间或混合指代线索。
    public static func containsModelIntentToolOrActionCue(_ text: String) -> Bool {
        let normalized = text
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return false }

        // 1. URL / 外链 / 邮箱 / 域名线索
        if normalized.contains("http://")
            || normalized.contains("https://")
            || normalized.contains("www.")
            || normalized.contains("://")
            || normalized.contains("@") {
            return true
        }
        let urlPatterns = [
            #"(?i)\b[a-z0-9-]+\.(com|cn|org|net|io|dev|ai|edu|gov|me|app)\b"#,
            #"(?:~\/|\/[a-z0-9._-]+)"#
        ]
        if matchesAnyRegex(normalized, patterns: urlPatterns) {
            return true
        }

        // 2. 混合指代与隐式工具意图短语
        if containsAny(normalized, [
            "顺便", "顺带", "帮我", "替我", "给我",
            "把刚才", "把上面", "把这段", "把那段", "把这句", "把那句", "把结果",
            "记到", "记在", "存到", "加到", "发到", "发给",
            "保存到", "复制到", "贴到", "导出到",
            "help me", "please check", "remind me", "save this", "copy that", "send to", "by the way"
        ]) {
            return true
        }

        // 3. 设备与系统实体词
        if containsAny(normalized, [
            "日程", "日历", "行程", "会议", "开会", "约会",
            "提醒", "待办", "闹钟", "倒计时", "事项",
            "联系人", "通讯录", "电话", "手机", "号码", "联系方式", "邮箱", "邮件", "短信", "微信",
            "健康", "步数", "心率", "睡眠", "卡路里", "体重", "血压", "血氧", "运动", "锻炼",
            "剪贴板", "粘贴板", "剪切板",
            "备忘录", "笔记", "便签", "日记",
            "天气", "新闻", "热搜", "股价", "汇率", "实时", "最新", "网页", "网站", "链接", "网址",
            "文件", "相册", "照片", "录音", "音乐", "定位", "导航", "蓝牙", "亮度", "音量",
            "calendar", "schedule", "event", "meeting", "appointment",
            "reminder", "reminders", "todo", "alarm", "timer",
            "contact", "contacts", "phone", "mobile", "email", "mail", "message",
            "health", "steps", "heart rate", "sleep", "workout",
            "clipboard", "pasteboard", "note", "notes",
            "weather", "news", "web", "url", "link", "website",
            "file", "photo", "bluetooth", "wifi"
        ]) {
            return true
        }

        // 4. 明确多字动作与内容变换动词
        if containsAny(normalized, [
            "查看", "查询", "查一查", "查一下", "查查", "查下",
            "搜索", "搜一下", "搜一搜", "搜搜", "查找", "找一下", "找找",
            "新建", "创建", "添加", "加入", "加上",
            "删除", "删掉", "删了", "移除", "清空",
            "修改", "更改", "改成", "改为", "改一下",
            "记录", "记下", "记住", "记一下",
            "保存", "存下", "存下来", "存一下", "储存",
            "写入", "写一", "写个", "写封", "写段", "写篇",
            "发送", "发一", "发个", "发条",
            "翻译", "译成", "翻成", "译为", "中译英", "英译中",
            "总结", "摘要", "概括", "归纳", "提炼",
            "改写", "润色", "扩写", "缩写", "校对",
            "打开", "复制", "拷贝", "粘贴", "设置", "安排", "预约", "预订",
            "取消", "导出", "分享", "播放", "拨打", "呼叫", "整理", "抓取", "检索", "联网", "上网", "联系",
            "translate", "translation", "summarize", "summary", "search", "lookup",
            "find", "check", "open", "copy", "paste", "create", "add", "delete",
            "remove", "edit", "save", "send", "call", "remind", "book"
        ]) {
            return true
        }

        // 5. 时间词与正则时间表达（避免孤立的 "点" / "周" 误杀 "讲详细点" / "周期"）
        if containsAny(normalized, [
            "今天", "明天", "后天", "大后天", "昨天", "前天",
            "今晚", "明早", "今早", "上午", "下午", "中午", "晚上", "凌晨", "早上",
            "几点", "几号", "几月", "周几", "星期几", "礼拜几",
            "本周", "这周", "下周", "上周", "本月", "下个月", "上个月",
            "待会", "一会儿", "稍后",
            "today", "tomorrow", "yesterday", "tonight", "next week", "this week", "what time"
        ]) {
            return true
        }
        let timePatterns = [
            #"(?<!\d)([01]?\d|2[0-3])[:：][0-5]\d(?!\d)"#,
            #"(?<!\d)\d{1,2}\s*(am|pm)(?![a-z])"#,
            #"(?:\d|[一二三四五六七八九十两几])\s*点(?:\s*(?:半|整|一刻|三刻|\d{1,2}\s*分))?"#,
            #"周[一二三四五六日天末]|星期[一二三四五六日天]|礼拜[一二三四五六日天]"#,
            #"(?<!\d)\d{1,2}\s*月\s*\d{1,2}\s*(号|日)?"#,
            #"\d+\s*(分钟|小时|天)后"#
        ]
        if matchesAnyRegex(normalized, patterns: timePatterns) {
            return true
        }

        // 6. 单字动作指令兜底（排除明确纯百科复词后，命中单字动作一律放行）
        let scrubbedForSingleChar = strippingBenignKnowledgeCompounds(from: normalized)
        let singleCharActionVerbs = ["查", "看", "搜", "找", "建", "加", "删", "改", "记", "存", "写", "发"]
        if singleCharActionVerbs.contains(where: { scrubbedForSingleChar.contains($0) }) {
            return true
        }

        return false
    }

    private static func strippingBenignKnowledgeCompounds(from text: String) -> String {
        let benignCompounds = [
            "发展", "发现", "发生", "发明", "发达", "引发", "触发", "激发", "自发", "蒸发", "爆发",
            "存在", "生存", "共存", "寄存",
            "更加", "参加", "增加", "附加", "叠加", "施加",
            "记忆", "忘记",
            "看作", "看待", "看法", "看似", "来看", "看来",
            "建筑", "封建", "建议",
            "调查", "审查",
            "改变", "改善", "改进", "改革", "改观",
            "书写", "描写"
        ]
        var result = text
        for word in benignCompounds {
            result = result.replacingOccurrences(of: word, with: " ")
        }
        return result
    }

    private static func isMinimalChitchatOrAcknowledgment(_ normalized: String) -> Bool {
        let stripped = strippingTrailingPunctuation(normalized)
        guard !stripped.isEmpty, stripped.count <= 16 else { return false }

        let exactPhrases: Set<String> = [
            "继续", "继续说", "继续说下去", "继续讲", "往下说", "接着说",
            "展开", "展开说说", "展开讲讲", "详细说说", "举个例子", "举例", "为什么", "为啥",
            "谢谢", "多谢", "感谢", "好的", "好", "好吧", "行", "可以",
            "明白", "明白了", "懂了", "知道了", "收到", "了解", "嗯", "哦", "哈哈",
            "不错", "太棒了", "厉害", "还有吗", "然后呢",
            "ok", "okay", "thanks", "thank you", "got it", "i see", "continue", "go on", "why", "more"
        ]
        return exactPhrases.contains(stripped)
    }

    private static func isLightweightFollowUpOrPoliteReply(_ normalized: String) -> Bool {
        let stripped = strippingTrailingPunctuation(normalized)
        guard !stripped.isEmpty, stripped.count <= 28 else { return false }

        if isMinimalChitchatOrAcknowledgment(normalized) {
            return true
        }

        let followUpPhrases = [
            "继续", "继续说", "继续讲", "往下说", "往下讲", "接着说", "接着讲",
            "展开", "展开说", "展开讲", "详细说", "详细讲", "细说", "多说一点", "多讲一点",
            "再说说", "再讲讲", "换个说法", "通俗点", "通俗一点", "简单说",
            "还有吗", "还有呢", "然后呢", "后来呢", "接下来呢",
            "举个例子", "举几个例子", "给个例子", "打个比方",
            "什么意思", "啥意思", "没听懂", "没懂", "不太懂",
            "再解释一下", "解释一下", "能解释下吗", "怎么理解", "为什么", "为啥",
            "是吗", "真的吗", "对吗", "原来如此", "谢谢", "感谢", "多谢",
            "go on", "continue", "elaborate", "tell me more", "for example",
            "what do you mean", "thank you", "thanks", "got it", "makes sense"
        ]
        return followUpPhrases.contains { phrase in
            containsAsWord(phrase, in: stripped)
        }
    }

    private static func isPureKnowledgeQuestion(_ normalized: String) -> Bool {
        // 避免包含第一人称私有状态隐式询问跳过路由
        if containsAny(normalized, ["my", "我的", "我这周", "我上周", "我今天", "我明天", "我昨天"]) {
            return false
        }

        let hasKnowledgeCue = containsAny(normalized, [
            "什么是", "是什么", "是谁", "为什么", "为何", "为啥",
            "怎么", "如何", "原理", "定义", "区别", "优缺点", "意义", "作用",
            "历史", "背景", "起源", "概念", "介绍一下", "解释一下", "讲讲", "科普",
            "意思", "属于", "有哪些", "有多少", "哪年", "哪国", "哪里",
            "what is", "what are", "who is", "why is", "why do", "why does",
            "how does", "how do", "how is", "explain", "define", "difference between", "history of"
        ])
        if hasKnowledgeCue {
            return true
        }

        return normalized.hasSuffix("?")
            || normalized.hasSuffix("？")
            || normalized.hasSuffix("吗")
            || normalized.hasSuffix("呢")
    }

    private static func strippingTrailingPunctuation(_ text: String) -> String {
        let punctuation = CharacterSet.whitespacesAndNewlines
            .union(.punctuationCharacters)
            .union(.symbols)
        return text.trimmingCharacters(in: punctuation)
    }

    private static func matchesAnyRegex(_ text: String, patterns: [String]) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return patterns.contains { pattern in
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                return false
            }
            return regex.firstMatch(in: text, options: [], range: range) != nil
        }
    }

    private static func directAnswerRequest(_ text: String) -> Bool {
        guard containsAny(text, [
            "解释", "介绍", "什么是", "是什么", "为什么", "原理", "定义",
            "explain", "what is", "why"
        ]) else {
            return false
        }

        return !translateRequest(text)
            && !containsAny(text, [
                "安排", "创建", "添加", "新建", "预约", "约会", "日程", "提醒",
                "待办", "schedule", "book", "remind"
            ])
    }

    private static func contactsRouteReason(for text: String) -> String? {
        let hasContactField = containsAny(text, [
            "电话", "手机号", "手机", "号码", "联系方式", "邮箱", "邮件",
            "phone", "mobile", "email"
        ])
        let hasContactContainer = containsAny(text, [
            "联系人", "通讯录", "contact", "contacts"
        ])
        let hasLookupVerb = containsAny(text, [
            "查", "找", "看", "多少", "告诉", "lookup", "find", "show"
        ])
        let hasDeleteVerb = containsAny(text, [
            "删除", "删掉", "删了", "移除", "delete", "remove"
        ])
        let hasSaveVerb = containsAny(text, [
            "保存", "存", "添加", "加到", "新建", "更新", "改", "save", "add", "update"
        ])
        let hasStrongPerson = hasPersonReference(text, allowEnglishName: false)
        let hasContactFieldPerson = hasPersonReference(text, allowEnglishName: true)

        if hasContactContainer && (hasLookupVerb || hasDeleteVerb || hasSaveVerb || hasContactField) {
            return "contacts_container_intent"
        }
        if hasContactField && (hasContactFieldPerson || hasLookupVerb) {
            return "contacts_field_entity_intent"
        }
        if hasDeleteVerb && hasStrongPerson {
            return "contacts_delete_entity_intent"
        }
        if hasSaveVerb && (hasContactField || hasStrongPerson) {
            return "contacts_write_entity_intent"
        }
        return nil
    }

    private static func calendarRouteReason(for text: String) -> String? {
        let hasTime = hasDateOrTimeSignal(text)
        let hasScheduleVerb = containsAny(text, [
            "安排", "创建", "添加", "新建", "定个", "定一下", "约一下", "预约",
            "schedule", "book", "set up"
        ])
        let hasCalendarQuery = containsAny(text, [
            "日程", "行程", "空闲", "忙不忙", "有没有空", "calendar"
        ])
        let hasMeetingNoun = containsAny(text, [
            "会议", "开会", "约会", "碰面", "碰头", "会面", "评审会", "同步会",
            "例会", "周会", "晨会", "meeting"
        ])
        let hasPeopleMeetingHint = containsAny(text, ["见", "聊", "面谈", "碰一下"])

        if hasCalendarQuery {
            return "calendar_query"
        }
        if hasMeetingNoun && (hasTime || hasScheduleVerb) {
            return hasTime ? "calendar_intent_time" : "calendar_intent"
        }
        if hasScheduleVerb && hasTime && hasPeopleMeetingHint {
            return "calendar_schedule_time"
        }
        return nil
    }

    private static func reminderRequest(_ text: String) -> Bool {
        containsAny(text, [
            "提醒", "待办", "记得", "提示", "叫我", "喊我", "remind me"
        ]) && hasDateOrTimeSignal(text)
    }

    private static func translateRequest(_ text: String) -> Bool {
        containsAny(text, [
            "翻译", "译成", "翻成", "译为", "中译英", "英译中",
            "translate", "translation", "用英语", "用英文", "用日语", "用韩语",
            "用法语", "用德语", "用西语", "英文怎么说", "英语怎么说", "日语怎么说"
        ])
    }

    private static func hasDateOrTimeSignal(_ text: String) -> Bool {
        if containsAny(text, [
            "今天", "明天", "后天", "大后天", "今晚", "明早", "上午", "下午",
            "中午", "晚上", "凌晨", "早上", "点", "半", "刻", "周", "星期",
            "礼拜", "月", "号", "日", "today", "tomorrow", "tonight",
            "morning", "afternoon", "evening", "am", "pm"
        ]) {
            return true
        }

        let patterns = [
            #"(?<!\d)([01]?\d|2[0-3])[:：][0-5]\d(?!\d)"#,
            #"(?<!\d)\d{1,2}\s*(am|pm)(?![a-z])"#,
            #"(?<!\d)\d{1,2}\s*月\s*\d{1,2}\s*(号|日)?"#
        ]
        let range = NSRange(text.startIndex..., in: text)
        return patterns.contains { pattern in
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                return false
            }
            return regex.firstMatch(in: text, options: [], range: range) != nil
        }
    }

    private static func hasPersonReference(_ text: String, allowEnglishName: Bool) -> Bool {
        var patterns = [
            #"[\p{Han}a-z0-9·._'-]{1,24}(总|医生|老师|经理|先生|女士|同事|老板|哥|姐|叔|姨|妈|爸)"#
        ]
        if allowEnglishName {
            patterns.append(#"\b[a-z][a-z0-9._'-]{1,30}(\s+[a-z][a-z0-9._'-]{1,30})?\b"#)
        }
        let range = NSRange(text.startIndex..., in: text)
        return patterns.contains { pattern in
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                return false
            }
            return regex.firstMatch(in: text, options: [], range: range) != nil
        }
    }

    private static func containsAny(_ text: String, _ needles: [String]) -> Bool {
        needles.contains { needle in
            containsAsWord(needle.lowercased(), in: text)
        }
    }

    private static func containsAsWord(_ trigger: String, in text: String) -> Bool {
        let isAsciiWord = !trigger.isEmpty && trigger.unicodeScalars.allSatisfy { scalar in
            (scalar.value < 128) && (
                CharacterSet.alphanumerics.contains(scalar) ||
                scalar == "-" || scalar == "_"
            )
        }
        guard isAsciiWord else {
            return text.contains(trigger)
        }
        let pattern = "\\b\(NSRegularExpression.escapedPattern(for: trigger))\\b"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return text.contains(trigger)
        }
        let range = NSRange(text.startIndex..., in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }
}
