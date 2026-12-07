import PhoneClawCore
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

    static func isRunningUnitTestHost(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        environment["XCTestConfigurationFilePath"] != nil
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
        if !Self.isRunningUnitTestHost() {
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
                ContentView()
            }
        }
    }
}
