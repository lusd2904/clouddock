import XCTest

/// 只读线上验收截图工具（默认跳过，仅在显式注入 TEST_RUNNER_CLOUDDOCK_RUN_LIVE_CAPTURE=1 时执行；绝不修改或删除任何云端数据）
final class CloudDockLiveScreenshotCapture: XCTestCase {
    private let outputDir = (NSTemporaryDirectory() as NSString).appendingPathComponent("clouddock_qa_screenshots")

    override func setUpWithError() throws {
        continueAfterFailure = false
        guard ProcessInfo.processInfo.environment["CLOUDDOCK_RUN_LIVE_CAPTURE"] == "1" else {
            throw XCTSkip("仅在显式指定线上只读截图验收时运行")
        }
        try FileManager.default.createDirectory(atPath: outputDir, withIntermediateDirectories: true)
    }

    private func saveScreenshot(named filename: String) throws {
        let data = XCUIScreen.main.screenshot().pngRepresentation
        let url = URL(fileURLWithPath: outputDir).appendingPathComponent(filename)
        try data.write(to: url, options: .atomic)
    }

    private func scrollUntilHittable(_ element: XCUIElement, in app: XCUIApplication, maxSwipes: Int = 6) -> Bool {
        if element.exists && element.isHittable { return true }
        for _ in 0..<maxSwipes {
            if element.exists && element.isHittable { return true }
            app.swipeUp()
            usleep(300_000)
        }
        return element.exists
    }

    /// 线上只读截取 04_developer.png 与 05_store.png（绝不增删改云端数据）
    func testCaptureLiveDeveloperAndStore() throws {
        let app = XCUIApplication()
        app.launchEnvironment = ["CLOUDDOCK_OPEN_SETTINGS": "1"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 10))
        // 等待线上账号会话恢复与云端只读拉取完成
        sleep(4)

        // 04_developer.png
        let devBtn = app.buttons["settings.developer"]
        XCTAssertTrue(scrollUntilHittable(devBtn, in: app), "设置页未找到开发者选项")
        devBtn.tap()
        XCTAssertTrue(app.navigationBars["开发者选项"].waitForExistence(timeout: 8))
        sleep(1)
        try saveScreenshot(named: "04_developer.png")

        // 返回设置首页
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 8))

        // 05_store.png（线上应用市场，展示云端「金融每日复盘」示范包）
        let storeBtn = app.buttons["settings.store"]
        if !storeBtn.exists || !storeBtn.isHittable {
            app.swipeUp()
            usleep(300_000)
        }
        XCTAssertTrue(scrollUntilHittable(storeBtn, in: app), "设置页未找到应用市场")
        storeBtn.tap()
        XCTAssertTrue(app.navigationBars["应用市场"].waitForExistence(timeout: 8))
        // 等待云端应用市场列表拉取完成
        let demoPkg = app.staticTexts.matching(NSPredicate(format: "label CONTAINS '金融每日复盘'")).firstMatch
        _ = demoPkg.waitForExistence(timeout: 10)
        sleep(1)
        try saveScreenshot(named: "05_store.png")

        app.terminate()
    }

    /// 离线隔离态截取 06_sdui_native.png（原生页面 Charts 图表与表单渲染效果，零污染线上账号）
    func testCaptureOfflineSDUINativeCharts() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--uitest-offline", "--uitest-reset"]
        app.launchEnvironment = ["CLOUDDOCK_OPEN_SETTINGS": "1"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 10))

        // 创建内置「金融每日复盘台」原生页面模板
        let addBtn = app.buttons["settings.addApp"]
        XCTAssertTrue(addBtn.waitForExistence(timeout: 6))
        addBtn.tap()
        XCTAssertTrue(app.navigationBars["添加应用"].waitForExistence(timeout: 6))
        app.buttons["原生页面"].tap()
        usleep(350_000)
        app.navigationBars["添加应用"].buttons["创建"].tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 6))

        // 回到桌面副屏并打开「金融每日复盘台」
        app.buttons["dock.homeCloud"].tap()
        usleep(450_000)
        app.buttons["desktop.pageDot.1"].tap()
        usleep(450_000)

        let nativeTile = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'app.tile.' AND label == '金融每日复盘台'"))
            .firstMatch
        XCTAssertTrue(scrollUntilHittable(nativeTile, in: app), "副屏应存在金融每日复盘台")
        nativeTile.tap()
        XCTAssertTrue(app.navigationBars["金融每日复盘台"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["近 7 日组合净值走势"].waitForExistence(timeout: 6))
        // 慢速精确拖动，避免惯性滑过图表标题，同时展现指标卡、完整 Charts 曲线图与下方表单控件
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.62))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.34))
        start.press(forDuration: 0.2, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.15)
        sleep(1)
        try saveScreenshot(named: "06_sdui_native.png")

        app.terminate()
    }
}
