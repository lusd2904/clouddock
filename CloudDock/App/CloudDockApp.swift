import SwiftData
import SwiftUI

@main
struct CloudDockApp: App {
    let modelContainer: ModelContainer
    private let isRunningUnitTests: Bool

    init() {
        let env = ProcessInfo.processInfo.environment
        let args = ProcessInfo.processInfo.arguments
        let runningUnitTests = env["XCTestConfigurationFilePath"] != nil && !args.contains("--uitest-offline")
        self.isRunningUnitTests = runningUnitTests
        if !runningUnitTests {
            AppLog.app.info("CloudDock 启动初始化")
            LocalNotificationService.shared.configure()
        }
        self.modelContainer = Self.makeSafeModelContainer(forceInMemory: runningUnitTests)
    }

    var body: some Scene {
        WindowGroup {
            if isRunningUnitTests {
                Color.clear
            } else {
                RootContainerView()
            }
        }
        .modelContainer(modelContainer)
        .commands {
            CloudDockCommands()
        }
    }

    /// 显式注册全部 12 张 SwiftData 模型表，并提供 Schema 损坏兜底防启动崩溃
    private static func makeSafeModelContainer(forceInMemory: Bool = false) -> ModelContainer {
        let schema = Schema([
            CloudApp.self,
            CloudMessage.self,
            AutoLoginRule.self,
            CloudWidget.self,
            CloudUserScript.self,
            CloudWebhookAction.self,
            CloudClipItem.self,
            CloudReadLaterItem.self,
            SiteElementBlockRule.self,
            AppPermissionGrant.self,
            CloudFlowRule.self,
            OfflineReleaseRecord.self
        ])

        if forceInMemory {
            let memoryConfig = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
            return try! ModelContainer(for: schema, configurations: [memoryConfig])
        }

        #if DEBUG
        let launchArgs = ProcessInfo.processInfo.arguments
        if launchArgs.contains("--uitest-offline") {
            let testURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("clouddock-uitest.store")
            if launchArgs.contains("--uitest-reset") {
                let fm = FileManager.default
                for url in [
                    testURL,
                    URL(fileURLWithPath: testURL.path + "-wal"),
                    URL(fileURLWithPath: testURL.path + "-shm")
                ] where fm.fileExists(atPath: url.path) {
                    try? fm.removeItem(at: url)
                }
            }
            let testConfig = ModelConfiguration(schema: schema, url: testURL)
            if let testContainer = try? ModelContainer(for: schema, configurations: [testConfig]) {
                return testContainer
            }
        }
        #endif

        let persistentConfig = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)
        if let container = try? ModelContainer(for: schema, configurations: [persistentConfig]) {
            return container
        }

        // 若本地持久化存储损坏，清理旧库文件并重建持久化容器
        AppLog.app.error("SwiftData 持久化容器加载失败，正在清理旧存储并尝试重建")
        let storeURL = persistentConfig.url
        let fm = FileManager.default
        let relatedURLs = [
            storeURL,
            URL(fileURLWithPath: storeURL.path + "-wal"),
            URL(fileURLWithPath: storeURL.path + "-shm")
        ]
        for fileURL in relatedURLs where fm.fileExists(atPath: fileURL.path) {
            try? fm.removeItem(at: fileURL)
        }

        if let recovered = try? ModelContainer(for: schema, configurations: [persistentConfig]) {
            return recovered
        }

        // 终极内存容器兜底，确保 App 绝不因存储异常闪退
        AppLog.app.fault("SwiftData 持久化容器重建失败，已降级为内存存储模式")
        let memoryConfig = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        return try! ModelContainer(for: schema, configurations: [memoryConfig])
    }
}
