import CoreImage
import PhoneClawCore
import PhoneClawRemoteProtocol
import SwiftUI
import UIKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        BackgroundDownloadSession.shared.setBackgroundCompletionHandler(
            identifier: identifier,
            completionHandler: completionHandler
        )
    }
}

@main
struct PhoneClawApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    #if DEBUG
    @State private var uiTestEngine: AgentEngine?
    #endif

    static func isRunningUITest(
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) -> Bool {
        #if DEBUG
        arguments.contains("--uitesting")
        #else
        false
        #endif
    }

    static func isRunningUnitTestHost(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) -> Bool {
        if isRunningUITest(arguments: arguments) {
            return false
        }
        return environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
            || environment["XCTestSessionIdentifier"] != nil
    }

    init() {
        // ⚠️ CRITICAL: LiteRTBootstrap MUST be the first call, orchestrated via AppStartupOrchestrator.
        // LiteRT's accelerator registry is a process-level singleton that seals
        // on the first litert_lm_engine_create(). GPU Metal accelerator must be
        // registered before that happens, otherwise GPU engines can never be
        // created in this process. See Docs/RUNTIME_ARCHITECTURE_PLAN.md §VI.
        _ = AppStartupOrchestrator.run(
            bootstrapRuntime: {
                LiteRTBootstrap.bootstrap()
            },
            registerBackgroundContinuation: {
                LiveLandBackgroundContinuation.shared.register()
            },
            installDownloadLogger: {
                BackgroundDownloadSession.setLogHandler { message in
                    PCLog.debug(message)
                }
            }
        )

        #if DEBUG
        if Self.isRunningUITest() {
            let engine = UITestLaunchHarness.bootstrapEngine(arguments: ProcessInfo.processInfo.arguments)
            _uiTestEngine = State(initialValue: engine)
        } else if !Self.isRunningUnitTestHost() {
            AudioBypassTest.runIfRequested()
        }
        #endif
    }

    var body: some Scene {
        WindowGroup {
            if Self.isRunningUnitTestHost() {
                // 单元测试宿主模式下挂载空占位视图，避免后台并发构造完整 ContentView / AgentEngine 污染全局状态。
                Color.clear
                    .accessibilityIdentifier("PhoneClawUnitTestHostView")
            } else {
                #if DEBUG
                if let uiTestEngine {
                    ContentView(engine: uiTestEngine)
                } else {
                    ContentView()
                }
                #else
                ContentView()
                #endif
            }
        }
    }
}

#if DEBUG
// MARK: - Debug-Only XCUITest 启动隔离底座（绝不进入 Release 构建）

@MainActor
private enum UITestLaunchHarness {
    static let primaryModel = ModelDescriptor(
        id: "uitest-primary",
        displayName: "PhoneClaw UI Test Model",
        family: .gemma4,
        artifactKind: .remoteEndpoint,
        downloadURLs: [],
        fileName: "",
        expectedFileSize: 0,
        capabilities: ModelCapabilities(
            supportsVision: true,
            supportsAudio: true,
            supportsLive: true,
            supportsThinking: true
        ),
        runtimeProfile: MLXModelProfiles.gemma4_e2b
    )

    static let secondaryModel = ModelDescriptor(
        id: "uitest-secondary",
        displayName: "PhoneClaw UI Test Alt",
        family: .gemma4,
        artifactKind: .remoteEndpoint,
        downloadURLs: [],
        fileName: "",
        expectedFileSize: 0,
        capabilities: ModelCapabilities(
            supportsVision: true,
            supportsAudio: false,
            supportsLive: false,
            supportsThinking: true
        ),
        runtimeProfile: MLXModelProfiles.gemma4_e4b
    )

