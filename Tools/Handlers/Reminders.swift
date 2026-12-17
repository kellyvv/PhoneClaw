import EventKit
import Foundation
import PhoneClawCore

enum RemindersTools {
    private static let remindersContract = PhoneGroundToolContract(
        evidenceTypes: [.reminders],
        answerContract: .none,
        freshness: .userScopedData
    )

    static func register(into registry: ToolRegistry) {

        // ── reminders-create ──
        registry.register(RegisteredTool(
            name: "reminders-create",
            description: tr(
                "创建新的提醒事项，可写入标题、到期时间和备注",
                "Create a new reminder with title, due time, and notes.",
                "新しいリマインダーを作成し、タイトル・期限日時・メモを保存します。"
            ),
            // 设计原则: SKILL/TOOL 契约按最低能力的模型 (E2B 2B) 来. 不要求 LLM 把
            // 中文相对时间转成 ISO 8601 — handler 自己解析任何合理时间表达式.
            parameters: tr(
                "title: 提醒标题, due: 到期时间（可选, 支持 ISO 8601 / 中文相对时间如\"今晚八点\" / 中文绝对时间如\"5月3日15:00\"）, notes: 备注（可选）",
                "title: reminder title, due: due time (optional, supports ISO 8601 or natural language like \"tonight 8pm\" / \"May 3 15:00\"), notes: notes (optional)",
                "title: リマインダーのタイトル, due: 期限日時（任意、ISO 8601 または「今夜8時」「5月3日15:00」などの自然言語に対応）, notes: メモ（任意）"
            ),
            phoneGroundContract: remindersContract,
            requiredParameters: ["title"],
            execute: { args in
                try await createReminderCanonical(args).detail
            },
            executeCanonical: { args in
                try await createReminderCanonical(args)
            }
        ))
    }

    // MARK: - Testing Hook

    #if os(iOS)
    /// Thin store override for simulator white-box tests (never enabled in production).
    struct StoreOverride: Sendable {
        var hasWritableList: @Sendable () throws -> Bool
        var saveReminder: @Sendable (_ title: String, _ due: Date, _ dueComponents: DateComponents, _ notes: String?) throws -> String
    }

    private static let storeOverrideLock = NSLock()
    private static var _storeOverride: StoreOverride?
    static var storeOverride: StoreOverride? {
        get { storeOverrideLock.withLock { _storeOverride } }
        set { storeOverrideLock.withLock { _storeOverride = newValue } }
    }
    #endif

    // MARK: - Private Helpers

    private static func writableReminderCalendar() -> EKCalendar? {
        if let calendar = SystemStores.event.defaultCalendarForNewReminders(),
           calendar.allowsContentModifications {
            return calendar
        }

        return SystemStores.event.calendars(for: .reminder)
            .first(where: \.allowsContentModifications)
    }

    static func newReminderListTitle() -> String {
        tr("PhoneClaw 提醒事项", "PhoneClaw Reminders", "PhoneClaw リマインダー")
    }

    private static func reminderCalendarCreationSources() -> [EKSource] {
        let existingReminderSources = Set(
            SystemStores.event.calendars(for: .reminder)
                .map(\.source.sourceIdentifier)
        )

        func priority(for source: EKSource) -> Int? {
            switch source.sourceType {
            case .local:
                return existingReminderSources.contains(source.sourceIdentifier) ? 0 : 1
            case .mobileMe:
                return existingReminderSources.contains(source.sourceIdentifier) ? 2 : 3
            case .calDAV:
                return existingReminderSources.contains(source.sourceIdentifier) ? 4 : 5
            case .exchange:
                return existingReminderSources.contains(source.sourceIdentifier) ? 6 : 7
            case .subscribed, .birthdays:
                return nil
            @unknown default:
                return existingReminderSources.contains(source.sourceIdentifier) ? 8 : 9
            }
        }

        let prioritizedSources: [(priority: Int, source: EKSource)] = SystemStores.event.sources.compactMap { source -> (priority: Int, source: EKSource)? in
            guard let priority = priority(for: source) else { return nil }
            return (priority, source)
        }

        return prioritizedSources
            .sorted { lhs, rhs in
                if lhs.priority == rhs.priority {
                    return lhs.source.title.localizedCaseInsensitiveCompare(rhs.source.title) == .orderedAscending
                }
                return lhs.priority < rhs.priority
            }
            .map(\.source)
    }

