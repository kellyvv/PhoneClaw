import Foundation
import PhoneClawCore
import XCTest
@testable import PhoneClaw

final class LiveLandAndSkillLoadingTests: XCTestCase {

    private var tempDirs: [URL] = []
    private var isolatedSuites: [String] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        for suite in isolatedSuites {
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        isolatedSuites.removeAll()
        super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let dir = try TestTempDirectory.make(prefix: "LiveLandSkills")
        tempDirs.append(dir)
        return dir
    }

    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "ai.phoneclaw.tests.skills.\(UUID().uuidString)"
        isolatedSuites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    // MARK: - 1. LiveLandBackgroundContinuation 续期、进度、裁剪与到期退场

    func testLiveLandBackgroundContinuationProgressUnitsAndSubtitleClipping() {
        let continuation = LiveLandBackgroundContinuation(supportsBackgroundGPUOverride: true)

        // 生命周期各阶段进度严格单调递增
        let phases = ["starting", "listening", "recording", "understanding", "processing", "searching", "summarizing", "skill", "result"]
        let units = phases.map { continuation.progressUnit(for: $0) }
        for (prev, next) in zip(units, units.dropFirst()) {
            XCTAssertLessThan(prev, next)
        }
        XCTAssertEqual(continuation.progressUnit(for: "executing"), continuation.progressUnit(for: "searching"))
        XCTAssertEqual(continuation.progressUnit(for: "unknown_phase"), 10)

        // subtitle 裁剪规则
        XCTAssertEqual(continuation.clipped("   \n  "), "Active")
        XCTAssertEqual(continuation.clipped("  Listening  "), "Listening")
        let longText = String(repeating: "a", count: 120)
        XCTAssertEqual(continuation.clipped(longText).count, 80)
    }

    func testLiveLandBackgroundContinuationPendingGPULaunchWaitAndSubmitFailure() async {
        let continuation = LiveLandBackgroundContinuation(supportsBackgroundGPUOverride: true)

        // 未提交请求时立即返回 false
        let idleWait = await continuation.waitForPendingGPULaunchIfNeeded(timeout: 0.2)
        XCTAssertFalse(idleWait)
        XCTAssertFalse(continuation.isGPUContinuationActive)

        // 模拟提交 GPU 续期请求但 handle(task:) 异步到达：
        // 在 handle 到达前 isGPUContinuationActive 严禁提前为 true
        _ = continuation.gate.markSessionBeginning(canSubmit: true)
        continuation.gate.markRequestSubmitted(identifier: LiveLandBackgroundContinuation.taskIdentifier, requestsGPU: true)
        XCTAssertFalse(continuation.isGPUContinuationActive)

        let dummyTask = NSObject()
        let waitTask = Task {
            await continuation.waitForPendingGPULaunchIfNeeded(timeout: 1.0)
        }
        try? await Task.sleep(for: .milliseconds(30))
        let launched = continuation.gate.markTaskLaunched(
            dummyTask,
            fallbackIdentifier: LiveLandBackgroundContinuation.taskIdentifier,
            supportsBackgroundGPU: true
        )
        XCTAssertTrue(launched.keepRunning)
        XCTAssertTrue(launched.grantedGPU)

        let waitResult = await waitTask.value
        XCTAssertTrue(waitResult)
        XCTAssertTrue(continuation.isGPUContinuationActive)

        // 正常退场撤销豁免并返回活跃任务
        let endedTask = continuation.gate.endSession()
        XCTAssertTrue(endedTask === dummyTask)
        XCTAssertFalse(continuation.isGPUContinuationActive)

        // 提交失败时立即唤醒等待方并返回 false
        _ = continuation.gate.markSessionBeginning(canSubmit: true)
        continuation.gate.markRequestSubmitted(identifier: "req-fail", requestsGPU: true)
        let failWaitTask = Task {
            await continuation.waitForPendingGPULaunchIfNeeded(timeout: 1.0)
        }
        try? await Task.sleep(for: .milliseconds(20))
        continuation.gate.markRequestSubmitFailed(identifier: "req-fail")
        let failWaitResult = await failWaitTask.value
        XCTAssertFalse(failWaitResult)
    }

