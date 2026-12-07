import Foundation

// MARK: - 全仓核心 UserDefaults 持久化键名目录

/// 集中管理客户端与桌面网关的核心 `UserDefaults` 键名，防止跨模块重构时发生字符串漂移。
public enum PhoneClawDefaultsKeys: Sendable {
    public static let selectedModelID = "PhoneClaw.selectedModelID"
    public static let enableThinking = "PhoneClaw.enableThinking"
    public static let preferredBackend = "PhoneClaw.preferredBackend"
    public static let preferredBackendDefaultGPUMigration = "PhoneClaw.preferredBackendDefaultGPU.v1"
    public static let enableSpeculativeDecoding = "PhoneClaw.enableSpeculativeDecoding"
    public static let currentSessionID = "PhoneClaw.currentSessionID"
    public static let appLanguage = "PhoneClaw.appLanguage"
    public static let disabledSkillIDs = "PhoneClaw.disabledSkillIDs"
    public static let enabledSkillIDs = "PhoneClaw.enabledSkillIDs"
    public static let coreMLV46Cleanup = "PhoneClaw.coreMLV46Cleanup.v1"
    public static let remoteBindings = "PhoneClaw.remote.bindings"
    public static let gatewayMacID = "PhoneClaw.gateway.macID"
    public static let gatewayProviders = "PhoneClaw.gateway.providers"
}

// MARK: - 应用启动引导时序编排器

public enum AppStartupPhase: String, Equatable, Sendable {
    case bootstrapRuntime
    case registerBackgroundContinuation
    case installDownloadLogger
}

/// 进程级启动编排器：强制保障 GPU 加速器预加载早于灵动岛后台续期注册与下载日志挂载。
public enum AppStartupOrchestrator {
    @discardableResult
    public static func run(
        bootstrapRuntime: () -> Void,
        registerBackgroundContinuation: () -> Void,
        installDownloadLogger: () -> Void
    ) -> [AppStartupPhase] {
        var phases: [AppStartupPhase] = []
        bootstrapRuntime()
        phases.append(.bootstrapRuntime)

        registerBackgroundContinuation()
        phases.append(.registerBackgroundContinuation)

        installDownloadLogger()
        phases.append(.installDownloadLogger)
        return phases
    }
}

// MARK: - 破坏性工具批量意图与消歧纯逻辑守卫

public enum DestructiveIntentGuard: Sendable {
    /// 识别中/英/日自然语言或工具参数名粘连中的批量破坏意图。
    public static func looksLikeBulkDestructiveIntent(_ userQuestion: String) -> Bool {
        let normalized = userQuestion
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return false }

        let cjkAndJapaneseBulkMarkers = [
            // 简体与繁体中文批量破坏意图词
            "全部", "所有", "全都", "全删", "全刪",
            "都删", "都刪", "都删除", "都刪除", "都移除",
            "两个都", "兩個都", "一起删", "一起刪", "一起删除", "一起刪除",
            "批量", "清空",
            // 日语批量破坏意图词
            "すべて", "全て", "全員", "全件", "一括", "両方", "まとめて"
        ]
        if cjkAndJapaneseBulkMarkers.contains(where: { normalized.contains($0) }) {
            return true
        }

        // 使用纯 ASCII 字母边界而非 ICU \b：
        // 既避免误伤 "Delete Sally" / "delete call reminder" / "bother"，
        // 又能精准拦截中英粘连（"把all联系人干掉"、"把both提醒删掉"）及下划线粘连（"delete_all"）。
        let englishBulkPattern = #"(?<![a-z])(all|both|every|everyone|everything)(?![a-z])"#
        guard let regex = try? NSRegularExpression(
            pattern: englishBulkPattern,
            options: [.caseInsensitive]
        ) else {
            return false
        }
        let range = NSRange(normalized.startIndex..., in: normalized)
        return regex.firstMatch(in: normalized, options: [], range: range) != nil
    }

    public static func destructiveTargetNeedsDisambiguation(_ arguments: [String: Any]) -> Bool {
        let uniqueKeys = ["identifier", "id", "phone", "email", "url", "path"]
        if uniqueKeys.contains(where: { key in
            guard let raw = arguments[key] else { return false }
            return !"\(raw)".trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) {
            return false
        }

        let ambiguousKeys = ["name", "query", "title", "text"]
        return ambiguousKeys.contains { key in
            guard let raw = arguments[key] else { return false }
            return !"\(raw)".trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    public static func truthyArgument(_ value: Any?) -> Bool {
        if let bool = value as? Bool {
            return bool
        }
        if let string = value as? String {
            switch string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "1", "true", "yes", "on", "all":
                return true
            default:
                return false
            }
        }
        if let number = value as? NSNumber {
            return number.boolValue
        }
        return false
    }
}

// MARK: - 跨平台会话持久化数据模型

public struct ChatImageAttachment: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let data: Data

    public init(id: UUID = UUID(), data: Data) {
        self.id = id
        self.data = data
    }
}

