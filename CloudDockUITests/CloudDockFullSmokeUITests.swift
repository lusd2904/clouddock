import XCTest

final class CloudDockFullSmokeUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    override func tearDownWithError() throws {
        if let app, app.state != .notRunning {
            app.terminate()
        }
    }

    // MARK: - 启动辅助（离线隔离数据库，绝不触碰线上真实账号数据）

    private func launchOfflineApp(reset: Bool = true, extraEnv: [String: String] = [:]) -> XCUIApplication {
        let application = XCUIApplication()
        var args = ["--uitest-offline"]
        if reset {
            args.append("--uitest-reset")
        }
        application.launchArguments = args
        application.launchEnvironment = extraEnv
        application.launch()
        XCTAssertTrue(application.wait(for: .runningForeground, timeout: 15), "App 启动失败")
        // 首次通知权限系统弹窗自动处理（若有）
        dismissSystemAlertsIfNeeded()
        app = application
        return application
    }

    private func dismissSystemAlertsIfNeeded() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allowButtons = ["允许", "Allow", "好", "OK", "使用App时允许", "Allow While Using App"]
        for title in allowButtons {
            let btn = springboard.alerts.buttons[title]
            if btn.exists {
                btn.tap()
                sleep(1)
                break
            }
        }
    }

    private func assertForeground(_ message: String = "App 必须处于前台运行态，禁止闪退") {
        XCTAssertEqual(app.state, .runningForeground, message)
    }

    private func switchToDesktopPage(_ index: Int) {
        let dot = app.buttons["desktop.pageDot.\(index)"]
        XCTAssertTrue(dot.waitForExistence(timeout: 8), "未找到桌面页指示点 desktop.pageDot.\(index)")
        dot.tap()
        usleep(450_000)
        assertForeground("切换桌面页 \(index) 后不应闪退")
    }

    private func findAppTile(id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "app.tile.\(id)").firstMatch
    }

    private func findAppTile(named name: String) -> XCUIElement {
        let predicate = NSPredicate(format: "identifier BEGINSWITH 'app.tile.' AND label == %@", name)
        return app.descendants(matching: .any).matching(predicate).firstMatch
    }

    private func scrollUntilExists(_ element: XCUIElement, in container: XCUIElement? = nil, maxSwipes: Int = 8) -> Bool {
        if element.exists && element.isHittable { return true }
        let target: XCUIElement = container ?? app!
        for _ in 0..<maxSwipes {
            if element.exists && element.isHittable { return true }
            target.swipeUp()
            usleep(250_000)
        }
        return element.exists
    }

    private func scrollUpUntilExists(_ element: XCUIElement, in container: XCUIElement? = nil, maxSwipes: Int = 8) -> Bool {
        if element.exists && element.isHittable { return true }
        let target: XCUIElement = container ?? app!
        for _ in 0..<maxSwipes {
            if element.exists && element.isHittable { return true }
            target.swipeDown()
            usleep(250_000)
        }
        return element.exists
    }

    private func openSettingsFromHomeOrApps() {
        let settingsCard = app.buttons.matching(NSPredicate(format: "label CONTAINS '系统设置'")).firstMatch
        if settingsCard.exists && settingsCard.isHittable {
            settingsCard.tap()
        } else {
            switchToDesktopPage(1)
            let tile = findAppTile(id: "sys.settings")
            XCTAssertTrue(tile.waitForExistence(timeout: 6), "未找到系统设置图标")
            tile.tap()
        }
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 8), "未能进入设置页面")
        assertForeground("进入设置页后不应闪退")
    }

    private func navigateBackToSettingsRoot() {
        let backBtn = app.navigationBars.buttons.element(boundBy: 0)
        if backBtn.exists && backBtn.isHittable {
            backBtn.tap()
        }
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 6), "未能返回设置首页")
        assertForeground("返回设置首页后不应闪退")
    }

    private func clearAndType(_ field: XCUIElement, text: String) {
        XCTAssertTrue(field.waitForExistence(timeout: 6), "未找到输入框")
        field.tap()
        usleep(200_000)
        if let existing = field.value as? String,
           !existing.isEmpty,
           existing != field.placeholderValue {
            field.tap()
            let selectAll = app.menuItems["全选"]
            let selectAllEn = app.menuItems["Select All"]
            field.press(forDuration: 0.9)
            usleep(250_000)
            if selectAll.exists {
                selectAll.tap()
                field.typeText(XCUIKeyboardKey.delete.rawValue)
            } else if selectAllEn.exists {
                selectAllEn.tap()
                field.typeText(XCUIKeyboardKey.delete.rawValue)
            } else {
                let deleteString = String(repeating: XCUIKeyboardKey.delete.rawValue, count: existing.count + 4)
                field.typeText(deleteString)
            }
        }
        field.typeText(text)
    }

    private func tapNavBack() {
        let back = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(back.waitForExistence(timeout: 5), "未找到导航返回按钮")
        back.tap()
        usleep(350_000)
        assertForeground("导航返回后不应闪退")
    }

    private func dismissKeyboardIfPresent() {
        if app.keyboards.count > 0 {
            let doneBtn = app.toolbars.buttons["完成"].firstMatch
            if doneBtn.exists && doneBtn.isHittable {
                doneBtn.tap()
                usleep(350_000)
                return
            }
            let navBar = app.navigationBars.firstMatch
            if navBar.exists {
                navBar.tap()
                usleep(300_000)
            }
            if app.keyboards.count > 0 {
                app.swipeDown()
                usleep(350_000)
            }
        }
    }

    // MARK: - 测试 1 · 核心防崩复测：副屏长按应用 → 移除 → 确认移除（连续测不同应用，含冷/热 WebKit 沙箱路径！）

    func test01_LongPressRemoveAppNoCrash() throws {
        _ = launchOfflineApp(reset: true)
        switchToDesktopPage(1)

        // 1) 验证既有预置示例应用都在
        let statusTile = findAppTile(id: "example.status")
        XCTAssertTrue(statusTile.waitForExistence(timeout: 6), "副屏应存在示例站点 example.status")
        XCTAssertTrue(findAppTile(id: "example.docs").exists, "副屏应存在开源文档 example.docs")

        // 2) 长按 example.status → 移除 → 确认移除
        statusTile.press(forDuration: 0.6)
        let removeMenuBtn = app.buttons["移除"].firstMatch
        if !removeMenuBtn.waitForExistence(timeout: 3) {
            statusTile.press(forDuration: 0.9)
        }
        XCTAssertTrue(removeMenuBtn.waitForExistence(timeout: 5), "长按 example.status 应弹出「移除」菜单项")
        removeMenuBtn.tap()

        let confirmById1 = app.alerts.buttons["confirm.deleteApp"].firstMatch
        let confirmDeleteBtn = confirmById1.waitForExistence(timeout: 5) ? confirmById1 : app.alerts.buttons["确认移除"].firstMatch
        XCTAssertTrue(confirmDeleteBtn.waitForExistence(timeout: 5), "应弹出确认移除弹窗")
        confirmDeleteBtn.tap()

        // 断言 2 秒内 0 闪退且图标已消失
        sleep(2)
        assertForeground("移除 example.status 后 2 秒内发生闪退！")
        XCTAssertFalse(findAppTile(id: "example.status").exists, "example.status 应已从副屏网格消失")

        // 3) 进入设置 → 添加应用 → 新建「临时测试网页」(https://example.com，无 ssoGroup，直击冷启动 WebKit removeSandboxData 路径！)
        openSettingsFromHomeOrApps()
        let addAppRow = app.buttons["settings.addApp"]
        XCTAssertTrue(scrollUntilExists(addAppRow), "设置首页应存在添加应用入口")
        addAppRow.tap()
        XCTAssertTrue(app.navigationBars["添加应用"].waitForExistence(timeout: 6))

        let urlField = app.textFields["https://example.com"]
        clearAndType(urlField, text: "https://example.com")
        let nameField = app.textFields["应用名称"]
        clearAndType(nameField, text: "临时测试网页")

        let saveBtn = app.navigationBars["添加应用"].buttons["保存"]
        XCTAssertTrue(saveBtn.waitForExistence(timeout: 5))
        XCTAssertTrue(saveBtn.isEnabled, "填写网址后保存按钮应可用")
        saveBtn.tap()

        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 6), "保存应用后应返回设置页")
        // 点击 3D 云朵回桌面
        let cloudBtn = app.buttons["dock.homeCloud"]
        XCTAssertTrue(cloudBtn.waitForExistence(timeout: 5))
        cloudBtn.tap()
        usleep(450_000)
        switchToDesktopPage(1)

        // 4) 长按「临时测试网页」→ 移除 → 确认移除（此时尚未打开过任何 WKWebView，实测冷启动 WebKit 防崩！）
        let tempTile = findAppTile(named: "临时测试网页")
        XCTAssertTrue(scrollUntilExists(tempTile), "副屏应渲染出新建的「临时测试网页」")
        tempTile.press(forDuration: 0.6)
        let removeMenuBtn2 = app.buttons["移除"].firstMatch
        if !removeMenuBtn2.waitForExistence(timeout: 3) {
            tempTile.press(forDuration: 0.9)
        }
        XCTAssertTrue(removeMenuBtn2.waitForExistence(timeout: 5), "长按临时测试网页应弹出「移除」")
        removeMenuBtn2.tap()

        let confirmById2 = app.alerts.buttons["confirm.deleteApp"].firstMatch
        let confirmDeleteBtn2 = confirmById2.waitForExistence(timeout: 5) ? confirmById2 : app.alerts.buttons["确认移除"].firstMatch
        XCTAssertTrue(confirmDeleteBtn2.waitForExistence(timeout: 5), "第二次移除应弹出确认移除弹窗")
        confirmDeleteBtn2.tap()

        sleep(2)
        assertForeground("移除「临时测试网页」（冷启动独立沙箱）后 2 秒内发生闪退！")
        XCTAssertFalse(findAppTile(named: "临时测试网页").exists, "「临时测试网页」应已彻底消失")

        // 5) 加测热沙箱删除：新建「临时已开网页」→ 打开加载 WebView 创建真实磁盘沙箱 → 返回桌面 → 长按移除 → 断言 0 闪退！
        openSettingsFromHomeOrApps()
        let addAppRow3 = app.buttons["settings.addApp"]
        XCTAssertTrue(scrollUntilExists(addAppRow3))
        addAppRow3.tap()
        XCTAssertTrue(app.navigationBars["添加应用"].waitForExistence(timeout: 6))
        clearAndType(app.textFields["https://example.com"], text: "https://example.com")
        clearAndType(app.textFields["应用名称"], text: "临时已开网页")
        app.navigationBars["添加应用"].buttons["保存"].tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 6))
        app.buttons["dock.homeCloud"].tap()
        usleep(450_000)
        switchToDesktopPage(1)

        let warmTile = findAppTile(named: "临时已开网页")
        XCTAssertTrue(scrollUntilExists(warmTile), "副屏应存在「临时已开网页」")
        warmTile.tap()
        sleep(2)
        assertForeground("打开「临时已开网页」不应闪退")
        app.buttons["dock.homeCloud"].tap()
        usleep(450_000)
        switchToDesktopPage(1)

        let warmTileAgain = findAppTile(named: "临时已开网页")
        XCTAssertTrue(scrollUntilExists(warmTileAgain))
        warmTileAgain.press(forDuration: 0.6)
        let removeMenuBtn3 = app.buttons["移除"].firstMatch
        if !removeMenuBtn3.waitForExistence(timeout: 3) {
            warmTileAgain.press(forDuration: 0.9)
        }
        XCTAssertTrue(removeMenuBtn3.waitForExistence(timeout: 5))
        removeMenuBtn3.tap()
        let confirmById3 = app.alerts.buttons["confirm.deleteApp"].firstMatch
        let confirmDeleteBtn3 = confirmById3.waitForExistence(timeout: 5) ? confirmById3 : app.alerts.buttons["确认移除"].firstMatch
        XCTAssertTrue(confirmDeleteBtn3.waitForExistence(timeout: 5))
        confirmDeleteBtn3.tap()

        sleep(2)
        assertForeground("移除已打开过的「临时已开网页」（热沙箱清理）后 2 秒内发生闪退！")
        XCTAssertFalse(findAppTile(named: "临时已开网页").exists, "「临时已开网页」应已彻底消失")
    }

    // MARK: - 测试 2 · 桌面小组件完整闭环（表单新建 + 主屏渲染 + 长按删除）

    func test02_HomeWidgetCreateRenderDeleteNoCrash() throws {
        _ = launchOfflineApp(reset: true)
        switchToDesktopPage(0)

        let addWidgetBtn = app.buttons["home.addWidget"]
        XCTAssertTrue(scrollUntilExists(addWidgetBtn), "主屏应存在添加小组件按钮 home.addWidget")
        addWidgetBtn.tap()

        XCTAssertTrue(app.navigationBars["新建小组件"].waitForExistence(timeout: 6), "应弹出新建小组件编辑器")

        // 表单填写标题「测试指标卡」直接保存（无需手敲 JSON）
        let titleField = app.textFields["标题"]
        clearAndType(titleField, text: "测试指标卡")

        let saveBtn = app.navigationBars["新建小组件"].buttons["保存"]
        XCTAssertTrue(saveBtn.waitForExistence(timeout: 5))
        XCTAssertTrue(saveBtn.isEnabled, "填写标题后小组件保存按钮应直接可用")
        saveBtn.tap()

        // 断言主屏渲染出「测试指标卡」
        let widgetTitle = app.staticTexts["测试指标卡"].firstMatch
        XCTAssertTrue(scrollUpUntilExists(widgetTitle) || scrollUntilExists(widgetTitle), "主屏应渲染出「测试指标卡」")
        assertForeground("保存小组件后不应闪退")

        // 长按该卡片 → 点「删除小组件」→ 确认删除
        widgetTitle.press(forDuration: 0.75)
        let deleteMenuBtn = app.buttons.matching(NSPredicate(format: "label CONTAINS '删除'")).firstMatch
        XCTAssertTrue(deleteMenuBtn.waitForExistence(timeout: 5), "长按小组件应弹出删除菜单")
        deleteMenuBtn.tap()

        let confirmWidgetById = app.alerts.buttons["confirm.deleteWidget"].firstMatch
        let confirmBtn = confirmWidgetById.waitForExistence(timeout: 5) ? confirmWidgetById : app.alerts.buttons["确认删除"].firstMatch
        XCTAssertTrue(confirmBtn.waitForExistence(timeout: 5), "应弹出删除小组件确认弹窗")
        confirmBtn.tap()

        sleep(2)
        assertForeground("删除小组件后 2 秒内发生闪退！")
        XCTAssertFalse(app.staticTexts["测试指标卡"].exists, "「测试指标卡」应已从主屏消失")
    }

    // MARK: - 测试 3 · 极简人话设置页全子页逐一进入与返回测试（全覆盖 11 个入口 + 0 黑话断言）

    func test03_SettingsPlainLanguageAndAll11Subpages() throws {
        _ = launchOfflineApp(reset: true)
        openSettingsFromHomeOrApps()

        // 校验设置首页绝不含任何残留黑话
        let forbiddenWords = ["云翼", "工坊", "探针", "诊断台", "SDUI", "CloudFlow", "Circle Store", "Wi-Fi Drop", "WebDAV"]
        var collectedTexts: [String] = []
        func harvestVisibleTexts() {
            for el in app.staticTexts.allElementsBoundByIndex where el.exists {
                collectedTexts.append(el.label)
            }
            for el in app.buttons.allElementsBoundByIndex where el.exists {
                collectedTexts.append(el.label)
            }
        }
        harvestVisibleTexts()
        app.swipeUp()
        usleep(300_000)
        harvestVisibleTexts()
        app.swipeDown()
        usleep(300_000)

        let combinedSettingsHomeText = collectedTexts.joined(separator: "\n")
        for word in forbiddenWords {
            XCTAssertFalse(
                combinedSettingsHomeText.contains(word),
                "设置首页发现残留黑话「\(word)」！完整文本：\n\(combinedSettingsHomeText)"
            )
        }

        // 1. settings.addApp：切换「网页 / 原生页面 / 离线包」3 个 Tab，并创建原生页面「复盘测试页」
        let addAppBtn = app.buttons["settings.addApp"]
        XCTAssertTrue(scrollUpUntilExists(addAppBtn) || scrollUntilExists(addAppBtn), "未找到 settings.addApp")
        addAppBtn.tap()
        XCTAssertTrue(app.navigationBars["添加应用"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.buttons["网页"].exists, "应有「网页」Tab")
        XCTAssertTrue(app.buttons["原生页面"].exists, "应有「原生页面」Tab")
        XCTAssertTrue(app.buttons["离线包"].exists, "应有「离线包」Tab")

        app.buttons["离线包"].tap()
        usleep(250_000)
        assertForeground("切换到离线包 Tab 不应闪退")

        app.buttons["原生页面"].tap()
        usleep(250_000)
        assertForeground("切换到原生页面 Tab 不应闪退")

        let nativeNameField = app.textFields["页面名称"]
        clearAndType(nativeNameField, text: "复盘测试页")
        let createBtn = app.navigationBars["添加应用"].buttons["创建"]
        XCTAssertTrue(createBtn.waitForExistence(timeout: 5))
        createBtn.tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 6), "创建原生页面后应返回设置首页")
        assertForeground("创建原生页面后不应闪退")

        // 2. settings.widgets
        let widgetsBtn = app.buttons["settings.widgets"]
        XCTAssertTrue(scrollUntilExists(widgetsBtn) || scrollUpUntilExists(widgetsBtn))
        widgetsBtn.tap()
        XCTAssertTrue(app.navigationBars["桌面小组件"].waitForExistence(timeout: 6))
        navigateBackToSettingsRoot()

        // 3. settings.autoLogin
        let autoLoginBtn = app.buttons["settings.autoLogin"]
        XCTAssertTrue(scrollUntilExists(autoLoginBtn) || scrollUpUntilExists(autoLoginBtn))
        autoLoginBtn.tap()
        XCTAssertTrue(app.navigationBars["自动登录"].waitForExistence(timeout: 6))
        navigateBackToSettingsRoot()

        // 4. settings.downloads
        let downloadsBtn = app.buttons["settings.downloads"]
        XCTAssertTrue(scrollUntilExists(downloadsBtn) || scrollUpUntilExists(downloadsBtn))
        downloadsBtn.tap()
        XCTAssertTrue(app.navigationBars["下载的文件"].waitForExistence(timeout: 6))
        navigateBackToSettingsRoot()

        // 5. settings.appearance（验证 6 套图标网格渲染正常）
        let appearanceBtn = app.buttons["settings.appearance"]
        XCTAssertTrue(scrollUntilExists(appearanceBtn))
        appearanceBtn.tap()
        XCTAssertTrue(app.navigationBars["壁纸与图标"].waitForExistence(timeout: 6))
        let iconNames = ["默认极夜", "晴空云蓝", "落日熔金", "赤霞朱红", "液态钛银", "极简暗曜"]
        XCTAssertTrue(scrollUntilExists(app.staticTexts["默认极夜"]), "应渲染 6 套图标网格")
        for iconName in iconNames {
            XCTAssertTrue(
                app.buttons.matching(NSPredicate(format: "label CONTAINS %@", iconName)).firstMatch.exists
                    || app.staticTexts[iconName].exists,
                "壁纸与图标页缺少图标选项「\(iconName)」"
            )
        }
        navigateBackToSettingsRoot()

        // 6. settings.privacy
        let privacyBtn = app.buttons["settings.privacy"]
        XCTAssertTrue(scrollUntilExists(privacyBtn))
        privacyBtn.tap()
        XCTAssertTrue(app.navigationBars["应用锁"].waitForExistence(timeout: 6))
        navigateBackToSettingsRoot()

        // 7. settings.store
        let storeBtn = app.buttons["settings.store"]
        XCTAssertTrue(scrollUntilExists(storeBtn))
        storeBtn.tap()
        XCTAssertTrue(app.navigationBars["应用市场"].waitForExistence(timeout: 6))
        navigateBackToSettingsRoot()

        // 8. settings.flows（验证开箱模板）
        let flowsBtn = app.buttons["settings.flows"]
        XCTAssertTrue(scrollUntilExists(flowsBtn))
        flowsBtn.tap()
        XCTAssertTrue(app.navigationBars["自动任务"].waitForExistence(timeout: 6))
        XCTAssertTrue(
            app.staticTexts["一键添加常用模板"].waitForExistence(timeout: 5)
                || app.buttons.matching(NSPredicate(format: "label CONTAINS '高优消息自动语音播报'")).firstMatch.exists,
            "自动任务页应展示开箱模板"
        )
        navigateBackToSettingsRoot()

        // 9. settings.wifiDrop（开启传输 → 验证二维码与 http:// 地址 → 停止）
        let wifiBtn = app.buttons["settings.wifiDrop"]
        XCTAssertTrue(scrollUntilExists(wifiBtn))
        wifiBtn.tap()
        XCTAssertTrue(app.navigationBars["电脑传文件"].waitForExistence(timeout: 6))

        let startTransferBtn = app.buttons.matching(NSPredicate(format: "label CONTAINS '开启传输'")).firstMatch
        XCTAssertTrue(startTransferBtn.waitForExistence(timeout: 5), "应有「开启传输」按钮")
        startTransferBtn.tap()

        let httpLabel = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'http://'")).firstMatch
        XCTAssertTrue(httpLabel.waitForExistence(timeout: 8), "开启传输后应出现 http:// 局域网地址")
        XCTAssertTrue(app.staticTexts["扫码或输入上方网址即可直连"].waitForExistence(timeout: 5), "开启传输后应渲染二维码提示")
        assertForeground("开启电脑传文件后不应闪退")

        let stopTransferBtn = app.buttons.matching(NSPredicate(format: "label CONTAINS '停止服务'")).firstMatch
        XCTAssertTrue(stopTransferBtn.waitForExistence(timeout: 5), "应出现「停止服务」按钮")
        stopTransferBtn.tap()
        usleep(400_000)
        assertForeground("停止电脑传文件后不应闪退")
        navigateBackToSettingsRoot()

        // 10. settings.scanner（验证模拟器降级选图界面正常不崩溃）
        let scannerBtn = app.buttons["settings.scanner"]
        XCTAssertTrue(scrollUntilExists(scannerBtn))
        scannerBtn.tap()
        XCTAssertTrue(app.navigationBars["扫描文档"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts["拍照扫描文档或从相册选图"].waitForExistence(timeout: 5), "扫描文档页应正常渲染降级选图界面")
        assertForeground("进入扫描文档页不应闪退")
        navigateBackToSettingsRoot()

        // 11. settings.developer（验证开放接口文档、复制给 AI、网页脚本、权限管理、极客工具箱）
        let devBtn = app.buttons["settings.developer"]
        XCTAssertTrue(scrollUntilExists(devBtn))
        devBtn.tap()
        XCTAssertTrue(app.navigationBars["开发者选项"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts["开放接口文档"].waitForExistence(timeout: 5) || app.buttons.matching(NSPredicate(format: "label CONTAINS '开放接口文档'")).firstMatch.exists, "开发者选项应包含「开放接口文档」")
        XCTAssertTrue(app.buttons["复制给 AI"].waitForExistence(timeout: 5), "开发者选项应包含「复制给 AI」")

        // 11a. 网页脚本与样式
        let scriptsBtn = app.buttons.matching(NSPredicate(format: "label CONTAINS '网页脚本与样式'")).firstMatch
        XCTAssertTrue(scrollUntilExists(scriptsBtn))
        scriptsBtn.tap()
        XCTAssertTrue(app.navigationBars["网页脚本与样式"].waitForExistence(timeout: 6))
        tapNavBack()
        XCTAssertTrue(app.navigationBars["开发者选项"].waitForExistence(timeout: 6))

        // 11b. 应用权限管理
        let permBtn = app.buttons.matching(NSPredicate(format: "label CONTAINS '应用权限管理'")).firstMatch
        XCTAssertTrue(scrollUntilExists(permBtn))
        permBtn.tap()
        XCTAssertTrue(app.navigationBars["应用权限管理"].waitForExistence(timeout: 6))
        tapNavBack()
        XCTAssertTrue(app.navigationBars["开发者选项"].waitForExistence(timeout: 6))

        // 11c. 极客工具箱
        let devboxBtn = app.buttons.matching(NSPredicate(format: "label CONTAINS '极客工具箱'")).firstMatch
        XCTAssertTrue(scrollUntilExists(devboxBtn))
        devboxBtn.tap()
        XCTAssertTrue(app.navigationBars["极客工具箱"].waitForExistence(timeout: 6))
        sleep(1)
        assertForeground("打开极客工具箱不应闪退")
        tapNavBack()
        XCTAssertTrue(app.navigationBars["开发者选项"].waitForExistence(timeout: 6))

        navigateBackToSettingsRoot()
    }

    // MARK: - 测试 4 · 原生页面（SDUI + Charts）舞台实测

    func test04_NativeSDUIChartsAndFormStage() throws {
        // 先保留测试 3 创建的「复盘测试页」或独立自建确保本用例可单独重跑
        _ = launchOfflineApp(reset: true)
        openSettingsFromHomeOrApps()

        let addAppBtn = app.buttons["settings.addApp"]
        XCTAssertTrue(addAppBtn.waitForExistence(timeout: 5))
        addAppBtn.tap()
        XCTAssertTrue(app.navigationBars["添加应用"].waitForExistence(timeout: 6))
        app.buttons["原生页面"].tap()
        usleep(250_000)
        clearAndType(app.textFields["页面名称"], text: "复盘测试页")
        app.navigationBars["添加应用"].buttons["创建"].tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 6))

        // 回桌面切副屏打开「复盘测试页」
        app.buttons["dock.homeCloud"].tap()
        usleep(400_000)
        switchToDesktopPage(1)

        let nativeTile = findAppTile(named: "复盘测试页")
        XCTAssertTrue(scrollUntilExists(nativeTile), "副屏应存在「复盘测试页」")
        nativeTile.tap()

        XCTAssertTrue(app.navigationBars["复盘测试页"].waitForExistence(timeout: 8), "应打开原生页面舞台「复盘测试页」")
        XCTAssertTrue(app.staticTexts["当日盈亏"].waitForExistence(timeout: 5), "应渲染原生指标卡「当日盈亏」")
        XCTAssertTrue(app.staticTexts["近 7 日组合净值走势"].waitForExistence(timeout: 5), "应渲染原生 Swift Charts 走势图")

        // 滑动操作开关与多行输入框
        let toggle = app.switches.firstMatch
        if scrollUntilExists(toggle) {
            toggle.tap()
            usleep(200_000)
        }

        let textEditor = app.textViews.firstMatch
        XCTAssertTrue(scrollUntilExists(textEditor), "应存在原生复盘笔记输入框")
        textEditor.tap()
        textEditor.typeText("今日收盘复盘自动化测试通过")
        usleep(300_000)
        assertForeground("原生页面输入文字不应闪退")

        // 收起键盘以显示底栏 3D 云朵
        dismissKeyboardIfPresent()
        let cloudBtn = app.buttons["dock.homeCloud"]
        XCTAssertTrue(cloudBtn.waitForExistence(timeout: 6), "收起键盘后底栏 3D 云朵应可见")
        cloudBtn.tap()

        XCTAssertTrue(app.buttons["desktop.pageDot.0"].waitForExistence(timeout: 6), "点击 3D 云朵应顺利返回桌面")
        assertForeground("从原生页面返回桌面不应闪退")
    }

    // MARK: - 测试 5 · 普通网页子应用 + 长按 3D 云朵呼出「网页工具」实测

    func test05_WebAppStageAndLongPressCloudWebTools() throws {
        _ = launchOfflineApp(reset: true)
        switchToDesktopPage(1)

        let sampleTile = findAppTile(id: "example.status")
        XCTAssertTrue(sampleTile.waitForExistence(timeout: 6), "副屏应存在示例站点")
        sampleTile.tap()

        sleep(2)
        assertForeground("打开网页子应用不应闪退")

        // 长按 3D 云朵呼出「网页工具」
        let cloudBtn = app.buttons["dock.homeCloud"]
        XCTAssertTrue(cloudBtn.waitForExistence(timeout: 6), "子应用底栏应存在 3D 云朵 dock.homeCloud")
        cloudBtn.press(forDuration: 0.9)

        XCTAssertTrue(app.navigationBars["网页工具"].waitForExistence(timeout: 6), "长按 3D 云朵应呼出「网页工具」面板")
        let expectedItems = ["刷新", "复制链接", "分享", "朗读", "拦截广告", "存为 PDF", "切换账号"]
        for item in expectedItems {
            let found = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", item)).firstMatch.exists
                || app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", item)).firstMatch.exists
                || app.switches.matching(NSPredicate(format: "label CONTAINS %@", item)).firstMatch.exists
            if !found {
                app.swipeUp()
                usleep(250_000)
            }
            let foundAfterScroll = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", item)).firstMatch.exists
                || app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", item)).firstMatch.exists
                || app.switches.matching(NSPredicate(format: "label CONTAINS %@", item)).firstMatch.exists
            XCTAssertTrue(foundAfterScroll, "网页工具面板缺少「\(item)」")
        }

        // 关闭面板并轻点云朵回桌面
        let doneBtn = app.navigationBars["网页工具"].buttons["完成"]
        XCTAssertTrue(doneBtn.waitForExistence(timeout: 5))
        doneBtn.tap()
        usleep(450_000)

        XCTAssertTrue(cloudBtn.waitForExistence(timeout: 5))
        cloudBtn.tap()
        XCTAssertTrue(app.buttons["desktop.pageDot.0"].waitForExistence(timeout: 6), "轻点 3D 云朵应返回桌面")
        assertForeground("关闭网页工具并返回桌面不应闪退")
    }

    // MARK: - 测试 6 · 全局搜索命令栏实测

    func test06_GlobalSpotlightCalculatorAndAppSearch() throws {
        _ = launchOfflineApp(reset: true)

        let spotlightBtn = app.buttons["desktop.spotlightButton"]
        XCTAssertTrue(spotlightBtn.waitForExistence(timeout: 6), "顶栏应存在全局搜索按钮 desktop.spotlightButton")
        spotlightBtn.tap()

        XCTAssertTrue(app.navigationBars["全局搜索"].waitForExistence(timeout: 6), "应弹出全局搜索面板")
        let searchField = app.textFields.firstMatch
        XCTAssertTrue(searchField.waitForExistence(timeout: 5), "应存在全局搜索输入框")
        searchField.tap()
        searchField.typeText("128*36")

        let calcResult = app.staticTexts.matching(NSPredicate(format: "label CONTAINS '4608'")).firstMatch
        let calcBtnResult = app.buttons.matching(NSPredicate(format: "label CONTAINS '4608'")).firstMatch
        XCTAssertTrue(
            calcResult.waitForExistence(timeout: 5) || calcBtnResult.waitForExistence(timeout: 2),
            "输入 128*36 应实时算出 4608"
        )

        // 清空再搜「开源」
        clearAndType(searchField, text: "开源")
        let docsResult = app.staticTexts.matching(NSPredicate(format: "label CONTAINS '开源文档'")).firstMatch
        let docsBtnResult = app.buttons.matching(NSPredicate(format: "label CONTAINS '开源文档'")).firstMatch
        XCTAssertTrue(
            docsResult.waitForExistence(timeout: 5) || docsBtnResult.waitForExistence(timeout: 2),
            "输入「开源」应实时搜出「开源文档」"
        )

        app.navigationBars["全局搜索"].buttons["关闭"].tap()
        XCTAssertTrue(app.buttons["desktop.spotlightButton"].waitForExistence(timeout: 5))
        assertForeground("关闭全局搜索后不应闪退")
    }

    // MARK: - 测试 7 · 消息中心实测

    func test07_MessageCenterStability() throws {
        _ = launchOfflineApp(reset: true)
        switchToDesktopPage(1)

        let msgTile = findAppTile(id: "sys.messages")
        XCTAssertTrue(msgTile.waitForExistence(timeout: 6), "副屏应存在消息中心图标")
        msgTile.tap()

        let msgNav = app.navigationBars.matching(NSPredicate(format: "identifier BEGINSWITH '消息中心'")).firstMatch
        XCTAssertTrue(msgNav.waitForExistence(timeout: 6), "应进入消息中心页面")
        assertForeground("进入消息中心不应闪退")

        // 验证工具栏菜单按钮可正常响应
        let menuBtn = msgNav.buttons.element(boundBy: msgNav.buttons.count - 1)
        if menuBtn.exists && menuBtn.isHittable {
            menuBtn.tap()
            usleep(400_000)
            assertForeground("点击消息中心工具栏菜单不应闪退")
            // 点击顶部空白或取消关闭菜单
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.2)).tap()
            usleep(300_000)
        }

        app.buttons["dock.homeCloud"].tap()
        XCTAssertTrue(app.buttons["desktop.pageDot.0"].waitForExistence(timeout: 6), "从消息中心点击云朵应返回桌面")
        assertForeground("离开消息中心后不应闪退")
    }
}