    func testLiveLandBackgroundContinuationExpirationDrainsBeforeCompletionAndIgnoresStaleTask() async {
        let continuation = LiveLandBackgroundContinuation(supportsBackgroundGPUOverride: true)
        let timeline = LockedBox<[String]>([])

        continuation.onExpiration = {
            timeline.withValue { $0.append("teardown_start") }
            try? await Task.sleep(for: .milliseconds(40))
            timeline.withValue { $0.append("teardown_done") }
        }

        // 启动任务 A
        let taskA = NSObject()
        _ = continuation.gate.markSessionBeginning(canSubmit: true)
        continuation.gate.markRequestSubmitted(identifier: "req-a", requestsGPU: true)
        _ = continuation.gate.markTaskLaunched(taskA, fallbackIdentifier: "req-a", supportsBackgroundGPU: true)
        XCTAssertTrue(continuation.isGPUContinuationActive)

        // 模拟任务 B 接管后，旧任务 A 迟到触发到期：严禁调用 onExpiration 或撤销任务 B 的豁免
        let taskB = NSObject()
        _ = continuation.gate.markSessionBeginning(canSubmit: true)
        continuation.gate.markRequestSubmitted(identifier: "req-b", requestsGPU: true)
        _ = continuation.gate.markTaskLaunched(taskB, fallbackIdentifier: "req-b", supportsBackgroundGPU: true)

        let staleDone = expectation(description: "stale task A completes immediately")
        continuation.gate.handleExpiration(for: taskA, graceTimeout: 1.0) { wasActive in
            XCTAssertFalse(wasActive)
            staleDone.fulfill()
        }
        await fulfillment(of: [staleDone], timeout: 1.0)
        XCTAssertTrue(continuation.isGPUContinuationActive, "Stale task expiration must not revoke newer task B")
        XCTAssertTrue(timeline.value.isEmpty)

        // 当前活跃任务 B 到期：必须先撤销豁免、等待 onExpiration 排空完毕，最后才回调 completeTask(true)
        let activeDone = expectation(description: "active task B completes after async teardown")
        continuation.gate.handleExpiration(for: taskB, graceTimeout: 1.0) { wasActive in
            XCTAssertTrue(wasActive)
            timeline.withValue { $0.append("complete_task") }
            activeDone.fulfill()
        }
        XCTAssertFalse(continuation.isGPUContinuationActive, "GPU exemption must be revoked immediately upon expiration")
        await fulfillment(of: [activeDone], timeout: 2.0)

        XCTAssertEqual(timeline.value, ["teardown_start", "teardown_done", "complete_task"])
    }

    func testLiveLandBackgroundContinuationUnsupportedGPUShortCircuitsCleanly() async {
        let unsupported = LiveLandBackgroundContinuation(supportsBackgroundGPUOverride: false)
        _ = unsupported.gate.markSessionBeginning(canSubmit: true)
        unsupported.gate.markRequestSubmitted(identifier: "req", requestsGPU: true)
        let result = await unsupported.waitForPendingGPULaunchIfNeeded(timeout: 0.5)
        XCTAssertFalse(result)
        XCTAssertFalse(unsupported.isGPUContinuationActive)
        unsupported.end(success: true)
    }

    // MARK: - 2. SkillLoader & SkillRegistry (真实 Bundle + Yams + Override 持久化)