public struct ChatAudioAttachment: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let wavData: Data
    public let duration: TimeInterval
    public let sampleRate: Double
    public let waveform: [Float]

    public init(
        id: UUID = UUID(),
        wavData: Data,
        duration: TimeInterval,
        sampleRate: Double,
        waveform: [Float]
    ) {
        self.id = id
        self.wavData = wavData
        self.duration = duration
        self.sampleRate = sampleRate
        self.waveform = waveform
    }
}

public struct ChatMessage: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var role: Role
    public var content: String
    public var images: [ChatImageAttachment]
    public var audios: [ChatAudioAttachment]
    public let timestamp: Date
    public var skillName: String?
    public var skillResultKind: SkillResultKind?

    public init(
        id: UUID = UUID(),
        role: Role,
        content: String,
        images: [ChatImageAttachment] = [],
        audios: [ChatAudioAttachment] = [],
        timestamp: Date = Date(),
        skillName: String? = nil,
        skillResultKind: SkillResultKind? = nil
    ) {
        self.id = id
        self.role = role
        self.content = content
        self.images = images
        self.audios = audios
        self.timestamp = timestamp
        self.skillName = skillName
        self.skillResultKind = skillResultKind
    }

    public mutating func update(content: String) {
        guard self.content != content else { return }
        self.content = content
    }

    public mutating func update(role: Role, content: String, skillName: String? = nil) {
        self.role = role
        self.content = content
        self.skillName = skillName
    }

    public enum Role: String, Codable, Sendable {
        case user, assistant, system, skillResult
    }

    public enum SkillResultKind: String, Codable, Sendable {
        case skillInstructions
        case toolExecution
        case generatedContent
    }
}

public struct ChatSessionSummary: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var title: String
    public var preview: String
    public var updatedAt: Date

    public init(id: UUID, title: String, preview: String, updatedAt: Date) {
        self.id = id
        self.title = title
        self.preview = preview
        self.updatedAt = updatedAt
    }
}

public struct ChatSessionRecord: Codable, Equatable, Sendable {
    public let id: UUID
    public var title: String
    public var preview: String
    public var updatedAt: Date
    public var messages: [ChatMessage]

    public init(
        id: UUID,
        title: String,
        preview: String,
        updatedAt: Date,
        messages: [ChatMessage]
    ) {
        self.id = id
        self.title = title
        self.preview = preview
        self.updatedAt = updatedAt
        self.messages = messages
    }
}

// MARK: - 可注入目录与 UserDefaults 的跨平台会话磁盘存储引擎

public final class ChatSessionDiskStore {
    public static let sessionsIndexFileName = "sessions_index.json"

    public let sessionsDirectory: URL
    public let defaults: UserDefaults
    public let currentSessionDefaultsKey: String
    private let fileManager: FileManager

    public private(set) var currentSessionID: UUID
    public private(set) var sessionSummaries: [ChatSessionSummary] = []

    public init(
        sessionsDirectory: URL,
        defaults: UserDefaults = .standard,
        currentSessionDefaultsKey: String = PhoneClawDefaultsKeys.currentSessionID,
        fileManager: FileManager = .default
    ) {
        self.sessionsDirectory = sessionsDirectory
        self.defaults = defaults
        self.currentSessionDefaultsKey = currentSessionDefaultsKey
        self.fileManager = fileManager
        self.currentSessionID =
            UUID(uuidString: defaults.string(forKey: currentSessionDefaultsKey) ?? "")
            ?? UUID()
    }

    public func setCurrentSessionID(_ id: UUID, persistToDefaults: Bool = true) {
        currentSessionID = id
        if persistToDefaults {
            defaults.set(id.uuidString, forKey: currentSessionDefaultsKey)
        }
    }

    public func sessionFileURL(for id: UUID) -> URL {
        sessionsDirectory.appendingPathComponent("\(id.uuidString).json")
    }

    public func sessionsIndexURL() -> URL {
        sessionsDirectory.appendingPathComponent(Self.sessionsIndexFileName)
    }

    @discardableResult
    public func saveSession(
        id: UUID,
        messages: [ChatMessage],
        language: PromptLanguage = .zhHans
    ) throws -> ChatSessionSummary? {
        guard !messages.isEmpty else { return nil }
        let sanitizedMessages = messages.map { msg -> ChatMessage in
            var copy = msg
            copy.content = ChatSessionContentSanitizer.strippingStreamingCursor(from: copy.content)
            return copy
        }
        let summary = Self.makeSessionSummary(id: id, messages: sanitizedMessages, language: language)
        let record = ChatSessionRecord(
            id: id,
            title: summary.title,
            preview: summary.preview,
            updatedAt: summary.updatedAt,
            messages: sanitizedMessages
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        try fileManager.createDirectory(at: sessionsDirectory, withIntermediateDirectories: true)
        let data = try encoder.encode(record)
        try data.write(to: sessionFileURL(for: id), options: .atomic)
        updateSessionSummary(summary)
        try persistSessionsIndex()
        defaults.set(id.uuidString, forKey: currentSessionDefaultsKey)
        return summary
    }

    public func loadSessionRecord(id: UUID) -> ChatSessionRecord? {
        let url = sessionFileURL(for: id)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(ChatSessionRecord.self, from: data)
    }

    public func loadSessionsIndex() -> [ChatSessionSummary] {
        let url = sessionsIndexURL()
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([ChatSessionSummary].self, from: data)) ?? []
    }

