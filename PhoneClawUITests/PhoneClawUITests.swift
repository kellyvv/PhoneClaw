import XCTest

// MARK: - PhoneClaw 黄金路径端到端 UI 测试与多语言验收套件

final class PhoneClawUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func launchApp(
        language: String = "zh-Hans",
        seedHistory: Bool = false,
        mockReadyModel: Bool = true
    ) -> XCUIApplication {
        let app = XCUIApplication()
        var args = ["--uitesting", "--uitesting-lang=\(language)"]
        if mockReadyModel {
            args.append("--uitesting-mock-ready-model")
        }
        if seedHistory {
            args.append("--uitesting-seed-history")
        }
        app.launchArguments = args
        app.launch()
        return app
    }

    private func waitForPredicate(
        _ format: String,
        on element: XCUIElement,
        timeout: TimeInterval
    ) -> Bool {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: format),
            object: element
        )
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    private func waitUntilHittable(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        waitForPredicate("exists == true AND hittable == true", on: element, timeout: timeout)
    }

    private func waitForDisappearance(of element: XCUIElement, timeout: TimeInterval) -> Bool {
        waitForPredicate("exists == false", on: element, timeout: timeout)
    }

    /// 将目标控件温和滚动到 ScrollView 可见安全视口内（严格位于顶栏下方且避开底部栏/软件键盘），
    /// 拖拽起止点均严格约束在未被软件键盘遮挡的 ScrollView 可见区域内，沿外侧边距（dx=0.95）拖拽以免被内嵌 TextEditor 截获，
    /// 并在拖尾短暂停顿以消除惯性过冲与往复振荡。
    private func scrollElementIntoVisibleViewport(
        _ element: XCUIElement,
        in scrollView: XCUIElement,
        app: XCUIApplication,
        minTopInset: CGFloat = 14,
        minBottomInset: CGFloat = 60,
        maxDrags: Int = 20
    ) {
        guard scrollView.exists else { return }
        let viewport = scrollView.frame
        let safeTop = viewport.minY + minTopInset

        for _ in 0..<maxDrags {
            let keyboardFrame = app.keyboards.firstMatch.exists ? app.keyboards.firstMatch.frame : .zero
            let visibleMaxY: CGFloat
            if !keyboardFrame.isEmpty, keyboardFrame.minY > viewport.minY + 80 {
                visibleMaxY = min(viewport.maxY, keyboardFrame.minY)
            } else {
                visibleMaxY = viewport.maxY
            }
            let visibleHeight = max(80, visibleMaxY - viewport.minY)
            let visibleRatio = max(0.15, min(1.0, visibleHeight / max(viewport.height, 1.0)))
            func dyInVisibleBand(_ fraction: CGFloat) -> CGFloat {
                min(0.92, max(0.08, fraction * visibleRatio))
            }

            let safeBottom = max(safeTop + 36, visibleMaxY - minBottomInset)

            let frame = element.frame
            let isEmptyFrame = frame.isEmpty || frame.height <= 0
            let topTooHigh = !isEmptyFrame && frame.minY < safeTop
            let targetBottom = isEmptyFrame ? CGFloat.greatestFiniteMagnitude : min(frame.maxY, frame.minY + 44)
            let topTooLow = isEmptyFrame || frame.minY > safeBottom || targetBottom > visibleMaxY - 8

            if element.exists && !topTooHigh && !topTooLow && element.isHittable {
                return
            }

            if topTooHigh {
                let distance = safeTop - frame.minY
                let farAbove = distance > 240
                let startDy = dyInVisibleBand(farAbove ? 0.24 : 0.34)
                let endDy = dyInVisibleBand(farAbove ? 0.80 : (distance < 90 ? 0.58 : 0.70))
                let start = scrollView.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: startDy))
                let end = scrollView.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: endDy))
                start.press(forDuration: 0.04, thenDragTo: end, withVelocity: .default, thenHoldForDuration: 0.12)
            } else {
                let distance = isEmptyFrame ? 400 : max(frame.minY - safeBottom, targetBottom - (visibleMaxY - 8))
                let farBelow = isEmptyFrame || distance > 240
                let startDy = dyInVisibleBand(farBelow ? 0.82 : (distance < 90 ? 0.62 : 0.72))
                let endDy = dyInVisibleBand(farBelow ? 0.22 : 0.34)
                let start = scrollView.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: startDy))
                let end = scrollView.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: endDy))
                start.press(forDuration: 0.04, thenDragTo: end, withVelocity: .default, thenHoldForDuration: 0.12)
            }
        }
    }

    // MARK: - 1. 黄金路径：欢迎页 → 发送消息 → 收到回复 → 新建会话回到欢迎页

    func testGoldenPath_WelcomeSendReplyAndNewSession() {
        let app = launchApp(language: "zh-Hans")

        let composerField = app.descendants(matching: .any)["pc.composer.textField"]
        XCTAssertTrue(composerField.waitForExistence(timeout: 12), "Composer text field should appear on launch")

        // 欢迎页快捷动作可见
        let starterExists = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'pc.starter.'")
        ).firstMatch.waitForExistence(timeout: 8)
        XCTAssertTrue(starterExists, "Welcome starter actions should be visible on empty session")

        // 输入消息并发送
        composerField.tap()
        composerField.typeText("你好 PhoneClaw")

        let sendButton = app.buttons["pc.composer.trailingButton"]
        XCTAssertTrue(sendButton.waitForExistence(timeout: 5))
        sendButton.tap()

        // 验证确定性模拟回复渲染在对话列表中
        let replyText = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS 'UITEST_REPLY'")
        ).firstMatch
        XCTAssertTrue(replyText.waitForExistence(timeout: 12), "Assistant UITEST_REPLY should render after sending message")

        // 点击新建会话，验证回到欢迎页状态
        let newSessionButton = app.buttons["pc.topBar.newSession"]
        XCTAssertTrue(newSessionButton.waitForExistence(timeout: 5))
        newSessionButton.tap()

        XCTAssertTrue(
            app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'pc.starter.'")).firstMatch.waitForExistence(timeout: 8),
            "Welcome starter actions should reappear after starting a new session"
        )
    }

    // MARK: - 2. 黄金路径：思考模式切换、附件托盘开关、模型切换弹窗

    func testGoldenPath_ThinkingToggleAttachmentTrayAndModelSwitcher() {
        let app = launchApp(language: "zh-Hans")

        let thinkingButton = app.buttons["pc.topBar.thinking"]
        XCTAssertTrue(thinkingButton.waitForExistence(timeout: 12))
        XCTAssertEqual(thinkingButton.value as? String, "已关闭", "Thinking mode should start Off")

        // 切换思考模式开启 → 校验无障碍值翻转为已开启且顶部提示可见；再次点击关闭
        thinkingButton.tap()
        let statusHint = app.descendants(matching: .any)["pc.topBar.statusHint"]
        XCTAssertTrue(statusHint.waitForExistence(timeout: 5), "Toggling thinking mode should surface top status notice")
        XCTAssertEqual(thinkingButton.value as? String, "已开启", "Thinking mode accessibilityValue should flip to On")

        thinkingButton.tap()
        XCTAssertTrue(statusHint.waitForExistence(timeout: 5))
        XCTAssertEqual(thinkingButton.value as? String, "已关闭", "Thinking mode accessibilityValue should flip back to Off")

        // 附件托盘打开与关闭
        let attachButton = app.buttons["pc.composer.attachButton"]
        XCTAssertTrue(attachButton.waitForExistence(timeout: 5))
        attachButton.tap()

        let tray = app.descendants(matching: .any)["pc.composer.attachmentTray"]
        XCTAssertTrue(tray.waitForExistence(timeout: 5), "Attachment tray should open on tap")
        attachButton.tap()

        // 模型切换弹窗：打开 → 验证两款隔离模型展示 → 切换到备选模型并关闭弹窗
        let modelSwitchButton = app.buttons["pc.topBar.modelSwitch"]
        XCTAssertTrue(modelSwitchButton.waitForExistence(timeout: 5))
        modelSwitchButton.tap()

        let switcherTitle = app.staticTexts["pc.modelSwitcher.title"]
        XCTAssertTrue(switcherTitle.waitForExistence(timeout: 8), "Model switcher sheet should open")

        let secondaryRow = app.buttons["pc.modelSwitcher.row.uitest-secondary"]
        XCTAssertTrue(secondaryRow.waitForExistence(timeout: 5), "Secondary UI test model should be listed")
        secondaryRow.tap()

        // 选中后弹窗应自动关闭并回到主输入区
        XCTAssertTrue(
            app.descendants(matching: .any)["pc.composer.textField"].waitForExistence(timeout: 8),
            "Main composer should be accessible after model switcher dismisses"
        )
    }

    // MARK: - 3. 黄金路径：历史会话 → onDismiss 过渡进设置 → Agent → 技能管理重载与返回

    func testGoldenPath_HistoryToSettingsOnDismissAndSkillsManagerReload() {
        let app = launchApp(language: "zh-Hans", seedHistory: true)

        // 等待主界面完成首帧挂载与 UITest 异步模型就绪稳定后再打开历史页
        XCTAssertTrue(
            app.descendants(matching: .any)["pc.composer.textField"].waitForExistence(timeout: 12),
            "Main composer should appear on launch before opening history"
        )
        let historyButton = app.buttons["pc.topBar.history"]
        XCTAssertTrue(waitUntilHittable(historyButton, timeout: 12), "History button should be hittable on launch")
        historyButton.tap()

        let historyTitle = app.staticTexts["pc.history.title"]
        XCTAssertTrue(historyTitle.waitForExistence(timeout: 8), "SessionHistorySheet should open")
        let seededHistoryRow = app.descendants(matching: .any)["pc.history.row.0"].firstMatch
        XCTAssertTrue(
            waitUntilHittable(seededHistoryRow, timeout: 8),
            "Seeded archived session row should appear and become hittable"
        )
        XCTAssertTrue(
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS '历史会话问题'")).firstMatch.waitForExistence(timeout: 8),
            "Seeded archived session should appear in history list"
        )

        // 先点击历史会话行恢复上下文：必须等待历史弹层完全退场，避免误命中预览行里的“历史会话回复”
        seededHistoryRow.tap()
        XCTAssertTrue(
            waitForDisappearance(of: historyTitle, timeout: 8),
            "SessionHistorySheet should dismiss after selecting a seeded history session"
        )
        XCTAssertTrue(
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS '历史会话回复'")).firstMatch.waitForExistence(timeout: 8),
            "Selecting a seeded history session should restore its archived messages"
        )

        XCTAssertTrue(waitUntilHittable(historyButton, timeout: 8), "History button should be hittable after restoring session")
        historyButton.tap()
        XCTAssertTrue(historyTitle.waitForExistence(timeout: 8))

        // 从历史页跳转设置（验证修复后的 onDismiss 串联打开，绝不丢失 second fullScreenCover）
        let settingsFromHistory = app.buttons["pc.history.settings"]
        XCTAssertTrue(waitUntilHittable(settingsFromHistory, timeout: 5))
        settingsFromHistory.tap()

        let settingsTitle = app.staticTexts["pc.settings.title"]
        XCTAssertTrue(settingsTitle.waitForExistence(timeout: 10), "ConfigurationsView should present after SessionHistorySheet dismisses")

        // 切换到智能体分组 → 打开技能管理 → 重载技能 → 校验内置日历技能卡片健在 → 测试非法 YAML 保存拦截与取消清理 → 返回
        let agentTab = app.buttons["pc.settings.tab.1"]
        XCTAssertTrue(agentTab.waitForExistence(timeout: 5))
        agentTab.tap()

        let skillsRow = app.buttons["pc.settings.skillsRow"]
        XCTAssertTrue(skillsRow.waitForExistence(timeout: 5))
        skillsRow.tap()

        let skillsTitle = app.staticTexts["pc.skills.title"]
        XCTAssertTrue(skillsTitle.waitForExistence(timeout: 8), "SkillsManagerView should open")
        XCTAssertTrue(
            app.descendants(matching: .any)["pc.skills.card.calendar"].waitForExistence(timeout: 5),
            "Built-in calendar skill card should appear"
        )

        let reloadButton = app.buttons["pc.skills.reload"]
        XCTAssertTrue(reloadButton.waitForExistence(timeout: 5))
        reloadButton.tap()
        XCTAssertTrue(
            app.descendants(matching: .any)["pc.skills.card.calendar"].waitForExistence(timeout: 5),
            "Calendar skill card should remain intact after reload"
        )

        // 展开 calendar 卡片 → 进入编辑 → 破坏 frontmatter → 保存必须显示内联错误且停留在编辑态 → 取消必须清空错误
        let skillsScrollView: XCUIElement = {
            let identified = app.scrollViews["pc.skills.scrollView"]
            return identified.waitForExistence(timeout: 3) ? identified : app.scrollViews.firstMatch
        }()
        XCTAssertTrue(skillsScrollView.exists, "Skills ScrollView should exist")

        let calendarHeader = app.staticTexts["pc.skills.card.calendar.header"]
        scrollElementIntoVisibleViewport(
            calendarHeader,
            in: skillsScrollView,
            app: app,
            minTopInset: 14,
            minBottomInset: 48
        )
        XCTAssertTrue(calendarHeader.waitForExistence(timeout: 5))
        XCTAssertTrue(waitUntilHittable(calendarHeader, timeout: 5))
        calendarHeader.tap()

        let editButton = app.buttons["pc.skills.card.calendar.edit"]
        scrollElementIntoVisibleViewport(
            editButton,
            in: skillsScrollView,
            app: app,
            minTopInset: 14,
            minBottomInset: 48
        )
        XCTAssertTrue(editButton.waitForExistence(timeout: 5), "Edit button should appear after expanding calendar skill card")
        XCTAssertTrue(waitUntilHittable(editButton, timeout: 5), "Edit button should be hittable before tapping")
        editButton.tap()

        let editor = app.textViews["pc.skills.card.calendar.editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5), "Skill source editor should appear")
        scrollElementIntoVisibleViewport(
            editor,
            in: skillsScrollView,
            app: app,
            minTopInset: 16,
            minBottomInset: 200
        )
        let scrollTop = skillsScrollView.frame.minY
        XCTAssertGreaterThanOrEqual(
            editor.frame.minY,
            scrollTop + 4,
            "Editor top (\(editor.frame.minY)) must be strictly below navigation bar (\(scrollTop))"
        )
        // 点击第一行（`---`）并输入破坏字符，使 YAML Frontmatter 解析失败；显式将点击点锚定在顶栏下方可见视口内
        let visibleTopOffset = max(14.0, (scrollTop + 14.0) - editor.frame.minY)
        let normalizedTapY = min(0.25, max(0.05, visibleTopOffset / max(editor.frame.height, 1.0)))
        editor.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: normalizedTapY)).tap()
        if !waitForPredicate("hasKeyboardFocus == true", on: editor, timeout: 3) {
            editor.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: normalizedTapY)).tap()
            XCTAssertTrue(
                waitForPredicate("hasKeyboardFocus == true", on: editor, timeout: 5),
                "Skill source editor should acquire keyboard focus before typing"
            )
        }
        editor.typeText("BROKEN_NO_FRONTMATTER\n")

        let saveButton = app.buttons["pc.skills.card.calendar.save"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 5))
        scrollElementIntoVisibleViewport(
            saveButton,
            in: skillsScrollView,
            app: app,
            minTopInset: 10,
            minBottomInset: 24
        )
        XCTAssertTrue(waitUntilHittable(saveButton, timeout: 5), "Save button should be hittable before tapping")
        saveButton.tap()

        let saveError = app.staticTexts["pc.skills.card.calendar.saveError"]
        XCTAssertTrue(saveError.waitForExistence(timeout: 5), "Saving invalid SKILL.md must display inline validation error")
        XCTAssertTrue(editor.exists, "Editor must remain open after validation error so user does not lose edits")

        let cancelButton = app.buttons["pc.skills.card.calendar.cancel"]
        XCTAssertTrue(cancelButton.waitForExistence(timeout: 5))
        scrollElementIntoVisibleViewport(
            cancelButton,
            in: skillsScrollView,
            app: app,
            minTopInset: 10,
            minBottomInset: 24
        )
        XCTAssertTrue(waitUntilHittable(cancelButton, timeout: 5), "Cancel button should be hittable before tapping")
        cancelButton.tap()
        XCTAssertTrue(
            waitForDisappearance(of: saveError, timeout: 5),
            "Cancelling edit must clear validation error"
        )

        // 逐层关闭回主界面
        app.buttons["pc.skills.close"].tap()
        XCTAssertTrue(settingsTitle.waitForExistence(timeout: 8))

        app.buttons["pc.settings.close"].tap()
        XCTAssertTrue(
            app.descendants(matching: .any)["pc.composer.textField"].waitForExistence(timeout: 8),
            "Should return cleanly to main chat view after closing settings"
        )
    }

    // MARK: - 4. 多语言验收（English & Japanese 界面无中文串味）

    private func assertNoHanCharacters(in app: XCUIApplication, screen: String) {
        let hanPattern = #"\p{Han}"#
        let texts = app.staticTexts.allElementsBoundByIndex
            .filter(\.exists)
            .map(\.label)
            .filter { !$0.isEmpty }
        for label in texts {
            XCTAssertNil(
                label.range(of: hanPattern, options: .regularExpression),
                "English \(screen) screen leaked Chinese/Han text: '\(label)'"
            )
        }
    }

    func testMultiLanguage_EnglishAndJapaneseUIHaveZeroChineseLeakage() {
        // 4A. English
        let enApp = launchApp(language: "en")
        let enHistoryBtn = enApp.buttons["pc.topBar.history"]
        XCTAssertTrue(enHistoryBtn.waitForExistence(timeout: 12))
        assertNoHanCharacters(in: enApp, screen: "Welcome")
        enHistoryBtn.tap()

        let enHistoryTitle = enApp.staticTexts["pc.history.title"]
        XCTAssertTrue(enHistoryTitle.waitForExistence(timeout: 8))
        XCTAssertEqual(enHistoryTitle.label, "History")
        assertNoHanCharacters(in: enApp, screen: "History")

        enApp.buttons["pc.history.settings"].tap()
        let enSettingsTitle = enApp.staticTexts["pc.settings.title"]
        XCTAssertTrue(enSettingsTitle.waitForExistence(timeout: 10))
        XCTAssertEqual(enSettingsTitle.label, "Settings")
        assertNoHanCharacters(in: enApp, screen: "Settings")

        enApp.buttons["pc.settings.tab.1"].tap()
        enApp.buttons["pc.settings.skillsRow"].tap()
        let enSkillsTitle = enApp.staticTexts["pc.skills.title"]
        XCTAssertTrue(enSkillsTitle.waitForExistence(timeout: 8))
        XCTAssertEqual(enSkillsTitle.label, "Skills")
        assertNoHanCharacters(in: enApp, screen: "Skills")
        enApp.terminate()

        // 4B. Japanese
        let jaApp = launchApp(language: "ja")
        let jaHistoryBtn = jaApp.buttons["pc.topBar.history"]
        XCTAssertTrue(jaHistoryBtn.waitForExistence(timeout: 12))
        jaHistoryBtn.tap()

        let jaHistoryTitle = jaApp.staticTexts["pc.history.title"]
        XCTAssertTrue(jaHistoryTitle.waitForExistence(timeout: 8))
        XCTAssertEqual(jaHistoryTitle.label, "履歴")

        jaApp.buttons["pc.history.settings"].tap()
        let jaSettingsTitle = jaApp.staticTexts["pc.settings.title"]
        XCTAssertTrue(jaSettingsTitle.waitForExistence(timeout: 10))
        XCTAssertEqual(jaSettingsTitle.label, "設定")

        jaApp.buttons["pc.settings.tab.1"].tap()
        jaApp.buttons["pc.settings.skillsRow"].tap()
        let jaSkillsTitle = jaApp.staticTexts["pc.skills.title"]
        XCTAssertTrue(jaSkillsTitle.waitForExistence(timeout: 8))
        XCTAssertEqual(jaSkillsTitle.label, "スキル")
        jaApp.terminate()
    }
}
