import Foundation
import PhoneClawCore

// MARK: - ChatSessionStore
//
// `@MainActor` 可观察会话持久化门面：底层磁盘 JSON 与索引读写由共享核心包 `ChatSessionDiskStore` 统一承载，
// 此处专注提供 SwiftUI `@Observable` 状态同步与 350ms 异步防抖调度。

@Observable
@MainActor
final class ChatSessionStore {

    // MARK: - Observed State

    /// 当前活跃会话 ID
    var currentSessionID: UUID {
        didSet {
            if diskStore.currentSessionID != currentSessionID {
                diskStore.setCurrentSessionID(currentSessionID, persistToDefaults: false)
            }
        }
    }

    /// 所有会话摘要 (UI 列表数据源)
    var sessionSummaries: [ChatSessionSummary] = []

    // MARK: - Private

    @ObservationIgnored private let diskStore: ChatSessionDiskStore
    @ObservationIgnored private var sessionSaveTask: Task<Void, Never>?
    @ObservationIgnored private var pendingSaveStartedAt: Date?
    private let saveDebounceInterval: TimeInterval = SessionSaveDebouncePolicy.defaultDebounceInterval
    private let maxPendingSaveInterval: TimeInterval = SessionSaveDebouncePolicy.defaultMaxPendingInterval
    static let currentSessionDefaultsKey = PhoneClawDefaultsKeys.currentSessionID

    // MARK: - Init

    init(
        sessionsDirectory: URL? = nil,
        defaults: UserDefaults = .standard
    ) {
        let resolvedDirectory: URL
        if let sessionsDirectory {
            resolvedDirectory = sessionsDirectory
        } else {
            let supportDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            resolvedDirectory = supportDir
                .appendingPathComponent("PhoneClaw", isDirectory: true)
                .appendingPathComponent("Sessions", isDirectory: true)
        }
        let store = ChatSessionDiskStore(
            sessionsDirectory: resolvedDirectory,
            defaults: defaults,
            currentSessionDefaultsKey: Self.currentSessionDefaultsKey
        )
        self.diskStore = store
        self.currentSessionID = store.currentSessionID
    }

    // MARK: - Save Scheduling

    func scheduleSave(messagesProvider: @escaping @MainActor () -> [ChatMessage]) {
        let now = Date()
        let schedule = SessionSaveDebouncePolicy.delaySeconds(
            pendingStartedAt: pendingSaveStartedAt,
            now: now,
            debounceInterval: saveDebounceInterval,
            maxPendingInterval: maxPendingSaveInterval
        )
        pendingSaveStartedAt = schedule.updatedPendingStartedAt
        let delay = schedule.delay
        sessionSaveTask?.cancel()
        let currentID = currentSessionID
        sessionSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
            guard !Task.isCancelled, let self, self.currentSessionID == currentID else { return }
            self.saveSession(id: currentID, messages: messagesProvider())
            self.pendingSaveStartedAt = nil
        }
    }

    func flushPendingSave(messages: [ChatMessage]) {
        sessionSaveTask?.cancel()
        sessionSaveTask = nil
        pendingSaveStartedAt = nil
        saveSession(id: currentSessionID, messages: messages)
    }

    func cancelPendingSave() {
        sessionSaveTask?.cancel()
        sessionSaveTask = nil
        pendingSaveStartedAt = nil
    }

    // MARK: - Save / Load / Switch / Delete

    func saveSession(id: UUID, messages: [ChatMessage]) {
        guard !messages.isEmpty else { return }
        do {
            _ = try diskStore.saveSession(
                id: id,
                messages: messages,
                language: PromptLocale.current.language
            )
            sessionSummaries = diskStore.sessionSummaries
        } catch {
            log("[History] save failed: \(error.localizedDescription)")
        }
    }

    func loadPersistedSessions() -> [ChatMessage] {
        diskStore.setCurrentSessionID(currentSessionID, persistToDefaults: false)
        let messages = diskStore.loadPersistedSessions()
        currentSessionID = diskStore.currentSessionID
        sessionSummaries = diskStore.sessionSummaries
        return messages
    }

    func loadSessionRecord(id: UUID) -> ChatSessionRecord? {
        diskStore.loadSessionRecord(id: id)
    }

    func newSession() -> UUID {
        cancelPendingSave()
        let newID = diskStore.newSession()
        currentSessionID = newID
        return newID
    }

    func switchToSession(id: UUID) -> [ChatMessage]? {
        guard let messages = diskStore.switchToSession(id: id) else { return nil }
        cancelPendingSave()
        currentSessionID = diskStore.currentSessionID
        sessionSummaries = diskStore.sessionSummaries
        return messages
    }

    func deleteSession(id: UUID) -> [ChatMessage]? {
        if id == currentSessionID {
            cancelPendingSave()
        }
        diskStore.setCurrentSessionID(currentSessionID, persistToDefaults: false)
        let nextMessages = diskStore.deleteSession(id: id)
        currentSessionID = diskStore.currentSessionID
        sessionSummaries = diskStore.sessionSummaries
        return nextMessages
    }

    func makeSessionSummary(id: UUID, messages: [ChatMessage]) -> ChatSessionSummary {
        ChatSessionDiskStore.makeSessionSummary(
            id: id,
            messages: messages,
            language: PromptLocale.current.language
        )
    }

    func updateSessionSummary(_ summary: ChatSessionSummary) {
        diskStore.updateSessionSummary(summary)
        sessionSummaries = diskStore.sessionSummaries
    }

    func sessionFileURL(for id: UUID) -> URL {
        diskStore.sessionFileURL(for: id)
    }
}
