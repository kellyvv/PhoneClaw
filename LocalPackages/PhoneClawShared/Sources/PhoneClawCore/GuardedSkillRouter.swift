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

        // 1. URL / 外链 / 邮箱 / 域名线索（边界与 ASCII 字母数字隔离，兼容中文紧邻如 "打开github.com"）
        if containsURLOrDomainReference(normalized)
            || normalized.contains("@") {
            return true
        }

        // 2. 第 2 层规则路由可直接判定的技能意图（确保第 2 层与第 4 层守卫绝不自相矛盾）
        if contactsRouteReason(for: normalized) != nil
            || calendarRouteReason(for: normalized) != nil
            || reminderRequest(normalized)
            || translateRequest(normalized) {
            return true
        }

        // 3. 混合指代与隐式工具意图短语
        if containsAny(normalized, [
            "顺便", "顺带", "帮我", "替我", "给我", "幫我", "替我", "給我", "順便", "順帶",
            "把刚才", "把上面", "把这段", "把那段", "把这句", "把那句", "把结果",
            "把剛才", "把這段", "把這句", "把結果",
            "记到", "记在", "存到", "加到", "发到", "发给",
            "記到", "記在", "存到", "加到", "發到", "發給",
            "保存到", "复制到", "贴到", "导出到",
            "儲存到", "複製到", "貼到", "匯出到",
            "help me", "please check", "remind me", "remind me to", "remember to",
            "save this", "copy that", "send to", "by the way",
            "how do you say", "how to say"
        ]) {
            return true
        }

        // 4. 优先放行携带明确设备实体词、个人状态词或时间/实时动态信号词的查询，
        //    防止 "剪贴板内容是什么"、"本周步数是什么情况"、"Explain latest OpenAI release" 被下方静态百科短路绕过
        if containsPriorityDevicePersonalOrRealtimeCue(normalized) {
            return true
        }

        // 5. 明确的纯百科定义/原理解释问句（排除私有/时间/实时/命令动词后直接认定无工具线索，避免泛化名词或单字误杀）
        if isPureEncyclopedicDefinitionOrExplanationQuery(normalized) {
            return false
        }

        // 6. 设备与系统实体词（含简中、繁中、日文与英文单复数、实时状态词）
        if containsAny(normalized, [
            "日程", "日历", "行程", "会议", "开会", "约会", "行事曆", "會議", "約會",
            "提醒", "待办", "闹钟", "倒计时", "事项", "待辦", "鬧鐘", "計時器", "倒數計時", "事項",
            "联系人", "通讯录", "电话", "手机", "号码", "联系方式", "邮箱", "邮件", "短信", "微信",
            "聯絡人", "通訊錄", "電話", "手機", "號碼", "聯繫方式", "郵箱", "郵件", "簡訊",
            "健康", "步数", "心率", "睡眠", "卡路里", "体重", "血压", "血氧", "运动", "锻炼",
            "步數", "體重", "血壓", "運動", "鍛煉",
            "剪贴板", "粘贴板", "剪切板", "剪貼簿", "貼上板",
            "备忘录", "笔记", "便签", "日记", "備忘錄", "筆記", "便條", "日記",
            "天气", "新闻", "热搜", "股价", "汇率", "实时", "最新", "当前时间", "现在时间", "网页", "网站", "链接", "网址",
            "天氣", "新聞", "熱搜", "股價", "匯率", "即時", "當前時間", "現在時間", "網頁", "網站", "連結", "網址",
            "文件", "相册", "照片", "录音", "音乐", "定位", "导航", "蓝牙", "亮度", "音量",
            "檔案", "相簿", "錄音", "音樂", "導航", "藍牙",
            // 日文实体词
            "予定", "スケジュール", "カレンダー", "リマインダー", "リマインド", "アラーム", "タイマー",
            "連絡先", "電話番号", "電話", "番号", "メール", "メッセージ",
            "歩数", "心拍数", "体重", "クリップボード", "メモ", "ノート",
            "天気", "ニュース", "株価", "為替", "現在時刻", "ウェブ", "リンク", "ファイル", "写真", "アルバム", "録音", "音楽", "明るさ", "音量",
            // 英文实体词（单复数与实时查询）
            "calendar", "schedule", "event", "events", "meeting", "meetings", "appointment", "appointments",
            "reminder", "reminders", "todo", "todos", "alarm", "alarms", "timer", "timers",
            "contact", "contacts", "phone", "phones", "mobile", "email", "emails", "mail", "message", "messages",
            "health", "steps", "heart rate", "sleep", "workout",
            "clipboard", "pasteboard", "note", "notes",
            "weather", "news", "exchange rate", "exchange rates", "stock price", "stock prices", "current time", "current date", "timezone", "time zone",
            "web", "url", "link", "links", "website",
            "file", "files", "photo", "photos", "bluetooth", "wifi", "light", "lights", "brightness", "volume"
        ]) {
            return true
        }

        // 7. 明确多字动作、控制指令与内容变换动词（含简中、繁中、日文口语及英文词形变体）
        if containsAny(normalized, [
            "查看", "查询", "查一查", "查一下", "查查", "查下", "查詢", "檢視",
            "搜索", "搜一下", "搜一搜", "搜搜", "查找", "找一下", "找找", "搜尋", "尋找",
            "新建", "创建", "添加", "加入", "加上", "新增", "建立",
            "删除", "删掉", "删了", "移除", "清空", "刪除", "刪掉", "刪了",
            "修改", "更改", "改成", "改为", "改一下", "改為",
            "记录", "记下", "记住", "记一下", "記錄", "記下", "記住", "記一下",
            "保存", "存下", "存下来", "存一下", "储存", "儲存", "存下來",
            "写入", "写一", "写个", "写封", "写段", "写篇", "寫入", "寫個", "寫封", "寫段", "寫篇",
            "发送", "发一", "发个", "发条", "傳送", "發送", "發個", "發條",
            "翻译", "译成", "翻成", "译为", "中译英", "英译中", "翻譯", "譯成", "翻成", "譯為",
            "总结", "摘要", "概括", "归纳", "提炼", "總結", "歸納", "提煉",
            "改写", "润色", "扩写", "缩写", "校对", "改寫", "潤飾", "擴寫", "縮寫", "校對",
            "打开", "打开一下", "开启", "关闭", "调暗", "调亮",
            "打開", "開啟", "關閉", "調暗", "調亮",
            "复制", "拷贝", "粘贴", "设置", "安排", "预约", "预订",
            "複製", "拷貝", "貼上", "設定", "預約", "預訂",
            "取消", "导出", "分享", "播放", "拨打", "呼叫", "整理", "抓取", "检索", "联网", "上网", "联系",
            "匯出", "撥打", "檢索", "聯網", "聯繫",
            // 日文动作词与常见口语词形（避免纳入纯续聊常用的 "教えて"）
            "確認", "調べ", "検索", "翻訳", "訳して", "訳す", "訳せる", "訳せ", "リマインド", "要約", "まとめ", "記録", "追加", "作成", "削除", "編集", "変更", "送信", "開く", "開い", "コピー", "ペースト", "設定", "予約", "キャンセル", "再生", "発信",
            // 英文动作、控制短语与进行时/常见分词变形
            "translate", "translating", "translated", "translates", "translation",
            "summarize", "summarizing", "summarized", "summarizes", "summarising", "summary",
            "search", "searching", "lookup", "looking up",
            "find", "finding", "check", "checking", "open", "opening", "close", "closing",
            "copy", "copying", "paste", "pasting", "create", "creating", "add", "adding",
            "delete", "deleting", "remove", "removing", "edit", "editing", "save", "saving",
            "send", "sending", "call", "calling", "remind", "reminding", "book", "booking",
            "schedule", "scheduling",
            "turn on", "turning on", "turn off", "turning off", "switch on", "switch off",
            "dim", "dimming", "brighten", "mute", "unmute", "adjust",
            "show all", "check all", "list all"
        ]) {
            return true
        }

        // 8. 时间词与正则时间表达（避免孤立的 "点" / "周" 误杀 "讲详细点" / "周期"）
        if containsAny(normalized, [
            "今天", "明天", "后天", "大后天", "昨天", "前天",
            "後天", "大後天", "明早", "今早",
            "今晚", "上午", "下午", "中午", "晚上", "凌晨", "早上",
            "几点", "几号", "几月", "周几", "星期几", "礼拜几",
            "幾點", "幾號", "幾月", "週幾", "星期幾", "禮拜幾",
            "本周", "这周", "下周", "上周", "本月", "下个月", "上个月",
            "本週", "這週", "下週", "上週", "下個月", "上個月",
            "待会", "一会儿", "稍后", "待會", "一會兒", "稍後",
            "今日", "明日", "明後日", "昨日", "一昨日", "今夜", "今朝", "午前", "午後", "今週", "来週", "先週", "今月", "来月", "先月", "何時",
            "today", "tomorrow", "yesterday", "tonight", "next week", "this week", "what time"
        ]) {
            return true
        }
        let timePatterns = [
            #"(?<!\d)([01]?\d|2[0-3])[:：][0-5]\d(?!\d)"#,
            #"(?<!\d)\d{1,2}\s*(am|pm)(?![a-z])"#,
            #"(?:\d|[一二三四五六七八九十两几幾])\s*点(?:\s*(?:半|整|一刻|三刻|\d{1,2}\s*分))?"#,
            #"(?:\d|[一二三四五六七八九十两几幾])\s*點(?:\s*(?:半|整|一刻|三刻|\d{1,2}\s*分))?"#,
            #"[周週][一二三四五六日天末]|星期[一二三四五六日天]|礼拜[一二三四五六日天]|禮拜[一二三四五六日天]"#,
            #"(?<!\d)\d{1,2}\s*月\s*\d{1,2}\s*(号|號|日)?"#,
            #"\d+\s*(分钟|分鐘|小时|小時|天)后"#,
            #"\d+\s*(分鐘|小時|天)後"#
        ]
        if matchesAnyRegex(normalized, patterns: timePatterns) {
            return true
        }

        // 9. 单字动作指令兜底（排除明确纯百科复词及评价表达后，命中单字动作一律放行）
        let scrubbedForSingleChar = strippingBenignKnowledgeCompounds(from: normalized)
        let singleCharActionVerbs = ["查", "看", "搜", "找", "建", "加", "删", "刪", "改", "记", "記", "存", "写", "寫", "发", "發"]
        if singleCharActionVerbs.contains(where: { scrubbedForSingleChar.contains($0) }) {
            return true
        }

        return false
    }

    /// 识别形如「什么是剪贴板？」「what is a clipboard?」的纯名词概念定义问句（不含个人、时间、容器内容或实时限定词）。
    private static func isBareConceptNounDefinition(_ normalized: String) -> Bool {
        let stripped = strippingTrailingPunctuation(normalized)
        let instanceQualifiers = [
            "我", "内容", "內容", "里", "裡", "中", "上",
            "今天", "明天", "昨天", "本周", "本週", "这周", "這週", "上周", "下周",
            "最新", "最近", "现在", "現在", "当前", "當前", "实时", "即時",
            "多少", "几", "幾", "情况", "情況",
            "my", "mine", "me", "today", "tomorrow", "yesterday", "this", "last", "next",
            "latest", "recent", "current", "currently", "in ", "on ", "of "
        ]
        if containsAny(stripped, instanceQualifiers) {
            return false
        }
        let zhPrefixes = ["什么是", "什麼是", "什么叫", "什麼叫", "啥是"]
        for prefix in zhPrefixes where stripped.hasPrefix(prefix) {
            let noun = stripped.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
            if !noun.isEmpty && noun.count <= 6 {
                return true
            }
        }
        if matchesAnyRegex(stripped, patterns: [#"^(?:what is|define)\s+an?\s+[a-z][a-z ]{1,24}$"#]) {
            return true
        }
        return false
    }

    private static func containsURLOrDomainReference(_ normalized: String) -> Bool {
        if normalized.contains("http://")
            || normalized.contains("https://")
            || normalized.contains("www.")
            || normalized.contains("://") {
            return true
        }
        let urlPatterns = [
            #"(?i)(?<![a-z0-9])[a-z0-9-]+\.(com|cn|org|net|io|dev|ai|edu|gov|me|app|jp|co)(?![a-z0-9])"#,
            #"(?<![a-zA-Z0-9_+#])(?:~\/|\/[a-z0-9._-]+)"#
        ]
        return matchesAnyRegex(normalized, patterns: urlPatterns)
    }

    private static func strippingHistoricalCalendarCompounds(_ normalized: String) -> String {
        let calendarCompounds = [
            "julian calendar",
            "gregorian calendar",
            "lunar calendar",
            "solar calendar",
            "mayan calendar",
            "chinese calendar",
            "islamic calendar",
            "hebrew calendar",
            "academic calendar",
            "liturgical calendar"
        ]
        var result = normalized
        for compound in calendarCompounds {
            result = result.replacingOccurrences(of: compound, with: " ")
        }
        return result
    }

    private static func isGenericScientificHealthConceptQuery(_ normalized: String) -> Bool {
        let personalOrDeviceInstanceSignals = [
            "我", "咱们", "my", "mine", "me",
            "帮我", "替我", "请帮", "搜索", "搜尋", "查找", "查询", "查詢", "查一下", "查看", "打开", "打開",
            "安排", "创建", "創建", "添加", "新建", "预约", "預約", "删除", "刪除", "保存", "复制", "複製", "粘贴", "貼上", "翻译", "翻譯",
            "论文", "論文", "文献", "文獻",
            "今天", "昨晚", "昨天", "明天", "本周", "本週", "这周", "這週", "上周", "上週", "本月",
            "最近", "最新", "现在", "現在", "当前", "當前", "目前", "实时", "即時",
            "数据", "數據", "记录", "記錄", "情况", "情況", "报告", "報告", "统计", "統計",
            "多少", "几小时", "幾小時", "多久",
            // 严禁把包含本地设备/应用/日程/提醒/通讯录/容器实体词的问句误判为通用生物科普
            "备忘录", "備忘錄", "笔记", "筆記", "便签", "便條", "提醒", "待办", "待辦",
            "日程", "日历", "日曆", "行事曆", "行程", "会议", "會議", "约会", "約會",
            "联系人", "聯絡人", "通讯录", "通訊錄", "电话", "電話", "号码", "號碼", "邮箱", "郵箱", "邮件", "郵件", "短信", "簡訊",
            "剪贴板", "粘贴板", "剪切板", "剪貼簿", "录音", "錄音", "相册", "相簿", "照片", "文件", "檔案", "闹钟", "鬧鐘", "蓝牙", "藍牙",
            "网页", "網頁", "网站", "網站", "链接", "連結", "天气", "天氣", "新闻", "新聞", "股价", "股價", "汇率", "匯率", "油价", "金价",
            "today", "yesterday", "last night", "tonight", "this week", "last week", "this month",
            "recent", "recently", "latest", "current", "currently",
            "data", "log", "record", "records", "stats", "summary", "check", "show", "how many", "how much",
            "search", "lookup", "find", "open", "schedule", "book", "remind", "create", "delete", "save", "copy", "paste", "translate", "paper", "papers",
            "clipboard", "pasteboard", "reminder", "reminders", "calendar", "meeting", "contact", "contacts",
            "note", "notes", "memo", "recording", "recordings", "photo", "photos", "bluetooth", "alarm",
            "今日", "昨日", "昨夜", "今週", "先週", "最近", "データ", "記録", "メモ", "予定", "連絡先", "リマインダー", "検索", "調べて", "開いて"
        ]
        if containsAny(normalized, personalOrDeviceInstanceSignals) || containsURLOrDomainReference(normalized) {
            return false
        }
        // 必须显式具备句首与句尾锚点、泛指生物主语且不跨越分句标点，严禁把“为什么人需要睡眠？请搜索相关论文”等复合指令短路为纯科普。
        let genericSciencePatterns = [
            #"^(?:为什么|為什麼)(?:人|人类|人類|动物|動物|婴儿|嬰兒|大人|小孩|哺乳动物)(?:需要|要|会|會|每天要|必须要)[^?？,，。；;!！\n]{0,16}(?:睡眠|睡觉|睡覺|做梦|做夢|运动|運動|锻炼|鍛煉|心率|心跳|血压|血壓|卡路里|新陈代谢|呼吸)(?:吗|呢|呀|啊)?[?？.。!！\s]*$"#,
            #"^(?:人|人类|人類|动物|動物)(?:为什么|為什麼)(?:需要|要|会|會)[^?？,，。；;!！\n]{0,16}(?:睡眠|睡觉|睡覺|做梦|做夢|运动|運動|锻炼|鍛煉|心跳|呼吸)(?:吗|呢|呀|啊)?[?？.。!！\s]*$"#,
            #"^(?:why do|why does)\s+(?:people|humans|animals|babies|mammals|adults|children)\s+(?:need|require|have)\s+(?:to\s+)?(?:sleep|exercise|dream|workout|breathe)(?:\s+every\s+day)?[?？.。!！\s]*$"#,
            #"^why is\s+(?:sleep|exercise|heart rate|blood pressure)\s+important(?:\s+for\s+(?:humans|people|health))?[?？.。!！\s]*$"#
        ]
        return matchesAnyRegex(normalized, patterns: genericSciencePatterns)
    }

    /// 高优先级设备实体词、个人健康状态词、日程提醒联系人词及时间/实时动态信号词（中/英/日三语）。
    /// 必须在纯百科概念解释短路与第 2 层 directAnswerRequest 之前优先识别并放行。
    private static func containsPriorityDevicePersonalOrRealtimeCue(_ normalized: String) -> Bool {
        if isBareConceptNounDefinition(normalized) || isGenericScientificHealthConceptQuery(normalized) {
            return false
        }
        let scrubbed = strippingHistoricalCalendarCompounds(normalized)
        if containsAny(scrubbed, [
            // 剪贴板、备忘录、录音、相册与本地容器（简/繁/英/日）
            "剪贴板", "粘贴板", "剪切板", "剪貼板", "剪貼簿", "貼上板",
            "备忘录", "備忘錄", "笔记", "筆記", "便签", "便條", "日记", "日記",
            "录音", "錄音", "相册", "相簿", "照片", "文件", "檔案",
            "clipboard", "pasteboard", "voice memo", "voice memos", "recording", "recordings", "my notes", "my note", "my photos", "my files",
            "クリップボード", "メモ", "ノート", "録音", "写真", "アルバム", "ファイル",
            // 个人健康状态词（简/繁/英/日）
            "步数", "步數", "心率", "睡眠", "卡路里", "血压", "血壓", "血氧", "体重", "體重", "健康数据", "健康數據",
            "steps", "step count", "heart rate", "sleep", "calories", "blood pressure", "blood oxygen", "body weight", "workout", "workouts",
            "歩数", "心拍数", "睡眠", "カロリー", "血圧", "体重",
            // 日程、日历、会议、提醒、待办（简/繁/英/日）
            "日程", "日历", "日曆", "行事曆", "行程", "会议", "會議", "开会", "開會", "约会", "約會", "安排",
            "提醒", "待办", "待辦", "闹钟", "鬧鐘", "倒计时", "倒數計時",
            "calendar", "schedule", "meeting", "meetings", "appointment", "appointments",
            "reminder", "reminders", "todo", "todos", "alarm", "alarms",
            "予定", "スケジュール", "カレンダー", "リマインダー", "リマインド", "アラーム",
            // 联系人、电话、号码、邮箱（简/繁/英/日）
            "联系人", "聯絡人", "通讯录", "通訊錄", "电话", "電話", "手机号", "手機號", "号码", "號碼", "联系方式", "聯繫方式", "邮箱", "郵箱",
            "contact", "contacts", "phone", "phones", "mobile", "email", "emails",
            "連絡先", "電話番号", "電話", "番号", "メールアドレス", "メール",
            // 时间、实时性与新闻行情动态信号词（简/繁/英/日）
            "本周", "本週", "这周", "這週", "上周", "上週", "下周", "下週",
            "本月", "上个月", "下个月", "上個月", "下個月",
            "今天", "昨天", "明天", "后天", "後天", "前天", "今晚", "今早", "明早", "今日",
            "最近", "最新", "实时", "即時", "当前", "當前", "现在", "現在", "目前", "眼下", "近期", "刚刚", "刚才", "剛才",
            "天气", "天氣", "新闻", "新聞", "热搜", "熱搜", "股价", "股價", "汇率", "匯率",
            "油价", "油價", "金价", "金價", "币价", "幣價", "房价", "房價", "票价", "票價", "物价", "物價", "比分",
            "首页", "首頁", "网页", "網頁", "网站", "網站",
            "this week", "last week", "next week", "this month", "last month", "next month",
            "today", "yesterday", "tomorrow", "tonight",
            "latest", "recent", "recently", "currently", "right now", "breaking", "up-to-date",
            "weather", "news", "exchange rate", "exchange rates", "stock price", "stock prices", "oil price", "gold price", "current time", "current date", "release notes",
            "今週", "先週", "来週", "今月", "先月", "来月",
            "今日", "昨日", "明日", "明後日", "一昨日", "今夜", "今朝",
            "最近", "最新", "現在", "リアルタイム", "速報",
            "天気", "ニュース", "株価", "為替", "現在時刻"
        ]) {
            return true
        }

        // 单独处理英文 "current"（排除物理专有名词 electric/alternating/direct/eddy/ocean current 后命中实时修饰词）
        let scrubbedPhysicsCurrent = normalized
            .replacingOccurrences(of: "electric current", with: " ")
            .replacingOccurrences(of: "alternating current", with: " ")
            .replacingOccurrences(of: "direct current", with: " ")
            .replacingOccurrences(of: "eddy current", with: " ")
            .replacingOccurrences(of: "ocean current", with: " ")
        if containsAsWord("current", in: scrubbedPhysicsCurrent) {
            return true
        }

        return false
    }

    private static func isPureEncyclopedicDefinitionOrExplanationQuery(_ normalized: String) -> Bool {
        if containsURLOrDomainReference(normalized) || containsPriorityDevicePersonalOrRealtimeCue(normalized) {
            return false
        }
        let isConceptComparisonPrefix = normalized.hasPrefix("what is the difference between ")
            || normalized.hasPrefix("what's the difference between ")
            || normalized.hasPrefix("what are the differences between ")

        let definiteArticlePrefixes = ["what is the", "what's the", "what are the"]
        if !isConceptComparisonPrefix && containsAny(normalized, definiteArticlePrefixes) {
            return false
        }

        let privateOrDirectiveExclusions = [
            "我的", "我这", "我上", "我今", "我明", "我昨", "我刚", "我剛",
            "帮我", "替我", "给我", "叫我", "喊我", "幫我", "替我", "給我",
            "顺便", "顺带", "順便", "順帶",
            // 容器内容与设备状态排障表达
            "里的", "中的", "里面的", "上的", "裡的", "裡面的", "内容", "內容",
            "没响", "沒響", "没反应", "沒反應", "打不开", "打不開", "连不上", "連不上",
            "用不了", "失败", "失敗", "报错", "報錯",
            "今天", "明天", "昨天", "后天", "後天", "本周", "本週", "这周", "這週", "上周", "下周",
            "现在", "現在", "当前", "當前", "目前", "最新", "最近", "实时", "即時",
            "天气", "天氣", "新闻", "新聞", "热搜", "熱搜", "股价", "股價", "汇率", "匯率", "油价", "油價", "金价", "金價",
            "网页", "網頁", "网站", "網站", "首页", "首頁",
            "今日", "明日", "昨日", "今週", "先週", "来週", "最新", "最近", "現在", "天気", "ニュース", "為替", "株価", "現在時刻",
            "打开", "打開", "开启", "開啟", "关闭", "關閉", "删除", "刪除", "删掉", "刪掉",
            "移除", "清空", "新建", "创建", "建立", "新增", "添加", "修改", "更改", "改成",
            "发送", "發送", "传送", "傳送", "保存", "儲存", "记到", "記到", "存到", "复制", "複製",
            "粘贴", "貼上", "播放", "拨打", "撥打", "设置", "設定", "安排", "预约", "預約",
            "调暗", "調暗", "调亮", "調亮", "翻译", "翻譯",
            "英文怎么说", "英语怎么说", "日语怎么说", "英文怎麼說", "英語怎麼說", "日語怎麼說",
            "my", "mine", "me", "today", "tomorrow", "yesterday", "this week", "last week", "next week",
            "latest", "recent", "recently", "currently", "weather", "news",
            "exchange rate", "exchange rates", "stock price", "stock prices", "oil price", "gold price", "current time", "current date", "timezone", "time zone",
            "what is in", "what's in", "what is on", "what's on", "what are in", "what are on",
            "in the", "on the",
            "not working", "didn't", "won't",
            "open", "close", "delete", "remove", "send", "create", "save", "turn on", "turn off",
            "dim", "brighten", "translate", "translating", "how do you say", "how to say"
        ]
        if containsAny(normalized, privateOrDirectiveExclusions) {
            return false
        }
        if isGenericScientificHealthConceptQuery(normalized) {
            return true
        }
        let scrubbedSelf = normalized.replacingOccurrences(of: "自我", with: " ")
        if scrubbedSelf.contains("我") {
            return false
        }

        let stripped = strippingTrailingPunctuation(strippingHistoricalCalendarCompounds(normalized))
        let prefixMarkers = [
            "什么是", "什麼是", "什么叫", "什麼叫", "啥是",
            "为什么会", "為什麼會",
            "what is a ", "what is an ", "what is the difference between ", "why is ", "why do ", "why does ", "why are ",
            "explain ", "define "
        ]
        if prefixMarkers.contains(where: { stripped.hasPrefix($0) }) {
            return true
        }

        // 对于 "what is <概念>"（不含 the/in/on 且不含设备实体），例如 "what is TLS?"
        if stripped.hasPrefix("what is ") || stripped.hasPrefix("what are ") {
            let conceptTail = stripped
                .replacingOccurrences(of: "what is ", with: "")
                .replacingOccurrences(of: "what are ", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !conceptTail.hasPrefix("the ")
                && !conceptTail.hasPrefix("in ")
                && !conceptTail.hasPrefix("on ") {
                let deviceEntities = [
                    "calendar", "schedule", "event", "events", "meeting", "meetings", "appointment", "appointments",
                    "reminder", "reminders", "todo", "todos", "alarm", "alarms", "timer", "timers",
                    "contact", "contacts", "phone", "phones", "email", "emails", "mail", "message", "messages",
                    "health", "steps", "heart rate", "sleep", "workout",
                    "clipboard", "pasteboard", "note", "notes",
                    "weather", "news", "exchange rate", "stock price", "current time", "file", "files", "photo", "photos"
                ]
                if !containsAny(conceptTail, deviceEntities) {
                    return true
                }
            }
        }

        let suffixOrStructureMarkers = [
            "是什么", "是什麼", "的原理", "的原理是什么", "的原理是什麼",
            "的定义", "的定義", "的区别", "的區別", "是什么意思", "是什麼意思",
            "とは何", "とはなん", "の仕組み", "の意味"
        ]
        if suffixOrStructureMarkers.contains(where: { stripped.hasSuffix($0) || stripped.contains($0) }) {
            return true
        }

        return false
    }

    private static func strippingBenignKnowledgeCompounds(from text: String) -> String {
        var result = text
        let evaluativePatterns = [
            #"(写|寫|说|說|讲|講|做|看|找|查)得(?:很|挺|太|真|蛮|蠻|非常|特别|特別)?(?:好|棒|赞|讚|不错|不錯|清晰|清楚|详细|詳細|明白|生动|生動|有趣|全面|透彻|透徹|对|對)"#,
            #"看(?:起来|起來|上去|得出|得懂|不见|不見|不出|不懂|不清)"#
        ]
        for pattern in evaluativePatterns {
            result = result.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }

        let benignCompounds = [
            "发展", "發展", "发现", "發現", "发生", "發生", "发明", "發明", "发达", "發達",
            "引发", "引發", "触发", "觸發", "激发", "激發", "自发", "自發", "蒸发", "蒸發", "爆发", "爆發",
            "发烧", "發燒", "发热", "發熱", "发光", "發光", "发电", "發電", "发酵", "發酵", "发芽", "發芽", "发病", "發病",
            "存在", "生存", "共存", "寄存", "内存", "內存", "缓存", "緩存", "显存", "顯存", "闪存", "閃存", "寄存器",
            "更加", "参加", "參加", "增加", "附加", "叠加", "疊加", "施加", "加速度", "加速", "加工", "加热", "加熱",
            "记忆", "記憶", "忘记", "忘記",
            "看作", "看待", "看法", "看似", "来看", "來看", "看来", "看來",
            "建筑", "建築", "封建", "建议", "建議",
            "调查", "調查", "审查", "審查",
            "改变", "改變", "改善", "改进", "改進", "改革", "改观", "改觀",
            "书写", "書寫", "描写", "描寫", "写得", "寫得"
        ]
        for word in benignCompounds {
            result = result.replacingOccurrences(of: word, with: " ")
        }
        return result
    }

    private static func isMinimalChitchatOrAcknowledgment(_ normalized: String) -> Bool {
        let stripped = strippingTrailingPunctuation(normalized)
        guard !stripped.isEmpty, stripped.count <= 20 else { return false }

        let exactPhrases: Set<String> = [
            "继续", "继续说", "继续说下去", "继续讲", "往下说", "接着说",
            "繼續", "繼續說", "繼續說下去", "繼續講", "往下說", "接著說",
            "展开", "展开说说", "展开讲讲", "详细说说", "举个例子", "举例", "为什么", "为啥",
            "展開", "展開說說", "展開講講", "詳細說說", "舉個例子", "舉例", "為什麼", "為啥",
            "谢谢", "多谢", "感谢", "好的", "好", "好吧", "行", "可以",
            "謝謝", "多謝", "感謝",
            "明白", "明白了", "懂了", "知道了", "收到", "了解", "嗯", "哦", "哈哈",
            "不错", "太棒了", "厉害", "还有吗", "然后呢",
            "不錯", "太棒了", "厲害", "還有嗎", "然後呢",
            "続きを教えて", "続けて", "続き", "もっと詳しく", "詳しく教えて", "例えば",
            "なぜ", "どうして", "ありがとう", "ありがとうございます", "わかりました", "なるほど", "それで", "それから",
            "ok", "okay", "thanks", "thank you", "got it", "i see", "continue", "go on", "why", "more"
        ]
        return exactPhrases.contains(stripped)
    }

    private static func isLightweightFollowUpOrPoliteReply(_ normalized: String) -> Bool {
        let stripped = strippingTrailingPunctuation(normalized)
        guard !stripped.isEmpty, stripped.count <= 32 else { return false }

        if isMinimalChitchatOrAcknowledgment(normalized) {
            return true
        }

        let followUpPhrases = [
            "继续", "继续说", "继续讲", "往下说", "往下讲", "接着说", "接着讲",
            "繼續", "繼續說", "繼續講", "往下說", "往下講", "接著說", "接著講",
            "展开", "展开说", "展开讲", "详细说", "详细讲", "细说", "多说一点", "多讲一点",
            "展開", "展開說", "展開講", "詳細說", "詳細講", "細說", "多說一點", "多講一點",
            "再说说", "再讲讲", "换个说法", "通俗点", "通俗一点", "简单说",
            "还有吗", "还有呢", "然后呢", "后来呢", "接下来呢",
            "還有嗎", "還有呢", "然後呢", "後來呢", "接下來呢",
            "举个例子", "举几个例子", "给个例子", "打个比方", "舉個例子", "給個例子",
            "什么意思", "啥意思", "没听懂", "没懂", "不太懂", "什麼意思", "沒聽懂", "沒懂",
            "再解释一下", "解释一下", "能解释下吗", "怎么理解", "为什么", "为啥", "為什麼", "為啥",
            "是吗", "真的吗", "对吗", "原来如此", "谢谢", "感谢", "多谢", "謝謝", "感謝", "多謝",
            "写得很好", "写得好", "写得不错", "说得很好", "讲得很好", "做得很好",
            "寫得很好", "寫得好", "寫得不錯", "說得很好", "講得很好", "做得很好",
            "続きを教えて", "続けて", "続き", "もっと詳しく", "詳しく教えて", "例えば",
            "どういう意味", "なぜ", "どうして", "ありがとう", "ありがとうございます", "わかりました", "なるほど",
            "go on", "continue", "elaborate", "tell me more", "for example",
            "what do you mean", "thank you", "thanks", "got it", "makes sense"
        ]
        return followUpPhrases.contains { phrase in
            containsAsWord(phrase, in: stripped)
        }
    }

    private static func isPureKnowledgeQuestion(_ normalized: String) -> Bool {
        // 避免包含第一人称私有状态隐式询问跳过路由
        if containsAny(normalized, [
            "my", "mine", "我的", "我这周", "我上周", "我今天", "我明天", "我昨天",
            "我這週", "我上週", "我這周", "我上個月", "我下個月"
        ]) {
            return false
        }

        let hasKnowledgeCue = containsAny(normalized, [
            "什么是", "是什么", "是谁", "为什么", "为何", "为啥",
            "什麼是", "是什麼", "是誰", "為什麼", "為何", "為啥",
            "怎么", "如何", "原理", "定义", "区别", "优缺点", "意义", "作用",
            "怎麼", "定義", "區別", "優缺點", "意義",
            "历史", "背景", "起源", "概念", "介绍一下", "解释一下", "讲讲", "科普",
            "歷史", "介紹一下", "解釋一下", "講講",
            "意思", "属于", "有哪些", "有多少", "哪年", "哪国", "哪里",
            "とは何", "とはなん", "の意味", "の仕組み", "なぜ", "どうして",
            "what is", "what are", "who is", "why is", "why do", "why does",
            "how does", "how do", "how is", "explain", "define", "difference between", "history of"
        ])
        if hasKnowledgeCue {
            return true
        }

        return normalized.hasSuffix("?")
            || normalized.hasSuffix("？")
            || normalized.hasSuffix("吗")
            || normalized.hasSuffix("嗎")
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

        if translateRequest(text)
            || contactsRouteReason(for: text) != nil
            || calendarRouteReason(for: text) != nil
            || reminderRequest(text)
            || containsPriorityDevicePersonalOrRealtimeCue(text) {
            return false
        }

        if containsURLOrDomainReference(text) {
            return false
        }

        let scrubbedCalendar = strippingHistoricalCalendarCompounds(text)
        if containsAny(scrubbedCalendar, [
            "安排", "创建", "添加", "新建", "预约", "约会", "日程", "提醒", "待办",
            "联系人", "通讯录", "电话", "手机", "号码", "邮箱", "邮件",
            "剪贴板", "粘贴板", "剪切板", "备忘录", "笔记", "便签", "录音", "相册", "照片", "文件",
            "天氣", "新聞", "熱搜", "股價", "匯率", "備忘錄", "筆記", "錄音",
            "天气", "新闻", "热搜", "股价", "汇率", "油价", "金价", "实时", "最新", "最近", "目前", "今天", "昨天", "明天", "本周",
            "网页", "网站", "首页",
            "我的", "帮我", "替我", "查看", "查询", "查一下", "搜索", "打开", "删除", "保存", "复制", "粘贴",
            "schedule", "book", "remind", "contact", "contacts", "phone", "email",
            "clipboard", "pasteboard", "recording", "recordings", "voice memo",
            "weather", "news", "latest", "recent", "today", "this week",
            "my", "mine", "what is in", "what's in", "what is on", "what's on",
            "search", "lookup", "check", "open", "delete", "save", "copy", "paste"
        ]) {
            return false
        }

        if isGenericScientificHealthConceptQuery(scrubbedCalendar) {
            return true
        }

        return !containsAny(scrubbedCalendar, [
            "健康", "步数", "心率", "睡眠", "卡路里", "血压", "血氧", "体重",
            "health", "steps", "heart rate", "sleep"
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
        let scrubbed = strippingHistoricalCalendarCompounds(text)
        let hasTime = hasDateOrTimeSignal(scrubbed)
        let hasScheduleVerb = containsAny(scrubbed, [
            "安排", "创建", "添加", "新建", "定个", "定一下", "约一下", "预约",
            "schedule", "book", "set up"
        ])
        let hasCalendarQuery = containsAny(scrubbed, [
            "日程", "行程", "空闲", "忙不忙", "有没有空", "calendar"
        ])
        let hasMeetingNoun = containsAny(scrubbed, [
            "会议", "开会", "约会", "碰面", "碰头", "会面", "评审会", "同步会",
            "例会", "周会", "晨会", "meeting"
        ])
        let hasPeopleMeetingHint = containsAny(scrubbed, ["见", "聊", "面谈", "碰一下"])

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
            "翻譯", "譯成", "翻成", "譯為", "中譯英", "英譯中", "翻訳",
            "translate", "translation",
            "用英语", "用英文", "用日语", "用日文", "用韩语", "用韩文",
            "用法语", "用德语", "用西语", "用中文",
            "用英語", "用英文", "用日語", "用日文", "用韓語", "用韓文",
            "用法語", "用德語", "用西語", "用中文",
            "英文怎么说", "英语怎么说", "日语怎么说", "日文怎么说", "韩语怎么说", "法语怎么说", "德语怎么说", "中文怎么说",
            "英文怎麼說", "英語怎麼說", "日語怎麼說", "日文怎麼說", "韓語怎麼說", "法語怎麼說", "德語怎麼說", "中文怎麼說",
            "how do you say", "how to say"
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
        guard !trigger.isEmpty,
              let firstScalar = trigger.unicodeScalars.first,
              let lastScalar = trigger.unicodeScalars.last else {
            return false
        }

        let checksLeadingBoundary = isAsciiAlphanumeric(firstScalar)
        let checksTrailingBoundary = isAsciiAlphanumeric(lastScalar)
        guard checksLeadingBoundary || checksTrailingBoundary else {
            return text.contains(trigger)
        }

        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let matchRange = text.range(of: trigger, range: searchStart..<text.endIndex) {
            let leadingValid: Bool = {
                guard checksLeadingBoundary, matchRange.lowerBound > text.startIndex else {
                    return true
                }
                let prevIndex = text.unicodeScalars.index(before: matchRange.lowerBound)
                return !isAsciiAlphanumeric(text.unicodeScalars[prevIndex])
            }()

            let trailingValid: Bool = {
                guard checksTrailingBoundary, matchRange.upperBound < text.endIndex else {
                    return true
                }
                return !isAsciiAlphanumeric(text.unicodeScalars[matchRange.upperBound])
            }()

            if leadingValid && trailingValid {
                return true
            }
            searchStart = text.index(after: matchRange.lowerBound)
        }
        return false
    }

    private static func isAsciiAlphanumeric(_ scalar: UnicodeScalar) -> Bool {
        (scalar.value >= 0x30 && scalar.value <= 0x39)
            || (scalar.value >= 0x41 && scalar.value <= 0x5A)
            || (scalar.value >= 0x61 && scalar.value <= 0x7A)
    }
}
