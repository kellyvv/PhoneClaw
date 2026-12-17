import Contacts
import EventKit
import Foundation
import HealthKit
import PhoneClawCore
import XCTest
@testable import PhoneClaw

final class SystemToolsAndWebTextTests: XCTestCase {

    private var savedLanguage: AppLanguage = .auto

    override func setUp() {
        super.setUp()
        savedLanguage = LanguageService.shared.current.raw
        LanguageService.shared.setTemporaryLanguageForCurrentProcess(.zhHans)
    }

    override func tearDown() {
        ToolRegistry.shared.permissionRequestOverride = nil
        HealthTools.readAuthorizationOverride = nil
        ClipboardTools.readSnapshotOverride = nil
        ClipboardTools.writeStringOverride = nil
        LanguageService.shared.setTemporaryLanguageForCurrentProcess(savedLanguage)
        super.tearDown()
    }

    // MARK: - 1. WebTextAndFreshness 文本清洗、URL 归一化、时效性与正则辅助

    func testWebTextHTMLDecodingWhitespaceClippingAndArgumentParsing() {
        XCTAssertEqual(
            WebTools.htmlDecode("A &amp; B &lt;tag&gt; &quot;q&quot; &#39;s&#39; &nbsp; &#65; &#x4E2D; &#x1F600; &#x99999999;"),
            "A & B <tag> \"q\" 's'   A 中 😀 &#x99999999;"
        )
        XCTAssertEqual(
            WebTools.stripHTML("<div>Hello <b>World</b> &amp; <span>PhoneClaw</span></div>"),
            "Hello World & PhoneClaw"
        )
        XCTAssertEqual(WebTools.normalizeWhitespace("a\r\n  b\t\tc\n\n\n\nd"), "a\n b c\n\nd")

        let notClipped = WebTools.clippedText("short", maxCharacters: 10)
        XCTAssertEqual(notClipped.text, "short")
        XCTAssertFalse(notClipped.truncated)

        let clipped = WebTools.clippedText("abcdefghij", maxCharacters: 5)
        XCTAssertEqual(clipped.text, "abcde")
        XCTAssertTrue(clipped.truncated)

        // 参数解析工具
        XCTAssertEqual(WebTools.stringArgument("  hi  "), "hi")
        XCTAssertEqual(WebTools.stringArgument(123), "")
        XCTAssertEqual(WebTools.stringArrayArgument([" a ", "", "b"]), ["a", "b"])
        XCTAssertEqual(WebTools.stringArrayArgument(["x", 42, " y "] as [Any]), ["x", "y"])
        XCTAssertEqual(WebTools.stringArrayArgument("[\"q1\", \" q2 \"]"), ["q1", "q2"])
        XCTAssertEqual(WebTools.stringArrayArgument("line1\n  \nline2"), ["line1", "line2"])
        XCTAssertEqual(WebTools.stringArrayArgument(nil), [])

        XCTAssertEqual(WebTools.clampedInt(50, defaultValue: 5, minValue: 1, maxValue: 20), 20)
        XCTAssertEqual(WebTools.clampedInt(-3, defaultValue: 5, minValue: 1, maxValue: 20), 1)
        XCTAssertEqual(WebTools.clampedInt(7.9, defaultValue: 5, minValue: 1, maxValue: 20), 7)
        XCTAssertEqual(WebTools.clampedInt(" 12 ", defaultValue: 5, minValue: 1, maxValue: 20), 12)
        XCTAssertEqual(WebTools.clampedInt("bad", defaultValue: 5, minValue: 1, maxValue: 20), 5)

        // 正则辅助与越界安全
        let matches = WebTools.regexMatches(pattern: #"(\w+)=(\d+)"#, in: "a=1 b=22")
        XCTAssertEqual(matches.count, 2)
        XCTAssertEqual(WebTools.capture(2, from: matches[1], in: "a=1 b=22"), "22")
        XCTAssertEqual(WebTools.firstCapture(pattern: #"title:(.+)"#, in: "Title:Swift"), "Swift")
        XCTAssertNil(WebTools.firstCapture(pattern: "[invalid", in: "abc"))
        XCTAssertEqual(WebTools.substring("hello", nsRange: NSRange(location: 1, length: 3)), "ell")
        XCTAssertEqual(WebTools.substring("hello", nsRange: NSRange(location: 10, length: 2)), "")
    }

    func testWebTextURLNormalizationSignalsBoilerplateFreshnessAndAcceptLanguage() {
        // URL 归一化与 DuckDuckGo uddg 解包
        XCTAssertEqual(
            WebTools.normalizeSearchResultURL("//example.com/path?a=1&amp;b=2"),
            "https://example.com/path?a=1&b=2"
        )
        XCTAssertEqual(
            WebTools.normalizeSearchResultURL("/l/?uddg=https%3A%2F%2Fswift.org%2Fnews&amp;rut=1"),
            "https://swift.org/news"
        )
        XCTAssertNil(WebTools.normalizeSearchResultURL("javascript:alert(1)"))
        XCTAssertNil(WebTools.normalizeSearchResultURL("file:///etc/passwd"))

        XCTAssertEqual(
            WebTools.httpsUpgradedURLIfNeeded(URL(string: "http://example.com/a")!).absoluteString,
            "https://example.com/a"
        )
        XCTAssertEqual(
            WebTools.httpsUpgradedURLIfNeeded(URL(string: "https://example.com/a")!).absoluteString,
            "https://example.com/a"
        )
        XCTAssertEqual(WebTools.hostName(from: "https://docs.swift.org/guide"), "docs.swift.org")
        XCTAssertEqual(WebTools.hostName(from: "not a url"), "")
        XCTAssertTrue(WebTools.isHomepageLikeURL("https://example.com"))
        XCTAssertTrue(WebTools.isHomepageLikeURL("https://example.com/news"))
        XCTAssertFalse(WebTools.isHomepageLikeURL("https://example.com/news/2026"))

        // 具体数据信号与模板噪音页判定
        XCTAssertTrue(WebTools.hasConcreteDataSignal("今天最高气温 26.5 ℃"))
        XCTAssertTrue(WebTools.hasConcreteDataSignal("售价 $999 或 ¥6999"))
        XCTAssertTrue(WebTools.hasConcreteDataSignal("发布于 2026年12月7日"))
        XCTAssertTrue(WebTools.hasConcreteDataSignal("Published Dec 7, 2026"))
        XCTAssertFalse(WebTools.hasConcreteDataSignal("这是一个不含数字与日期的泛泛描述"))

        XCTAssertTrue(WebTools.looksLikeBoilerplatePage("Please enable JavaScript to continue"))
        XCTAssertTrue(WebTools.looksLikeBoilerplatePage("加载中... 会员中心"))
        let lowUniqueRatio = Array(repeating: "menu nav home shop", count: 25).joined(separator: " ")
        XCTAssertTrue(WebTools.looksLikeBoilerplatePage(lowUniqueRatio))
        let pipeNav = (0..<90).map { "word\($0)" }.joined(separator: " ") + String(repeating: " | ", count: 20)
        XCTAssertTrue(WebTools.looksLikeBoilerplatePage(pipeNav))
        XCTAssertFalse(WebTools.looksLikeBoilerplatePage("这是一篇正常的新闻正文，详细介绍了端侧大模型的量化、剪枝与调度策略。"))

        // 时效性、日期注解、指导文案、来源日期防陈旧 RSS 欺骗
        XCTAssertTrue(WebTools.queryNeedsFreshness("今天最新的 AI 新闻"))
        XCTAssertTrue(WebTools.queryNeedsFreshness("latest Swift release"))
        XCTAssertFalse(WebTools.queryNeedsFreshness("二叉树遍历算法"))

        let now = Date(timeIntervalSince1970: 1_796_640_000) // fixed anchor
        XCTAssertTrue(WebTools.freshnessAnnotation(now, now: now).contains("今天"))
        XCTAssertTrue(WebTools.freshnessAnnotation(now.addingTimeInterval(-86_400), now: now).contains("1天前"))
        XCTAssertTrue(WebTools.freshnessAnnotation(now.addingTimeInterval(-5 * 86_400), now: now).contains("5天前"))

        XCTAssertEqual(WebTools.toleranceDays(for: .day), 2)
        XCTAssertEqual(WebTools.toleranceDays(for: .week), 9)
        XCTAssertEqual(WebTools.toleranceDays(for: .month), 40)
        XCTAssertEqual(WebTools.toleranceDays(for: .none), Int.max)

        XCTAssertEqual(WebTools.freshnessGuidanceText(window: .none, freshestAgeDays: 0), "")
        XCTAssertTrue(WebTools.freshnessGuidanceText(window: .day, freshestAgeDays: 1).contains("先给最新"))
        XCTAssertTrue(WebTools.freshnessGuidanceText(window: .day, freshestAgeDays: 10).contains("没有找到更新的"))

        let undated = WebTools.SearchResult(title: "新鲜内容", url: "https://a.test/news", snippet: "摘要", source: "ddg", publishedAt: nil)
        let staleProvider = WebTools.SearchResult(title: "旧闻", url: "https://b.test/news", snippet: "摘要", source: "ddg", publishedAt: "2020-01-01T00:00:00Z")
        // RSS pubDate 伪装为今天，但 URL 中带有旧文章年份 2021-01-01 → 必须判为不新鲜
        let spoofedRSS = WebTools.SearchResult(
            title: "旧文章被重推",
            url: "https://c.test/2021/01/01/old-story",
            snippet: "摘要",
            source: "bing",
            publishedAt: ISO8601DateFormatter().string(from: now)
        )
        XCTAssertTrue(WebTools.searchResultFreshEnough(undated, window: .week, now: now))
        XCTAssertFalse(WebTools.searchResultFreshEnough(staleProvider, window: .week, now: now))
        XCTAssertFalse(WebTools.searchResultFreshEnough(spoofedRSS, window: .week, now: now))

        let filtered = WebTools.freshnessFilteredSearchResults([undated, staleProvider, spoofedRSS], window: .week, now: now)
        XCTAssertEqual(filtered.map(\.url), [undated.url])

        // query 归一化与多语言 Accept-Language
        XCTAssertEqual(WebTools.normalizedSearchQuery("Search the web for: Swift 6"), "Swift 6")
        XCTAssertEqual(WebTools.normalizedSearchQuery("look up Tokyo weather"), "Tokyo weather")
        XCTAssertEqual(WebTools.normalizedSearchQuery("find online iPhone specs"), "iPhone specs")
        XCTAssertEqual(WebTools.normalizedSearchQuery("search the web"), "search the web")

        LanguageService.shared.setTemporaryLanguageForCurrentProcess(.zhHans)
        XCTAssertTrue(WebTools.acceptLanguageHeader().hasPrefix("zh-CN"))
        LanguageService.shared.setTemporaryLanguageForCurrentProcess(.en)
        XCTAssertTrue(WebTools.acceptLanguageHeader().hasPrefix("en-US"))
        LanguageService.shared.setTemporaryLanguageForCurrentProcess(.ja)
        XCTAssertTrue(WebTools.acceptLanguageHeader().hasPrefix("ja-JP"))
    }

    // MARK: - 2. Calendar 日期范围解析、后天时段回归、忙闲统计与无权限分支

    func testCalendarQueryRangeParsingDayPartRegressionBusyStatsAndValidationErrors() async throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let anchor = cal.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 10, minute: 0))!

        // 预设范围：today / tomorrow / yesterday / 后天 / this_week / next_week / next_7_days
        let todayRange = try XCTUnwrap(CalendarTools.parseCalendarQueryRange(["period": "today"], now: anchor))
        XCTAssertEqual(todayRange.start, cal.startOfDay(for: anchor))
        XCTAssertEqual(Int(todayRange.end.timeIntervalSince(todayRange.start) / 3600), 24)

        let next7 = try XCTUnwrap(CalendarTools.parseCalendarQueryRange(["period": "next_7_days"], now: anchor))
        XCTAssertEqual(Int(next7.end.timeIntervalSince(next7.start) / 86_400), 7)

        let thisWeek = try XCTUnwrap(CalendarTools.presetRange(for: "this_week", now: anchor, calendar: cal))
        let nextWeek = try XCTUnwrap(CalendarTools.presetRange(for: "next_week", now: anchor, calendar: cal))
        XCTAssertEqual(nextWeek.start, thisWeek.end)

        // 回归测试 1："后天下午" 必须落入 12:00-18:00，不得被 presetRange("后天") 吞成全天
        let dayAfterTomorrowAfternoon = try XCTUnwrap(
            CalendarTools.parseCalendarQueryRange(["start": "后天下午"], now: anchor)
        )
        let startHour = cal.component(.hour, from: dayAfterTomorrowAfternoon.start)
        let endHour = cal.component(.hour, from: dayAfterTomorrowAfternoon.end)
        XCTAssertEqual(startHour, 12)
        XCTAssertEqual(endHour, 18)

        // 回归测试 2：start="今天" 同时传 days=3 时必须尊重 days=3
        let threeDays = try XCTUnwrap(
            CalendarTools.parseCalendarQueryRange(["start": "今天", "days": 3], now: anchor)
        )
        XCTAssertEqual(Int(threeDays.end.timeIntervalSince(threeDays.start) / 86_400), 3)

        // end <= start 返回 nil → 触发 CALENDAR_QUERY_RANGE_UNPARSEABLE
        let inverted = CalendarTools.parseCalendarQueryRange(
            ["start": "2026-06-10 15:00", "end": "2026-06-10 14:00"],
            now: anchor
        )
        XCTAssertNil(inverted)

        // 忙闲区间合并与空闲窗口计算（忽略 free 事件、裁切跨界、跳过 <15 分钟碎片空闲）
        let rStart = cal.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 9, minute: 0))!
        let rEnd = cal.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 12, minute: 0))!
        let range = CalendarTools.CalendarQueryRange(start: rStart, end: rEnd, label: "上午")
        let events = [
            CalendarTools.CalendarEventSnapshot(
                id: "1", title: "晨会",
                start: rStart, end: rStart.addingTimeInterval(45 * 60),
                isAllDay: false, location: "A1", notes: "议程", calendarTitle: "工作", availability: "busy"
            ),
            CalendarTools.CalendarEventSnapshot(
                id: "2", title: "重叠讨论",
                start: rStart.addingTimeInterval(30 * 60), end: rStart.addingTimeInterval(60 * 60),
                isAllDay: false, location: nil, notes: nil, calendarTitle: "工作", availability: "busy"
            ),
            CalendarTools.CalendarEventSnapshot(
                id: "3", title: "空闲标记",
                start: rStart.addingTimeInterval(60 * 60), end: rStart.addingTimeInterval(120 * 60),
                isAllDay: false, location: nil, notes: nil, calendarTitle: "个人", availability: "free"
            ),
            CalendarTools.CalendarEventSnapshot(
                id: "4", title: "短间隔后会议",
                start: rStart.addingTimeInterval(70 * 60), end: rStart.addingTimeInterval(100 * 60),
                isAllDay: false, location: nil, notes: nil, calendarTitle: "工作", availability: "busy"
            )
        ]
        let stats = CalendarTools.busyStats(for: events, in: range)
        // [9:00-10:00] 60m + [10:10-10:40] 30m = 90m；10:00-10:10 仅 10 分钟不计入空闲窗口；10:40-12:00 80 分钟计入
        XCTAssertEqual(stats.busyMinutes, 90)
        XCTAssertEqual(stats.freeWindows.count, 1)
        XCTAssertEqual(stats.freeWindows[0]["duration_minutes"] as? Int, 80)

        let summaryText = CalendarTools.calendarQuerySummary(range: range, events: events, stats: stats)
        XCTAssertTrue(summaryText.contains("4 个日程"))
        XCTAssertTrue(summaryText.contains("1 小时 30 分钟"))
        XCTAssertTrue(CalendarTools.calendarQuerySummary(range: range, events: [], stats: stats).contains("没有日程"))

        let payloadWithNotes = CalendarTools.eventPayload(events[0], includeNotes: true)
        XCTAssertEqual(payloadWithNotes["notes"] as? String, "议程")
        let payloadNoNotes = CalendarTools.eventPayload(events[0], includeNotes: false)
        XCTAssertNil(payloadNoNotes["notes"])

        // 辅助参数与可用性映射
        XCTAssertEqual(CalendarTools.formatMinutes(45), "45 分钟")
        XCTAssertEqual(CalendarTools.formatMinutes(120), "2 小时")
        XCTAssertEqual(CalendarTools.formatMinutes(135), "2 小时 15 分钟")
        XCTAssertEqual(CalendarTools.boundedInt("99", defaultValue: 20, min: 1, max: 50), 50)
        XCTAssertEqual(CalendarTools.boolArg("是"), true)
        XCTAssertEqual(CalendarTools.boolArg("否"), false)
        XCTAssertNil(CalendarTools.boolArg("maybe"))
        XCTAssertEqual(CalendarTools.availabilityLabel(.busy), "busy")
        XCTAssertEqual(CalendarTools.availabilityLabel(.free), "free")
        XCTAssertEqual(CalendarTools.availabilityLabel(.tentative), "tentative")
        XCTAssertEqual(CalendarTools.availabilityLabel(.unavailable), "unavailable")
        XCTAssertEqual(CalendarTools.availabilityLabel(.notSupported), "unknown")

        // 无 TCC 弹窗：入参校验失败与权限拒绝分支
        let missingStart = try await ToolRegistry.shared.executeCanonical(name: "calendar-create-event", args: ["title": "开会"])
        XCTAssertFalse(missingStart.success)
        XCTAssertEqual(missingStart.errorCode, "TIME_UNPARSEABLE")

        let noClockTime = try await ToolRegistry.shared.executeCanonical(name: "calendar-create-event", args: ["title": "开会", "start": "明天"])
        XCTAssertFalse(noClockTime.success)
        XCTAssertEqual(noClockTime.errorCode, "TIME_MISSING")

        let endBeforeStart = try await ToolRegistry.shared.executeCanonical(
            name: "calendar-create-event",
            args: ["title": "开会", "start": "2026-06-10 15:00", "end": "2026-06-10 14:00"]
        )
        XCTAssertFalse(endBeforeStart.success)
        XCTAssertEqual(endBeforeStart.errorCode, "END_BEFORE_START")

        let badQueryRange = try await ToolRegistry.shared.executeCanonical(
            name: "calendar-query-events",
            args: ["start": "2026-06-10 15:00", "end": "2026-06-10 14:00"]
        )
        XCTAssertFalse(badQueryRange.success)
        XCTAssertEqual(badQueryRange.errorCode, "CALENDAR_QUERY_RANGE_UNPARSEABLE")

        ToolRegistry.shared.permissionRequestOverride = { _ in false }
        let createDenied = try await ToolRegistry.shared.executeCanonical(
            name: "calendar-create-event",
            args: ["title": "开会", "start": "2026-06-10 15:00"]
        )
        XCTAssertFalse(createDenied.success)
        XCTAssertEqual(createDenied.errorCode, "CALENDAR_PERMISSION_DENIED")

        let queryDenied = try await ToolRegistry.shared.executeCanonical(
            name: "calendar-query-events",
            args: ["period": "today"]
        )
        XCTAssertFalse(queryDenied.success)
        XCTAssertEqual(queryDenied.errorCode, "CALENDAR_READ_PERMISSION_DENIED")
    }

    // MARK: - 3. Reminders 入参校验、日期拆解与无权限分支

    func testRemindersValidationDateComponentsAndPermissionDenied() async throws {
        // 缺少或空白 title
        let noTitle = try await ToolRegistry.shared.executeCanonical(name: "reminders-create", args: ["due": "2026-06-10 20:00"])
        XCTAssertFalse(noTitle.success)
        XCTAssertEqual(noTitle.errorCode, "TITLE_MISSING")

        let blankTitle = try await ToolRegistry.shared.executeCanonical(name: "reminders-create", args: ["title": "   ", "due": "2026-06-10 20:00"])
        XCTAssertFalse(blankTitle.success)
        XCTAssertEqual(blankTitle.errorCode, "TITLE_MISSING")

        // 缺少或不可解析 due
        let noDue = try await ToolRegistry.shared.executeCanonical(name: "reminders-create", args: ["title": "买牛奶"])
        XCTAssertFalse(noDue.success)
        XCTAssertEqual(noDue.errorCode, "DUE_MISSING")

        // 有日期但无具体时刻
        let dateOnlyDue = try await ToolRegistry.shared.executeCanonical(name: "reminders-create", args: ["title": "买牛奶", "due": "明天"])
        XCTAssertFalse(dateOnlyDue.success)
        XCTAssertEqual(dateOnlyDue.errorCode, "DUE_TIME_MISSING")

        // 权限拒绝（经由 override 避免系统 TCC 弹窗）
        ToolRegistry.shared.permissionRequestOverride = { _ in false }
        let denied = try await ToolRegistry.shared.executeCanonical(
            name: "reminders-create",
            args: ["title": "买牛奶", "due": "2026-06-10 20:00"]
        )
        XCTAssertFalse(denied.success)
        XCTAssertEqual(denied.errorCode, "REMINDERS_PERMISSION_DENIED")

        // 日期组件拆解与默认列表标题
        let sampleDate = Date(timeIntervalSince1970: 1_781_092_800)
        let comps = RemindersTools.reminderDateComponents(from: sampleDate)
        XCTAssertNotNil(comps.year)
        XCTAssertNotNil(comps.hour)
        XCTAssertEqual(RemindersTools.newReminderListTitle(), "PhoneClaw 提醒事项")
    }

    // MARK: - 4. Contacts 姓名/电话格式化、宽松别名、更新姓名保留与入参/无权限分支

    func testContactsFormattingAliasesPhoneMatchingUpdateNameAndPermissionDenied() async throws {
        // 电话归一化、格式化展示与匹配
        XCTAssertEqual(ContactsTools.normalizedPhoneDigits("+86 138-0013-8000"), "8613800138000")
        XCTAssertEqual(ContactsTools.displayPhoneNumber("+86 13800138000"), "138-0013-8000")
        XCTAssertEqual(ContactsTools.displayPhoneNumber("13800138000"), "138-0013-8000")
        XCTAssertEqual(ContactsTools.displayPhoneNumber("+1 (415) 555-0199"), "+1 (415) 555-0199")
        XCTAssertEqual(ContactsTools.displayPhoneNumber("   "), "")

        XCTAssertTrue(ContactsTools.phoneMatches("+86 138-0013-8000", query: "13800138000"))
        XCTAssertTrue(ContactsTools.phoneMatches("138-0013-8000", query: "8000"))
        XCTAssertFalse(ContactsTools.phoneMatches("13800138000", query: "9999"))
        XCTAssertFalse(ContactsTools.phoneMatches("", query: "138"))

        // 宽松称呼别名（短单字姓氏不拆，避免泛匹配）
        XCTAssertEqual(ContactsTools.relaxedSearchAliases(for: "张小明经理"), ["张小明经理", "张小明"])
        XCTAssertEqual(ContactsTools.relaxedSearchAliases(for: "老张小明"), ["老张小明", "张小明"])
        XCTAssertEqual(ContactsTools.relaxedSearchAliases(for: "王总"), ["王总"])
        XCTAssertEqual(ContactsTools.relaxedSearchAliases(for: "  "), [])

        // 内存 CNMutableContact 格式化、搜索文本与更新姓名保留 familyName
        let contact = CNMutableContact()
        contact.familyName = "张"
        contact.givenName = "小明"
        contact.organizationName = "星海科技"
        contact.phoneNumbers = [CNLabeledValue(label: CNLabelPhoneNumberMobile, value: CNPhoneNumber(stringValue: "+86 13800138000"))]
        contact.emailAddresses = [CNLabeledValue(label: CNLabelWork, value: "xm@example.com" as NSString)]

        XCTAssertEqual(ContactsTools.formattedContactName(contact), "张小明")
        XCTAssertEqual(ContactsTools.primaryPhone(contact), "138-0013-8000")
        XCTAssertEqual(ContactsTools.primaryEmail(contact), "xm@example.com")
        XCTAssertTrue(ContactsTools.contactSummaryText(contact).contains("张小明"))
        XCTAssertTrue(ContactsTools.contactSummaryText(contact).contains("138-0013-8000"))
        XCTAssertTrue(ContactsTools.contactSummaryText(contact).contains("星海科技"))
        XCTAssertEqual(ContactsTools.contactSummaryDictionary(contact)["email"] as? String, "xm@example.com")
        XCTAssertTrue(ContactsTools.contactSearchTexts(contact).contains("星海科技"))

        // 相同全名不破坏原有姓氏拆分；同姓改名保留 familyName；换姓整体写入 givenName
        let copy1 = contact.mutableCopy() as! CNMutableContact
        ContactsTools.applyUpdatedContactName("张小明", to: copy1, existing: contact)
        XCTAssertEqual(copy1.familyName, "张")
        XCTAssertEqual(copy1.givenName, "小明")

        let copy2 = contact.mutableCopy() as! CNMutableContact
        ContactsTools.applyUpdatedContactName("张大明", to: copy2, existing: contact)
        XCTAssertEqual(copy2.familyName, "张")
        XCTAssertEqual(copy2.givenName, "大明")

        let copy3 = contact.mutableCopy() as! CNMutableContact
        ContactsTools.applyUpdatedContactName("李四", to: copy3, existing: contact)
        XCTAssertEqual(copy3.familyName, "")
        XCTAssertEqual(copy3.givenName, "李四")

        // 无姓名回退优先级：nickname → organizationName → 未命名联系人
        let nickOnly = CNMutableContact()
        nickOnly.nickname = "小飞"
        XCTAssertEqual(ContactsTools.formattedContactName(nickOnly), "小飞")
        let emptyContact = CNMutableContact()
        XCTAssertEqual(ContactsTools.formattedContactName(emptyContact), "未命名联系人")

        // 入参缺失校验与权限拒绝分支
        let noName = try await ToolRegistry.shared.executeCanonical(name: "contacts-upsert", args: ["phone": "13800138000"])
        XCTAssertFalse(noName.success)
        XCTAssertEqual(noName.errorCode, "NAME_MISSING")

        let noSearchQuery = try await ToolRegistry.shared.executeCanonical(name: "contacts-search", args: [:])
        XCTAssertFalse(noSearchQuery.success)
        XCTAssertEqual(noSearchQuery.errorCode, "CONTACTS_QUERY_MISSING")

        let punctuationOnlyDelete = try await ToolRegistry.shared.executeCanonical(name: "contacts-delete", args: ["name": "？！，。"])
        XCTAssertFalse(punctuationOnlyDelete.success)
        XCTAssertEqual(punctuationOnlyDelete.errorCode, "CONTACTS_QUERY_MISSING")

        ToolRegistry.shared.permissionRequestOverride = { _ in false }
        for (toolName, args) in [
            ("contacts-upsert", ["name": "张三"] as [String: Any]),
            ("contacts-search", ["query": "张三"]),
            ("contacts-delete", ["name": "张三"])
        ] {
            let res = try await ToolRegistry.shared.executeCanonical(name: toolName, args: args)
            XCTAssertFalse(res.success)
            XCTAssertEqual(res.errorCode, "CONTACTS_PERMISSION_DENIED", "Failed for \(toolName)")
        }
    }

    // MARK: - 5. Health 指标/时间范围解析回归、格式化、建议与无权限分支

    func testHealthMetricRangeParsingRegressionFormattingAdviceAndAuthDenied() async throws {
        // HealthMetric 中英日别名解析
        XCTAssertEqual(HealthTools.HealthMetric(rawValue: "steps"), .steps)
        XCTAssertEqual(HealthTools.HealthMetric(rawValue: "今天步数"), .steps)
        XCTAssertEqual(HealthTools.HealthMetric(rawValue: "distance"), .distance)
        XCTAssertEqual(HealthTools.HealthMetric(rawValue: "active-energy"), .activeEnergy)
        XCTAssertEqual(HealthTools.HealthMetric(rawValue: "睡眠"), .sleep)
        XCTAssertEqual(HealthTools.HealthMetric(rawValue: "workout"), .workout)
        XCTAssertEqual(HealthTools.HealthMetric(rawValue: "HRV"), .hrv)
        XCTAssertEqual(HealthTools.HealthMetric(rawValue: "静息心率"), .restingHeartRate)
        XCTAssertEqual(HealthTools.HealthMetric(rawValue: "heart_rate"), .heartRate)
        XCTAssertEqual(HealthTools.HealthMetric(rawValue: "体重"), .weight)
        XCTAssertEqual(HealthTools.HealthMetric(rawValue: "健康报告"), .report)
        XCTAssertEqual(HealthTools.HealthMetric(rawValue: "activity"), .activity)
        XCTAssertEqual(HealthTools.HealthMetric(rawValue: "blood_glucose"), .unsupported("blood_glucose"))

        // 回归测试：HealthRange 优先级（"最近一次" → .latest，"最近一周" → .week，"最近一个月" → .month，"最近几天" → .lastNDays，"最近" → .recent）
        XCTAssertEqual(HealthTools.HealthRange(rawValue: "最近一次"), .latest)
        XCTAssertEqual(HealthTools.HealthRange(rawValue: "最近一周"), .week)
        XCTAssertEqual(HealthTools.HealthRange(rawValue: "最近一个月"), .month)
        XCTAssertEqual(HealthTools.HealthRange(rawValue: "最近几天"), .lastNDays)
        XCTAssertEqual(HealthTools.HealthRange(rawValue: "last_n_days"), .lastNDays)
        XCTAssertEqual(HealthTools.HealthRange(rawValue: "最近"), .recent)
        XCTAssertEqual(HealthTools.HealthRange(rawValue: "昨晚"), .lastNight)
        XCTAssertEqual(HealthTools.HealthRange(rawValue: "昨天"), .yesterday)
        XCTAssertEqual(HealthTools.HealthRange(rawValue: "今天"), .today)
        XCTAssertEqual(HealthTools.HealthRange(rawValue: ""), .unspecified)
        XCTAssertTrue(HealthTools.HealthRange.week.isMultiDay)
        XCTAssertFalse(HealthTools.HealthRange.latest.isMultiDay)

        // 天数边界钳制与格式化
        XCTAssertEqual(HealthTools.healthDays(from: ["days": 200], defaultValue: 7, maximum: 90), 90)
        XCTAssertEqual(HealthTools.healthDays(from: ["days": -5], defaultValue: 7, maximum: 90), 1)
        XCTAssertEqual(HealthTools.healthDays(from: ["days": " 14 "], defaultValue: 7, maximum: 90), 14)
        XCTAssertEqual(HealthTools.healthDays(from: [:], defaultValue: 7, maximum: 90), 7)

        XCTAssertEqual(HealthTools.minutesText(45), "45 分钟")
        XCTAssertEqual(HealthTools.minutesText(125), "2 小时 5 分钟")
        XCTAssertEqual(HealthTools.roundedOneDecimal(3.46), 3.5)
        XCTAssertEqual(HealthTools.formatOneDecimal(3.5), "3.5")

        // 睡眠总时长统计（含 asleep / core / deep / REM，排除 inBed / awake / unknown）
        let asleepTotal = HealthTools.totalAsleepMinutes(in: [
            (stage: "inBed", minutes: 30),
            (stage: "asleep", minutes: 60),
            (stage: "core", minutes: 180),
            (stage: "deep", minutes: 90),
            (stage: "REM", minutes: 80),
            (stage: "awake", minutes: 20),
            (stage: "unknown", minutes: 15)
        ])
        XCTAssertEqual(asleepTotal, 410)

        // 健康建议优先级：低步数 > 少睡眠 > 零运动 > 良好
        XCTAssertTrue(HealthTools.healthRangeAdvice(stepAverage: 2000, sleepAverage: 300, workoutCount: 0).contains("步数偏少"))
        XCTAssertTrue(HealthTools.healthRangeAdvice(stepAverage: 6000, sleepAverage: 300, workoutCount: 0).contains("睡眠时长偏少"))
        XCTAssertTrue(HealthTools.healthRangeAdvice(stepAverage: 6000, sleepAverage: 450, workoutCount: 0).contains("低强度训练"))
        XCTAssertTrue(HealthTools.healthRangeAdvice(stepAverage: 9000, sleepAverage: 450, workoutCount: 3).contains("整体节奏可以"))

        XCTAssertTrue(HealthTools.singleDayStepsSummary(periodZh: "今天", periodEn: "Today", periodJa: "今日", steps: 1500).contains("偏少"))
        XCTAssertTrue(HealthTools.stepsRangeSummary(days: 7, total: 63000, average: 9000).contains("不错"))
        XCTAssertEqual(HealthTools.workoutActivityName(.running), "跑步")
        XCTAssertEqual(HealthTools.workoutActivityName(.highIntensityIntervalTraining), "HIIT")
        XCTAssertEqual(HealthTools.workoutActivityName(.archery), "其他运动")

        // isHealthNoDataError 判定
        XCTAssertTrue(HealthTools.isHealthNoDataError(NSError(domain: HKErrorDomain, code: HKError.Code.errorNoData.rawValue)))
        XCTAssertTrue(HealthTools.isHealthNoDataError(NSError(domain: "X", code: 1, userInfo: [NSLocalizedDescriptionKey: "No data available for predicate"])))
        XCTAssertFalse(HealthTools.isHealthNoDataError(NSError(domain: "X", code: 1, userInfo: [NSLocalizedDescriptionKey: "Permission denied"])))

        // healthSuccess / healthEmpty / healthFailure PhoneGround 结构校验
        let emptyRes = HealthTools.healthEmpty(summary: "今天暂无步数", extras: ["steps": 0])
        XCTAssertTrue(emptyRes.success)
        let emptyData = try XCTUnwrap(emptyRes.detail.data(using: .utf8))
        let emptyJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: emptyData) as? [String: Any])
        let pack = try XCTUnwrap(emptyJSON["evidence_pack"] as? [String: Any])
        XCTAssertEqual(pack["sufficiency"] as? String, "empty")

        // 不支持指标、缺少 days 与授权失败分支（无 TCC 弹窗）
        let unsupported = try await ToolRegistry.shared.executeCanonical(name: "health-query", args: ["metric": "vitamin_c"])
        XCTAssertFalse(unsupported.success)
        XCTAssertEqual(unsupported.errorCode, "HEALTH_QUERY_UNSUPPORTED_METRIC")

        let missingDays = try await HealthTools.stepsRangeCanonical([:])
        XCTAssertFalse(missingDays.success)
        XCTAssertEqual(missingDays.errorCode, "DAYS_MISSING")

        HealthTools.readAuthorizationOverride = { _ in "设备不支持 HealthKit" }
        let deniedSummary = try await ToolRegistry.shared.executeCanonical(name: "health-activity-summary", args: [:])
        XCTAssertFalse(deniedSummary.success)
        XCTAssertEqual(deniedSummary.errorCode, "HEALTH_ACTIVITY_READ_FAILED")

        let deniedSteps = try await ToolRegistry.shared.executeCanonical(name: "health-query", args: ["metric": "steps"])
        XCTAssertFalse(deniedSteps.success)
        XCTAssertEqual(deniedSteps.errorCode, "HEALTH_STEPS_READ_FAILED")

        let deniedReport = try await ToolRegistry.shared.executeCanonical(name: "health-report", args: ["days": 7])
        XCTAssertFalse(deniedReport.success)
        XCTAssertEqual(deniedReport.errorCode, "HEALTH_REPORT_READ_FAILED")
    }

    // MARK: - 6. Clipboard 文本预览截断、五类快照格式化与读写工具闭环

    func testClipboardPreviewFormattingAndReadWriteToolsWithoutSystemPasteboard() async throws {
        XCTAssertNil(ClipboardTools.textPreview(from: "   \n  "))
        let shortPreview = try XCTUnwrap(ClipboardTools.textPreview(from: "  hello  ", maxCharacters: 10))
        XCTAssertEqual(shortPreview.preview, "hello")
        XCTAssertFalse(shortPreview.truncated)

        let longPreview = try XCTUnwrap(ClipboardTools.textPreview(from: "abcdefghij", maxCharacters: 4))
        XCTAssertEqual(longPreview.preview, "abcd")
        XCTAssertTrue(longPreview.truncated)

        // 通过注入 override 测试五种快照经由 ToolRegistry 的完整输出
        let snapshots: [(ClipboardSnapshot, String)] = [
            (.empty, "剪贴板当前为空"),
            (.text(preview: "测试文本", truncated: false), "剪贴板里是：测试文本"),
            (.text(preview: "长文本", truncated: true), "已截断显示"),
            (.url(preview: "https://apple.com", truncated: false), "剪贴板里是这个链接：https://apple.com"),
            (.image(itemCount: 1), "剪贴板里是一张图片"),
            (.unsupported(itemCount: 3), "3 项非文本内容")
        ]
        for (snapshot, expectedSubstring) in snapshots {
            ClipboardTools.readSnapshotOverride = { _ in snapshot }
            let result = try await ToolRegistry.shared.executeCanonical(name: "clipboard-read", args: [:])
            XCTAssertTrue(result.success)
            XCTAssertTrue(result.summary.contains(expectedSubstring), "Expected '\(expectedSubstring)' in '\(result.summary)'")
        }

        // clipboard-write：缺少 text 报错；提供 text 写入 override 并返回 copied_length
        let missingText = try await ToolRegistry.shared.executeCanonical(name: "clipboard-write", args: [:])
        XCTAssertFalse(missingText.success)
        XCTAssertTrue(missingText.detail.contains("缺少 text 参数"))

        let written = LockedBox<String?>(nil)
        ClipboardTools.writeStringOverride = { text in written.value = text }
        let writeOK = try await ToolRegistry.shared.executeCanonical(name: "clipboard-write", args: ["text": "PhoneClaw复制测试"])
        XCTAssertTrue(writeOK.success)
        XCTAssertEqual(written.value, "PhoneClaw复制测试")
        XCTAssertTrue(writeOK.detail.contains("\"copied_length\":13"))
    }

    // MARK: - 7. 对抗复审回归：实体单次解码、uddg 协议拦截、负数/非有限边界防崩与健康/号码解析修复

    func testAdversarialEdgeCasesForWebTextCalendarClipboardContactsAndHealth() {
        // 1) WebTools.htmlDecode 确定性单次解码，严禁二次解码 &amp;lt; / &amp;#65;
        for _ in 0..<20 {
            XCTAssertEqual(WebTools.htmlDecode("&amp;lt; &amp;#65; &amp;amp;"), "&lt; &#65; &amp;")
        }

        // 2) DuckDuckGo uddg 解包必须校验目标 scheme 且精确匹配 duckduckgo.com 域名
        XCTAssertNil(WebTools.normalizeSearchResultURL("/l/?uddg=javascript%3Aalert(1)"))
        XCTAssertNil(WebTools.normalizeSearchResultURL("/l/?uddg=file%3A%2F%2F%2Fetc%2Fpasswd"))
        XCTAssertEqual(
            WebTools.normalizeSearchResultURL("https://notduckduckgo.com/?uddg=https%3A%2F%2Fswift.org"),
            "https://notduckduckgo.com/?uddg=https%3A%2F%2Fswift.org"
        )

        // 3) 负数/零/非有限边界防崩溃（WebTools.clippedText / clampedInt、CalendarTools.boundedInt、ClipboardTools.textPreview）
        let zeroClip = WebTools.clippedText("hello", maxCharacters: 0)
        XCTAssertEqual(zeroClip.text, "")
        XCTAssertTrue(zeroClip.truncated)
        let negClip = WebTools.clippedText("hello", maxCharacters: -5)
        XCTAssertEqual(negClip.text, "")
        XCTAssertTrue(negClip.truncated)
        let negEmptyClip = WebTools.clippedText("", maxCharacters: -5)
        XCTAssertEqual(negEmptyClip.text, "")
        XCTAssertFalse(negEmptyClip.truncated)

        XCTAssertEqual(WebTools.clampedInt(Double.nan, defaultValue: 5, minValue: 1, maxValue: 20), 5)
        XCTAssertEqual(WebTools.clampedInt(Double.infinity, defaultValue: 5, minValue: 1, maxValue: 20), 20)
        XCTAssertEqual(WebTools.clampedInt(-Double.infinity, defaultValue: 5, minValue: 1, maxValue: 20), 1)
        XCTAssertEqual(WebTools.clampedInt(1e30, defaultValue: 5, minValue: 1, maxValue: 20), 20)

        XCTAssertEqual(CalendarTools.boundedInt(Double.nan, defaultValue: 20, min: 1, max: 50), 20)
        XCTAssertEqual(CalendarTools.boundedInt(Double.infinity, defaultValue: 20, min: 1, max: 50), 50)
        XCTAssertEqual(CalendarTools.boundedInt(-Double.infinity, defaultValue: 20, min: 1, max: 50), 1)
        XCTAssertEqual(CalendarTools.boundedInt(true, defaultValue: 20, min: 1, max: 50), 20)

        XCTAssertNil(ClipboardTools.textPreview(from: "hello", maxCharacters: 0))
        XCTAssertNil(ClipboardTools.textPreview(from: "hello", maxCharacters: -3))

        // 4) ContactsTools.displayPhoneNumber 不得将无 "+" 的美国 11 位号（如 1-212-...）误排为中国手机号
        XCTAssertEqual(ContactsTools.displayPhoneNumber("1-212-555-0199"), "1-212-555-0199")
        XCTAssertEqual(ContactsTools.displayPhoneNumber("13912345678"), "139-1234-5678")

        // 5) HealthMetric 不得将 "活动能量"/"活動エネルギー"/"运动步数"/"运动距离" 误吞为 .activity
        XCTAssertEqual(HealthTools.HealthMetric(rawValue: "活动能量"), .activeEnergy)
        XCTAssertEqual(HealthTools.HealthMetric(rawValue: "活动卡路里"), .activeEnergy)
        XCTAssertEqual(HealthTools.HealthMetric(rawValue: "活動エネルギー"), .activeEnergy)
        XCTAssertEqual(HealthTools.HealthMetric(rawValue: "运动步数"), .steps)
        XCTAssertEqual(HealthTools.HealthMetric(rawValue: "运动距离"), .distance)
        XCTAssertEqual(HealthTools.HealthMetric(rawValue: "今日活动"), .activity)

        // 6) HealthRange 识别明确天数表达式（"最近7天"/"过去14天"/"last 7 days"）为 .lastNDays
        XCTAssertEqual(HealthTools.HealthRange(rawValue: "最近7天"), .lastNDays)
        XCTAssertEqual(HealthTools.HealthRange(rawValue: "过去14天"), .lastNDays)
        XCTAssertEqual(HealthTools.HealthRange(rawValue: "last 7 days"), .lastNDays)
        XCTAssertEqual(HealthTools.HealthRange(rawValue: "past 30 days"), .lastNDays)

        // 7) HealthQueryRequest 对空字符串/非法字符串/布尔型 days 不误标 hasExplicitDays
        XCTAssertFalse(HealthTools.HealthQueryRequest(args: ["days": ""]).hasExplicitDays)
        XCTAssertFalse(HealthTools.HealthQueryRequest(args: ["days": "abc"]).hasExplicitDays)
        XCTAssertFalse(HealthTools.HealthQueryRequest(args: ["days": true]).hasExplicitDays)
        let explicitReq = HealthTools.HealthQueryRequest(args: ["days": "14"])
        XCTAssertTrue(explicitReq.hasExplicitDays)
        XCTAssertEqual(explicitReq.days, 14)
    }

    func testContactsUpsertOmitsNotesWithoutRestrictedEntitlement() async throws {
        var addedContact: CNMutableContact?
        let previousPermissionOverride = ToolRegistry.shared.permissionRequestOverride
        ToolRegistry.shared.permissionRequestOverride = { _ in true }
        ContactsTools.storeOverride = ContactsTools.StoreOverride(
            contactsByPhone: { _ in [] },
            contactsByIdentifier: { _ in [] },
            allContacts: { [] },
            addContact: { contact in addedContact = contact },
            updateContact: { _ in XCTFail("Expected addContact, not updateContact") },
            deleteContact: { _ in }
        )
        defer {
            ContactsTools.storeOverride = nil
            ToolRegistry.shared.permissionRequestOverride = previousPermissionOverride
        }

        let result = try await ContactsTools.upsertCanonical([
            "name": "Alex Chen",
            "phone": "13800138000",
            "company": "PhoneClaw",
            "notes": "VIP client"
        ])

        XCTAssertTrue(result.success)
        let saved = try XCTUnwrap(addedContact)
        XCTAssertEqual(saved.givenName, "Alex Chen")
        XCTAssertEqual(saved.organizationName, "PhoneClaw")
        XCTAssertEqual(saved.note, "", "Must not mutate CNMutableContact.note without com.apple.developer.contacts.notes entitlement")

        let data = try XCTUnwrap(result.detail.data(using: .utf8))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["notes"] as? String, "")
        XCTAssertEqual(json["notes_omitted"] as? Bool, true)
    }
}