    static func bootstrapEngine(arguments: [String]) -> AgentEngine {
        // 1. 解析语言参数 --uitesting-lang=zh-Hans | en | ja
        if let langArg = arguments.first(where: { $0.hasPrefix("--uitesting-lang=") }) {
            let code = String(langArg.dropFirst("--uitesting-lang=".count))
            switch code {
            case "en":
                LanguageService.shared.setTemporaryLanguageForCurrentProcess(.en)
            case "ja":
                LanguageService.shared.setTemporaryLanguageForCurrentProcess(.ja)
            default:
                LanguageService.shared.setTemporaryLanguageForCurrentProcess(.zhHans)
            }
        } else {
            LanguageService.shared.setTemporaryLanguageForCurrentProcess(.zhHans)
        }

        // 2. 构建完全隔离的临时会话目录与 UserDefaults，严禁触碰真实用户数据
        let runID = UUID().uuidString
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PhoneClawUITests-\(runID)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let suiteName = "ai.phoneclaw.uitests.\(runID)"
        let isolatedDefaults = UserDefaults(suiteName: suiteName) ?? .standard

        let inference = UITestMockInferenceService()
        let catalog = UITestMockModelCatalog(models: [primaryModel, secondaryModel])
        let installer = UITestMockModelInstaller()
        let sessionStore = ChatSessionStore(sessionsDirectory: tempDir, defaults: isolatedDefaults)
        let lan = LANConnectionManager(
            bindings: BindingStore(defaults: isolatedDefaults, credentialStore: UITestMemoryCredentialStore()),
            session: URLSession(configuration: .ephemeral)
        )

        if arguments.contains("--uitesting-seed-history") {
            let archivedID = sessionStore.currentSessionID
            sessionStore.saveSession(
                id: archivedID,
                messages: [
                    ChatMessage(role: .user, content: tr("历史会话问题", "Archived test prompt", "履歴テスト質問")),
                    ChatMessage(role: .assistant, content: tr("历史会话回复", "Archived test answer", "履歴テスト回答"))
                ]
            )
            _ = sessionStore.newSession()
        }

        let isolatedSkillsDir = tempDir.appendingPathComponent("skills", isDirectory: true)
        let isolatedSkillRegistry = SkillRegistry(
            userDefaults: isolatedDefaults,
            overridesDirectory: isolatedSkillsDir,
            registerBuiltIns: true
        )

        let engine = AgentEngine(
            inference: inference,
            catalog: catalog,
            installer: installer,
            lan: lan,
            sessionStore: sessionStore,
            skillRegistry: isolatedSkillRegistry,
            userDefaults: isolatedDefaults
        )
        engine.setSessionPersistenceEnabled(true)
        engine.config.selectedModelID = primaryModel.id
        engine.config.preferredBackend = "cpu"
        engine.config.enableThinking = false
        _ = catalog.select(modelID: primaryModel.id)
        if arguments.contains("--uitesting-mock-ready-model") {
            catalog.markLoaded(primaryModel)
        }
        return engine
    }
}

private final class UITestMemoryCredentialStore: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]

    func load(service: String, account: String) -> String? {
        lock.withLock { storage["\(service)::\(account)"] }
    }

    func save(_ value: String, service: String, account: String) -> Bool {
        lock.withLock { storage["\(service)::\(account)"] = value }
        return true
    }

    func delete(service: String, account: String) -> Bool {
        _ = lock.withLock { storage.removeValue(forKey: "\(service)::\(account)") }
        return true
    }
}

private final class UITestMockInferenceService: InferenceService, @unchecked Sendable {
    private let lock = NSLock()
    private var _isLoaded = false
    private var _isLoading = false
    private var _isGenerating = false
    private var _isLiveSessionActive = false
    private var _statusMessage = ""
    private var _stats = InferenceStats()
    private var _activeCapabilities: ModelCapabilities? = ModelCapabilities(
        supportsVision: true,
        supportsAudio: true,
        supportsLive: true,
        supportsThinking: true
    )

    var isLoaded: Bool { lock.withLock { _isLoaded } }
    var isLoading: Bool { lock.withLock { _isLoading } }
    var isGenerating: Bool { lock.withLock { _isGenerating } }
    var statusMessage: String {
        get { lock.withLock { _statusMessage } }
        set { lock.withLock { _statusMessage = newValue } }
    }
    var stats: InferenceStats { lock.withLock { _stats } }
    var activeCapabilities: ModelCapabilities? { lock.withLock { _activeCapabilities } }
    var isLiveSessionActive: Bool { lock.withLock { _isLiveSessionActive } }
    var usesMetalGPU: Bool { false }
    var samplingTopK: Int = 64
    var samplingTopP: Float = 0.95
    var samplingTemperature: Float = 0.7
    var maxOutputTokens: Int = 512
    var lastKVPrefillTokens: Int = 0
    var kvSessionActive: Bool = false
    var sessionHasContext: Bool = false
    var probeSharesPrimaryKVSession: Bool = false