    private static func ensureWritableReminderCalendar() throws -> EKCalendar? {
        if let calendar = writableReminderCalendar() {
            return calendar
        }

        var lastError: Error?
        for source in reminderCalendarCreationSources() {
            let reminderList = EKCalendar(for: .reminder, eventStore: SystemStores.event)
            reminderList.title = newReminderListTitle()
            reminderList.source = source

            do {
                try SystemStores.event.saveCalendar(reminderList, commit: true)
                if reminderList.allowsContentModifications {
                    return reminderList
                }
                if let saved = SystemStores.event.calendar(withIdentifier: reminderList.calendarIdentifier),
                   saved.allowsContentModifications {
                    return saved
                }
            } catch {
                lastError = error
            }
        }

        if let lastError {
            throw lastError
        }

        return nil
    }

    static func reminderDateComponents(from date: Date) -> DateComponents {
        Calendar.current.dateComponents(
            in: .current,
            from: date
        )
    }

    // 约定:
    // - 业务失败不抛出, 统一返回 CanonicalToolResult(success: false, ...)
    // - 系统失败才 throw, 由上层 ToolChain / Planner 的 catch 统一兜底
    static func createReminderCanonical(_ args: [String: Any]) async throws -> CanonicalToolResult {
        guard let rawTitle = args["title"] as? String else {
            return reminderFailure(
                summary: tr(
                    "提醒您做什么呢?",
                    "What would you like to be reminded of?",
                    "何をリマインドしますか?"
                ),
                detail: tr(
                    "缺少 title 参数",
                    "Missing title parameter.",
                    "title パラメータがありません。"
                ),
                errorCode: "TITLE_MISSING"
            )
        }
        let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            return reminderFailure(
                summary: tr(
                    "提醒您做什么呢?",
                    "What would you like to be reminded of?",
                    "何をリマインドしますか?"
                ),
                detail: tr(
                    "缺少 title 参数",
                    "Missing title parameter.",
                    "title パラメータがありません。"
                ),
                errorCode: "TITLE_MISSING"
            )
        }