    func testSkillLoaderLoadsAllSevenBundledSkillsAndValidatesToolsAgainstRegistry() {
        let builtInIDs = ["clipboard", "calendar", "reminders", "contacts", "translate", "health", "web-search"]

        for id in builtInIDs {
            let def = SkillLoader.loadFromBundle(id: id)
            XCTAssertNotNil(def, "Bundled skill '\(id)' must exist and parse via Yams")
            guard let def else { continue }
            XCTAssertEqual(def.id, id)
            XCTAssertFalse((def.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Skill '\(id)' body must not be empty")
            for toolName in def.metadata.allowedTools {
                XCTAssertNotNil(ToolRegistry.shared.find(name: toolName), "Skill '\(id)' references unknown tool '\(toolName)'")
            }
        }

        XCTAssertNil(SkillLoader.loadFromBundle(id: "nonexistent-skill-id"))
    }

    func testSkillLoaderParseDefinitionAndLoadFromFileHandlesValidAndInvalidYAML() throws {
        let dir = try makeTempDir()
        let file = dir.appendingPathComponent("SKILL.md")
        let validContent = """
        ---
        name: Demo Skill
        name-zh: 示例技能
        description: Used in white-box unit tests
        type: device
        disabled: true
        allowed-tools:
          - clipboard-read
        side_effects:
          level: read
        ---
        # Demo Body
        Always be concise.
        """
        try validContent.write(to: file, atomically: true, encoding: .utf8)

        let loaded = try XCTUnwrap(SkillLoader.loadFromFile(id: "demo", url: file))
        XCTAssertEqual(loaded.id, "demo")
        XCTAssertEqual(loaded.metadata.name, "Demo Skill")
        XCTAssertEqual(loaded.metadata.localizedNameZh, "示例技能")
        XCTAssertTrue(loaded.metadata.disabled)
        XCTAssertFalse(loaded.isEnabled)
        XCTAssertEqual(loaded.metadata.allowedTools, ["clipboard-read"])
        XCTAssertEqual(loaded.body, "# Demo Body\nAlways be concise.")

        // 缺失 frontmatter 或缺失文件返回 nil
        XCTAssertNil(SkillLoader.parseDefinition(id: "broken", content: "No frontmatter here", filePath: file))
        XCTAssertNil(SkillLoader.loadFromFile(id: "missing", url: dir.appendingPathComponent("missing.md")))
    }

    func testSkillRegistryOverridePersistenceToggleStateAndToolReverseLookup() throws {
        let overridesDir = try makeTempDir()
        let defaults = makeIsolatedDefaults()

        let registry = SkillRegistry(
            userDefaults: defaults,
            overridesDirectory: overridesDir,
            registerBuiltIns: true
        )

        XCTAssertEqual(registry.discoverSkills().count, 7)
        XCTAssertEqual(registry.findSkillId(forTool: "web-search"), "web-search")
        XCTAssertEqual(registry.canonicalSkillId(for: "contacts_delete"), "contacts")

        // 1) 通过 saveSkill 覆盖内置 calendar 技能并验证持久化到磁盘与 reloadAll 保留
        let customCalendarMD = """
        ---
        name: Calendar Custom Override
        name-zh: 自定义日历
        description: Overridden in test
        type: device
        allowed-tools:
          - calendar-query-events
        ---
        OVERRIDE BODY CONTENT
        """
        try registry.saveSkill(skillId: "calendar", content: customCalendarMD)
        XCTAssertEqual(registry.loadBody(skillId: "calendar"), "OVERRIDE BODY CONTENT")
        XCTAssertEqual(registry.getDefinition("calendar")?.metadata.name, "Calendar Custom Override")

        _ = registry.reloadAll()
        XCTAssertEqual(registry.loadBody(skillId: "calendar"), "OVERRIDE BODY CONTENT")

        // 2) 开关持久化：禁用 contacts 后，新建同 defaults 的 SkillRegistry 必须记住禁用态
        XCTAssertTrue(registry.isSkillEnabled("contacts"))
        registry.setEnabled("contacts_delete", enabled: false)
        XCTAssertFalse(registry.isSkillEnabled("contacts"))
        XCTAssertFalse(registry.enabledDefinitions().contains(where: { $0.id == "contacts" }))

        let reloadedRegistry = SkillRegistry(
            userDefaults: defaults,
            overridesDirectory: overridesDir,
            registerBuiltIns: true
        )
        XCTAssertFalse(reloadedRegistry.isSkillEnabled("contacts"))
        XCTAssertEqual(reloadedRegistry.loadBody(skillId: "calendar"), "OVERRIDE BODY CONTENT")

        // 重新启用后恢复
        reloadedRegistry.setEnabled("contacts", enabled: true)
        XCTAssertTrue(reloadedRegistry.isSkillEnabled("contacts"))
    }
}