    func load(modelID: String) async throws {
        lock.withLock {
            _isLoading = true
        }
        defer {
            lock.withLock {
                _isLoading = false
            }
        }
        lock.withLock {
            _isLoaded = true
            _statusMessage = "Ready"
        }
    }

    func unload() {
        lock.withLock {
            _isLoaded = false
            _isGenerating = false
        }
    }

    func unloadAsync() async {
        unload()
    }

    func abandonActiveRuntime(reason: String) async {
        unload()
    }

    func cancel() {
        lock.withLock {
            _isGenerating = false
        }
    }

    func enterLiveMode(systemPrompt: String?) async throws {
        lock.withLock { _isLiveSessionActive = true }
    }

    func exitLiveMode() async {
        lock.withLock { _isLiveSessionActive = false }
    }

    func generate(prompt: String) -> AsyncThrowingStream<String, Error> {
        if prompt.contains("你只做路由分类") || prompt.contains("You only classify routing") {
            return AsyncThrowingStream { c in
                c.yield("none")
                c.finish()
            }
        }
        if prompt.contains("你只做对话行为分类") || prompt.contains("dialogue act") {
            return AsyncThrowingStream { c in
                c.yield(#"{"act":"new_task","target_previous_result":false}"#)
                c.finish()
            }
        }
        let reply = tr(
            "UITEST_REPLY: 已收到您的消息。",
            "UITEST_REPLY: Received your message.",
            "UITEST_REPLY: メッセージを受信しました。"
        )
        lock.withLock { _isGenerating = true }
        return AsyncThrowingStream { [weak self] continuation in
            continuation.yield(reply)
            self?.lock.withLock { self?._isGenerating = false }
            continuation.finish()
        }
    }

    func generateMultimodal(images: [CIImage], audios: [AudioInput], prompt: String, systemPrompt: String) -> AsyncThrowingStream<String, Error> {
        generate(prompt: prompt)
    }

    func generateRaw(text: String, images: [CIImage]) -> AsyncThrowingStream<String, Error> {
        generate(prompt: text)
    }

    func generateLive(prompt: String, images: [CIImage], audios: [AudioInput]) -> AsyncThrowingStream<String, Error> {
        generate(prompt: prompt)
    }

    func resetKVSession() async {
        sessionHasContext = false
    }

    func setPreferredBackend(_ backend: String) {}
}

private final class UITestMockModelCatalog: ModelCatalog {
    let localModels: [ModelDescriptor]
    private(set) var remoteModels: [ModelDescriptor]
    private(set) var selectedModel: ModelDescriptor
    private(set) var loadedModel: ModelDescriptor?

    init(models: [ModelDescriptor]) {
        self.localModels = models
        self.remoteModels = []
        self.selectedModel = models.first ?? .defaultModel
    }

    var availableModels: [ModelDescriptor] { localModels + remoteModels }

    @discardableResult
    func select(modelID: String) -> Bool {
        guard let target = availableModels.first(where: { $0.id == modelID }) else { return false }
        selectedModel = target
        return true
    }

    func capabilities(for modelID: String) -> ModelCapabilities {
        availableModels.first(where: { $0.id == modelID })?.capabilities ?? ModelCapabilities()
    }

    func runtimePolicy(for modelID: String) -> RuntimePolicy {
        let desc = availableModels.first(where: { $0.id == modelID }) ?? .defaultModel
        return RuntimePolicy(profile: desc.runtimeProfile, capabilities: desc.capabilities)
    }

    func markLoaded(_ model: ModelDescriptor) {
        loadedModel = model
    }

    func markUnloaded() {
        loadedModel = nil
    }

    func setRemoteModels(_ models: [ModelDescriptor]) {
        remoteModels = models
    }
}

private final class UITestMockModelInstaller: ModelInstaller, @unchecked Sendable {
    @MainActor var downloadProgress: [String: DownloadProgress] = [:]
    @MainActor var installStates: [String: ModelInstallState] = [:]

    @MainActor func install(model: ModelDescriptor) async throws {}
    @MainActor func remove(model: ModelDescriptor) throws {}
    @MainActor func cancelInstall(modelID: String) {}
    @MainActor func installState(for modelID: String) -> ModelInstallState { .downloaded }
    func artifactPath(for model: ModelDescriptor) -> URL? { nil }
    @MainActor func refreshInstallStates() {}
}
#endif