        let dueRaw = (args["due"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let dueRaw, !dueRaw.isEmpty,
              let parsed = parseToolDateTimeDetailed(dueRaw) else {
            return reminderFailure(
                summary: tr(
                    "什么时候提醒您? 例如\"今晚八点\"或\"明天上午10点\"",
                    "When should I remind you? For example \"tonight 8pm\" or \"tomorrow 10am\".",
                    "いつリマインドしますか? 例：「今夜8時」または「明日の午前10時」"
                ),
                detail: tr(
                    "提醒事项必须给具体时间, 你想几点提醒呢? 例如\"今晚八点\"或\"明天上午10点\"",
                    "A reminder needs a specific time. When should it fire? For example \"tonight 8pm\" or \"tomorrow 10am\".",
                    "リマインダーには具体的な時刻が必要です。何時に通知しますか? 例：「今夜8時」または「明日の午前10時」"
                ),
                errorCode: "DUE_MISSING"
            )
        }
        guard parsed.hasExplicitTime else {
            return reminderFailure(
                summary: tr(
                    "你想几点提醒呢? 例如\"\(dueRaw)上午10点\"",
                    "What time would you like? For example \"\(dueRaw) 10am\".",
                    "何時にリマインドしますか? 例：「\(dueRaw)の午前10時」"
                ),
                detail: tr(
                    "你说的\u{201C}\(dueRaw)\u{201D}没指定具体时间, 想几点提醒呢? 例如\"\(dueRaw)上午10点\"",
                    "\u{201C}\(dueRaw)\u{201D} didn't include a time of day. What time would you like? For example \"\(dueRaw) 10am\".",
                    "\u{201C}\(dueRaw)\u{201D}には具体的な時刻が含まれていません。何時にしますか? 例：「\(dueRaw)の午前10時」"
                ),
                errorCode: "DUE_TIME_MISSING"
            )
        }

        let dueDate = parsed.date
        let notes = (args["notes"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        #if !os(iOS)
        let summary = tr(
            "已设置：\(title)，\(displayDateTimeString(from: dueDate))。",
            "Set: \(title), \(displayDateTimeString(from: dueDate)).",
            "設定しました：\(title)、\(displayDateTimeString(from: dueDate))。"
        )
        let detail = successPayload(
            result: summary,
            extras: [
                "calendarItemId": "mock-mac-\(UUID().uuidString)",
                "title": title,
                "due": iso8601String(from: dueDate),
                "notes": notes ?? "",
                "_macMock": true
            ]
        )
        return CanonicalToolResult(success: true, summary: summary, detail: detail)
        #else
        guard try await ToolRegistry.shared.requestAccess(for: .reminders) else {
            return reminderFailure(
                summary: tr(
                    "请先在系统设置里允许提醒事项权限。",
                    "Please grant Reminders permission in System Settings first.",
                    "先にシステム設定でリマインダーの権限を許可してください。"
                ),
                detail: tr(
                    "未获得提醒事项权限",
                    "Reminders permission not granted.",
                    "リマインダーの権限がありません。"
                ),
                errorCode: "REMINDERS_PERMISSION_DENIED"
            )
        }

        let calendarItemId: String
        if let override = storeOverride {
            guard try override.hasWritableList() else {
                return reminderFailure(
                    summary: tr(
                        "当前没有可写的提醒列表，请先在系统提醒事项 App 中启用或创建一个列表。",
                        "No writable reminder list is available. Please enable or create one in the system Reminders app first.",
                        "書き込み可能なリマインダーリストがありません。先に標準の「リマインダー」アプリでリストを有効化または作成してください。"
                    ),
                    detail: tr(
                        "没有可用于新建提醒事项的可写列表，且无法自动创建提醒列表，请先在系统提醒事项 App 中启用或创建一个列表",
                        "No writable list is available for creating reminders, and automatic list creation failed. Please enable or create a list in the system Reminders app first.",
                        "リマインダーを作成するための書き込み可能なリストがなく、自動作成にも失敗しました。先に標準の「リマインダー」アプリでリストを有効化または作成してください。"
                    ),
                    errorCode: "REMINDERS_NO_WRITABLE_LIST"
                )
            }
            let dueComponents = reminderDateComponents(from: dueDate)
            calendarItemId = try override.saveReminder(title, dueDate, dueComponents, notes)
        } else {
            guard let calendar = try ensureWritableReminderCalendar() else {
                return reminderFailure(
                    summary: tr(
                        "当前没有可写的提醒列表，请先在系统提醒事项 App 中启用或创建一个列表。",
                        "No writable reminder list is available. Please enable or create one in the system Reminders app first.",
                        "書き込み可能なリマインダーリストがありません。先に標準の「リマインダー」アプリでリストを有効化または作成してください。"
                    ),
                    detail: tr(
                        "没有可用于新建提醒事项的可写列表，且无法自动创建提醒列表，请先在系统提醒事项 App 中启用或创建一个列表",
                        "No writable list is available for creating reminders, and automatic list creation failed. Please enable or create a list in the system Reminders app first.",
                        "リマインダーを作成するための書き込み可能なリストがなく、自動作成にも失敗しました。先に標準の「リマインダー」アプリでリストを有効化または作成してください。"
                    ),
                    errorCode: "REMINDERS_NO_WRITABLE_LIST"
                )
            }

            let reminder = EKReminder(eventStore: SystemStores.event)
            reminder.calendar = calendar
            reminder.title = title
            reminder.dueDateComponents = reminderDateComponents(from: dueDate)
            reminder.addAlarm(EKAlarm(absoluteDate: dueDate))
            if let notes, !notes.isEmpty {
                reminder.notes = notes
            }

            try SystemStores.event.save(reminder, commit: true)
            calendarItemId = reminder.calendarItemIdentifier
        }

        let summary = tr(
            "已设置：\(title)，\(displayDateTimeString(from: dueDate))。",
            "Set: \(title), \(displayDateTimeString(from: dueDate)).",
            "設定しました：\(title)、\(displayDateTimeString(from: dueDate))。"
        )
        let detail = successPayload(
            result: summary,
            extras: [
                "calendarItemId": calendarItemId,
                "title": title,
                "due": iso8601String(from: dueDate),
                "notes": notes ?? ""
            ]
        )
        return CanonicalToolResult(success: true, summary: summary, detail: detail)
        #endif
    }

    static func reminderFailure(
        summary: String,
        detail: String,
        errorCode: String
    ) -> CanonicalToolResult {
        CanonicalToolResult(
            success: false,
            summary: summary,
            detail: failurePayload(error: detail, extras: ["error_code": errorCode]),
            errorCode: errorCode
        )
    }
}