    public func loadPersistedSessions() -> [ChatMessage] {
        try? fileManager.createDirectory(at: sessionsDirectory, withIntermediateDirectories: true)
        sessionSummaries = loadSessionsIndex().sorted { $0.updatedAt > $1.updatedAt }

        if let record = loadSessionRecord(id: currentSessionID) {
            updateSessionSummary(
                ChatSessionSummary(
                    id: record.id,
                    title: record.title,
                    preview: record.preview,
                    updatedAt: record.updatedAt
                )
            )
            return record.messages
        }

        if let first = sessionSummaries.first, let record = loadSessionRecord(id: first.id) {
            currentSessionID = first.id
            defaults.set(currentSessionID.uuidString, forKey: currentSessionDefaultsKey)
            return record.messages
        }

        currentSessionID = UUID()
        defaults.set(currentSessionID.uuidString, forKey: currentSessionDefaultsKey)
        return []
    }

    @discardableResult
    public func newSession() -> UUID {
        let newID = UUID()
        currentSessionID = newID
        defaults.set(newID.uuidString, forKey: currentSessionDefaultsKey)
        return newID
    }

    public func switchToSession(id: UUID) -> [ChatMessage]? {
        guard let record = loadSessionRecord(id: id) else { return nil }
        currentSessionID = id
        defaults.set(id.uuidString, forKey: currentSessionDefaultsKey)
        updateSessionSummary(
            ChatSessionSummary(
                id: record.id,
                title: record.title,
                preview: record.preview,
                updatedAt: record.updatedAt
            )
        )
        return record.messages
    }

    public func deleteSession(id: UUID) -> [ChatMessage]? {
        try? fileManager.removeItem(at: sessionFileURL(for: id))
        sessionSummaries.removeAll { $0.id == id }
        try? persistSessionsIndex()

        guard id == currentSessionID else { return nil }

        if let next = sessionSummaries.first, let record = loadSessionRecord(id: next.id) {
            currentSessionID = next.id
            defaults.set(currentSessionID.uuidString, forKey: currentSessionDefaultsKey)
            return record.messages
        } else {
            currentSessionID = UUID()
            defaults.set(currentSessionID.uuidString, forKey: currentSessionDefaultsKey)
            return []
        }
    }

    public func updateSessionSummary(_ summary: ChatSessionSummary) {
        if let index = sessionSummaries.firstIndex(where: { $0.id == summary.id }) {
            sessionSummaries[index] = summary
        } else {
            sessionSummaries.append(summary)
        }
        sessionSummaries.sort { $0.updatedAt > $1.updatedAt }
    }

    public static func makeSessionSummary(
        id: UUID,
        messages: [ChatMessage],
        language: PromptLanguage = .zhHans
    ) -> ChatSessionSummary {
        let firstUser = messages.first(where: { $0.role == .user })
        let lastMeaningful = messages.reversed().first(where: { msg in
            if !msg.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            return !msg.images.isEmpty || !msg.audios.isEmpty
        })

        let title = sessionTitle(from: firstUser, language: language)
        let preview = sessionPreview(from: lastMeaningful ?? firstUser, language: language)
        let updatedAt = (lastMeaningful ?? firstUser)?.timestamp ?? Date()

        return ChatSessionSummary(
            id: id,
            title: title,
            preview: preview,
            updatedAt: updatedAt
        )
    }

    private func persistSessionsIndex() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(sessionSummaries)
        try data.write(to: sessionsIndexURL(), options: .atomic)
    }

    private static func sessionTitle(from message: ChatMessage?, language: PromptLanguage) -> String {
        guard let message else { return language.pick("新会话", "New Chat", "新しいチャット") }
        let trimmed = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return String(trimmed.prefix(24))
        }
        if !message.images.isEmpty && !message.audios.isEmpty {
            return language.pick("图片与语音会话", "Image & Voice Chat", "画像と音声のチャット")
        }
        if !message.images.isEmpty {
            return language.pick("图片会话", "Image Chat", "画像チャット")
        }
        if !message.audios.isEmpty {
            return language.pick("语音会话", "Voice Chat", "音声チャット")
        }
        return language.pick("新会话", "New Chat", "新しいチャット")
    }

    private static func sessionPreview(from message: ChatMessage?, language: PromptLanguage) -> String {
        guard let message else { return language.pick("暂无内容", "No content", "内容なし") }
        let trimmed = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return String(trimmed.prefix(80))
        }
        if !message.images.isEmpty && !message.audios.isEmpty {
            return language.pick("包含图片与语音", "Contains images and voice", "画像と音声を含む")
        }
        if !message.images.isEmpty {
            return language.pick("包含图片", "Contains images", "画像を含む")
        }
        if !message.audios.isEmpty {
            return language.pick("包含语音", "Contains voice", "音声を含む")
        }
        return language.pick("暂无内容", "No content", "内容なし")
    }
}
