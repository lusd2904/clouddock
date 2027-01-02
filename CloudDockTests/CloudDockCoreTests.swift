import XCTest
import zlib
@testable import CloudDock

final class CloudDockCoreTests: XCTestCase {

    // MARK: - Helpers: 内存构建标准 Stored PKZIP 测试包

    private struct ZipEntrySpec {
        let name: String
        let content: Data
        let isSymlink: Bool
        let corruptCRC: Bool

        init(name: String, content: String, isSymlink: Bool = false, corruptCRC: Bool = false) {
            self.name = name
            self.content = Data(content.utf8)
            self.isSymlink = isSymlink
            self.corruptCRC = corruptCRC
        }
    }

    private func buildStoredZip(entries: [ZipEntrySpec]) -> Data {
        var output = Data()
        var centralDirectory = Data()

        func appendUInt16(_ buf: inout Data, _ val: UInt16) {
            buf.append(UInt8(val & 0xFF))
            buf.append(UInt8((val >> 8) & 0xFF))
        }
        func appendUInt32(_ buf: inout Data, _ val: UInt32) {
            buf.append(UInt8(val & 0xFF))
            buf.append(UInt8((val >> 8) & 0xFF))
            buf.append(UInt8((val >> 16) & 0xFF))
            buf.append(UInt8((val >> 24) & 0xFF))
        }

        for entry in entries {
            let nameData = Data(entry.name.utf8)
            let localOffset = UInt32(output.count)
            var crc: UInt32 = 0
            if !entry.content.isEmpty {
                entry.content.withUnsafeBytes { raw in
                    if let base = raw.bindMemory(to: Bytef.self).baseAddress {
                        crc = UInt32(truncatingIfNeeded: zlib.crc32(0, base, uInt(entry.content.count)))
                    }
                }
            }
            if entry.corruptCRC {
                crc ^= 0xFFFF_FFFF
            }
            let size = UInt32(entry.content.count)

            // Local file header
            appendUInt32(&output, 0x04034b50)
            appendUInt16(&output, 20) // version needed
            appendUInt16(&output, 0)  // flags
            appendUInt16(&output, 0)  // stored
            appendUInt16(&output, 0)  // mod time
            appendUInt16(&output, 0)  // mod date
            appendUInt32(&output, crc)
            appendUInt32(&output, size)
            appendUInt32(&output, size)
            appendUInt16(&output, UInt16(nameData.count))
            appendUInt16(&output, 0)  // extra len
            output.append(nameData)
            output.append(entry.content)

            // Central directory header
            appendUInt32(&centralDirectory, 0x02014b50)
            appendUInt16(&centralDirectory, (3 << 8) | 20) // Unix host OS + version 2.0
            appendUInt16(&centralDirectory, 20)
            appendUInt16(&centralDirectory, 0)
            appendUInt16(&centralDirectory, 0) // stored
            appendUInt16(&centralDirectory, 0)
            appendUInt16(&centralDirectory, 0)
            appendUInt32(&centralDirectory, crc)
            appendUInt32(&centralDirectory, size)
            appendUInt32(&centralDirectory, size)
            appendUInt16(&centralDirectory, UInt16(nameData.count))
            appendUInt16(&centralDirectory, 0) // extra
            appendUInt16(&centralDirectory, 0) // comment
            appendUInt16(&centralDirectory, 0) // disk start
            appendUInt16(&centralDirectory, 0) // internal attrs
            let extAttrs: UInt32 = entry.isSymlink ? (0xA1FF << 16) : (0x81A4 << 16)
            appendUInt32(&centralDirectory, extAttrs)
            appendUInt32(&centralDirectory, localOffset)
            centralDirectory.append(nameData)
        }

        let cdOffset = UInt32(output.count)
        let cdSize = UInt32(centralDirectory.count)
        output.append(centralDirectory)

        // End of Central Directory (EOCD)
        appendUInt32(&output, 0x06054b50)
        appendUInt16(&output, 0)
        appendUInt16(&output, 0)
        appendUInt16(&output, UInt16(entries.count))
        appendUInt16(&output, UInt16(entries.count))
        appendUInt32(&output, cdSize)
        appendUInt32(&output, cdOffset)
        appendUInt16(&output, 0)

        return output
    }

    // MARK: - 1. SimpleZipExtractor 安全与解压测试

    func testZipExtractAndFlattenSingleWrapperDirectory() throws {
        let zip = buildStoredZip(entries: [
            ZipEntrySpec(name: "dist/index.html", content: "<h1>Hello CloudDock</h1>"),
            ZipEntrySpec(name: "dist/assets/app.js", content: "console.log('ok');")
        ])
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("clouddock-ziptest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dest) }

        let count = try SimpleZipExtractor.extract(zipData: zip, to: dest)
        XCTAssertEqual(count, 2)
        let indexHTML = try String(contentsOf: dest.appendingPathComponent("index.html"), encoding: .utf8)
        XCTAssertEqual(indexHTML, "<h1>Hello CloudDock</h1>")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.appendingPathComponent("assets/app.js").path))
    }

    func testZipRejectsPathTraversalSymlinkAndBadCRC() {
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("clouddock-ziptest-sec-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dest) }

        let slipZip = buildStoredZip(entries: [ZipEntrySpec(name: "../escape.txt", content: "bad")])
        XCTAssertThrowsError(try SimpleZipExtractor.extract(zipData: slipZip, to: dest))

        let absZip = buildStoredZip(entries: [ZipEntrySpec(name: "/etc/passwd", content: "bad")])
        XCTAssertThrowsError(try SimpleZipExtractor.extract(zipData: absZip, to: dest))

        let symZip = buildStoredZip(entries: [ZipEntrySpec(name: "link", content: "/etc/hosts", isSymlink: true)])
        XCTAssertThrowsError(try SimpleZipExtractor.extract(zipData: symZip, to: dest))

        let badCrcZip = buildStoredZip(entries: [ZipEntrySpec(name: "index.html", content: "hi", corruptCRC: true)])
        XCTAssertThrowsError(try SimpleZipExtractor.extract(zipData: badCrcZip, to: dest))

        XCTAssertThrowsError(try SimpleZipExtractor.extract(zipData: Data("not-a-zip".utf8), to: dest))
    }

    // MARK: - 2. OfflineBundleManager SHA-256 与 A/B 回滚槽位测试

    func testOfflineBundleInstallChecksumAndRollback() throws {
        let key = "ut-\(UUID().uuidString.prefix(8).lowercased())"
        defer { OfflineBundleManager.removeBundle(bundleKey: key) }

        let v1Zip = buildStoredZip(entries: [ZipEntrySpec(name: "index.html", content: "v1")])
        let v2Zip = buildStoredZip(entries: [ZipEntrySpec(name: "index.html", content: "v2")])
        let v1Hash = OfflineBundleManager.sha256Hex(of: v1Zip)

        // 错误 SHA-256 必须被拒绝
        XCTAssertThrowsError(
            try OfflineBundleManager.installZipData(v1Zip, bundleKey: key, expectedSha256: String(repeating: "0", count: 64))
        )

        let r1 = try OfflineBundleManager.installZipData(v1Zip, bundleKey: key, expectedSha256: v1Hash)
        XCTAssertTrue(OfflineBundleManager.isInstalled(bundleKey: r1.bundleKey))
        XCTAssertFalse(OfflineBundleManager.hasRollbackSlot(bundleKey: r1.bundleKey))

        _ = try OfflineBundleManager.installZipData(v2Zip, bundleKey: key, keepPreviousSlot: true)
        XCTAssertTrue(OfflineBundleManager.hasRollbackSlot(bundleKey: key))
        let currentHTML = try String(contentsOf: OfflineBundleManager.bundleDirectory(for: key).appendingPathComponent("index.html"))
        XCTAssertEqual(currentHTML, "v2")

        _ = try OfflineBundleManager.rollbackBundle(bundleKey: key)
        let rolledHTML = try String(contentsOf: OfflineBundleManager.bundleDirectory(for: key).appendingPathComponent("index.html"))
        XCTAssertEqual(rolledHTML, "v1")
    }

    // MARK: - 3. WebViewPoolManager 确定性沙箱 UUID 兼容性测试

    @MainActor
    func testDeterministicSandboxUUIDStabilityAndIsolation() {
        let appA = CloudApp(id: "app.alpha", name: "Alpha", entryURL: "https://a.example.com")
        let appB = CloudApp(id: "app.beta", name: "Beta", entryURL: "https://b.example.com")

        let uuidA1 = WebViewPoolManager.resolveDataStoreUUID(for: appA)
        let uuidA2 = WebViewPoolManager.resolveDataStoreUUID(for: appA)
        let uuidB = WebViewPoolManager.resolveDataStoreUUID(for: appB)
        XCTAssertEqual(uuidA1, uuidA2)
        XCTAssertNotEqual(uuidA1, uuidB)

        // Profile 隔离
        let uuidAWork = WebViewPoolManager.resolveDataStoreUUID(for: appA, profileId: "work")
        XCTAssertNotEqual(uuidA1, uuidAWork)

        // 同 ssoGroup 共享同一个沙箱 UUID（忽略大小写与前后空格）
        appA.ssoGroup = " CorpSSO "
        appB.ssoGroup = "corpsso"
        XCTAssertEqual(
            WebViewPoolManager.resolveDataStoreUUID(for: appA),
            WebViewPoolManager.resolveDataStoreUUID(for: appB)
        )
    }

    // MARK: - 4. AutoLoginRule 严格匹配与防降级测试

    func testAutoLoginRuleStrictMatchingAndDowngradeProtection() {
        let rule = AutoLoginRule(
            siteName: "Admin Portal",
            siteURL: "https://portal.example.com:8443/admin",
            username: "tester"
        )
        XCTAssertTrue(rule.matches(url: URL(string: "https://portal.example.com:8443/admin")))
        XCTAssertTrue(rule.matches(url: URL(string: "https://portal.example.com:8443/admin/users")))
        // 严禁 HTTPS 降级 HTTP
        XCTAssertFalse(rule.matches(url: URL(string: "http://portal.example.com:8443/admin")))
        // 端口不一致拒绝
        XCTAssertFalse(rule.matches(url: URL(string: "https://portal.example.com/admin")))
        // 路径前缀误匹配拒绝
        XCTAssertFalse(rule.matches(url: URL(string: "https://portal.example.com:8443/administrator")))

        let wildcard = AutoLoginRule(siteName: "Wildcard", siteURL: "https://*.example.com", username: "u")
        XCTAssertTrue(wildcard.matches(url: URL(string: "https://sub.example.com/login")))
        XCTAssertTrue(wildcard.matches(url: URL(string: "https://example.com/")))
        XCTAssertFalse(wildcard.matches(url: URL(string: "https://evil-example.com/")))

        wildcard.isEnabled = false
        XCTAssertFalse(wildcard.matches(url: URL(string: "https://sub.example.com/login")))
    }

    // MARK: - 5. MetadataFetcher & CloudShellBridge 私网防护测试

    @MainActor
    func testURLNormalizationAndPrivateHostDetection() {
        XCTAssertEqual(MetadataFetcher.normalizeURLString("example.com/a"), "https://example.com/a")
        XCTAssertEqual(MetadataFetcher.normalizeURLString("http://192.168.1.2:8080"), "http://192.168.1.2:8080")
        XCTAssertEqual(MetadataFetcher.normalizeURLString("clouddock-app://demo/index.html"), "clouddock-app://demo/index.html")

        XCTAssertTrue(CloudShellBridge.isPrivateOrLocalHost("localhost"))
        XCTAssertTrue(CloudShellBridge.isPrivateOrLocalHost("127.0.0.1"))
        XCTAssertTrue(CloudShellBridge.isPrivateOrLocalHost("10.0.0.8"))
        XCTAssertTrue(CloudShellBridge.isPrivateOrLocalHost("172.16.0.1"))
        XCTAssertTrue(CloudShellBridge.isPrivateOrLocalHost("172.31.255.254"))
        XCTAssertTrue(CloudShellBridge.isPrivateOrLocalHost("192.168.1.10"))
        XCTAssertTrue(CloudShellBridge.isPrivateOrLocalHost("nas.local"))
        XCTAssertTrue(CloudShellBridge.isPrivateOrLocalHost("::1"))

        XCTAssertFalse(CloudShellBridge.isPrivateOrLocalHost("example.com"))
        XCTAssertFalse(CloudShellBridge.isPrivateOrLocalHost("172.15.0.1"))
        XCTAssertFalse(CloudShellBridge.isPrivateOrLocalHost("172.32.0.1"))
        XCTAssertFalse(CloudShellBridge.isPrivateOrLocalHost("8.8.8.8"))
    }

    // MARK: - 6. AppLogReader 敏感信息导出脱敏测试

    func testLogSanitizerRedactsSecrets() {
        let raw = """
        Header Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOjF9.abc123XYZ
        userKey=cdk_abcdef0123456789 url=https://app.example.com/?cd_token=secret_direct_tok&tab=1
        auth=v2.00112233445566778899aabb.deadbeef0123.00112233445566778899aabbccddeeff
        {"password":"MySecret123","status":"ok"}
        """
        let clean = AppLogReader.sanitizeForExport(raw)
        XCTAssertFalse(clean.contains("eyJhbGciOiJIUzI1NiJ9"))
        XCTAssertFalse(clean.contains("cdk_abcdef0123456789"))
        XCTAssertFalse(clean.contains("secret_direct_tok"))
        XCTAssertFalse(clean.contains("deadbeef0123"))
        XCTAssertFalse(clean.contains("MySecret123"))
        XCTAssertTrue(clean.contains("[REDACTED_JWT]"))
        XCTAssertTrue(clean.contains("cdk_[REDACTED]"))
        XCTAssertTrue(clean.contains("tab=1"))
        XCTAssertTrue(clean.contains("\"status\":\"ok\""))
    }

    // MARK: - 7. CloudBackupService AES-256-GCM 加密备份与恢复测试

    func testBackupServiceEncryptedAndPlainRoundtrip() throws {
        let bundle = CloudBackupService.CloudDockBackupBundle(
            schemaVersion: CloudBackupService.currentSchemaVersion,
            exportedAt: Date(timeIntervalSince1970: 1_767_320_000),
            appVersion: "3.0.0",
            apps: [
                CloudBackupService.AppBackupItem(
                    id: "app.demo",
                    name: "Demo Portal",
                    subtitle: "Work",
                    entryURL: "https://demo.example.com",
                    lanURL: "http://192.168.1.20:8080",
                    manifestURL: nil,
                    iconURL: nil,
                    symbolName: "globe",
                    accentHex: "#0284C7",
                    category: "效率",
                    sortOrder: 1,
                    isPinned: true,
                    ssoGroup: "corp",
                    bottomBarStyleRaw: BottomBarStyle.dock.rawValue,
                    enableBridge: true,
                    allowInsecureTLS: false,
                    keepAlive: true,
                    requireLock: false,
                    isHidden: false,
                    userAgent: nil,
                    edgeSwipeBack: true,
                    darkFilterModeRaw: WebDarkFilterMode.off.rawValue,
                    adBlockEnabled: true,
                    enableSSOTicket: false,
                    appKindRaw: CloudAppKind.web.rawValue,
                    sduiSchemaJSON: nil,
                    declaredPermissionsJSON: nil
                )
            ],
            widgets: [],
            userScripts: [],
            preferences: CloudBackupService.PreferencesBackup(
                appearanceModeRaw: AppAppearanceMode.light.rawValue,
                defaultBottomBarStyleRaw: BottomBarStyle.dock.rawValue,
                maxAliveWebViews: 6,
                preferLAN: true,
                enableHaptics: true,
                cloudLayoutSyncEnabled: true,
                enabledSystemWidgets: ["clock", "quickApps"]
            )
        )

        // 1. 明文 JSON 往返
        let plainData = try CloudBackupService.encodeBundle(bundle, passphrase: nil)
        XCTAssertFalse(CloudBackupService.isEncryptedBackupData(plainData))
        let plainDecoded = try CloudBackupService.decodeBundle(from: plainData)
        XCTAssertEqual(plainDecoded.apps.count, 1)
        XCTAssertEqual(plainDecoded.apps.first?.entryURL, "https://demo.example.com")

        // 2. AES-256-GCM + PBKDF2 加密往返
        let encData = try CloudBackupService.encodeBundle(bundle, passphrase: "StrongBackupPass#2026")
        XCTAssertTrue(CloudBackupService.isEncryptedBackupData(encData))
        let encText = String(data: encData, encoding: .utf8) ?? ""
        XCTAssertFalse(encText.contains("demo.example.com"))

        // 缺密码报错
        XCTAssertThrowsError(try CloudBackupService.decodeBundle(from: encData, passphrase: nil))
        // 错密码报错
        XCTAssertThrowsError(try CloudBackupService.decodeBundle(from: encData, passphrase: "wrong-password"))
        // 正确密码还原
        let decBundle = try CloudBackupService.decodeBundle(from: encData, passphrase: "StrongBackupPass#2026")
        XCTAssertEqual(decBundle.apps, bundle.apps)
        XCTAssertEqual(decBundle.preferences, bundle.preferences)
    }

    // MARK: - 8. CloudDockIntentBridge 分享网址队列测试

    func testIntentBridgeSharedURLQueue() {
        CloudDockIntentBridge.enqueueSharedURL(
            urlString: "https://example.com/article",
            title: "Example",
            action: .registerNewApp
        )
        let consumed = CloudDockIntentBridge.consumePendingSharedURL()
        XCTAssertEqual(consumed?.urlString, "https://example.com/article")
        XCTAssertEqual(consumed?.action, .registerNewApp)
        // 消费一次后清空
        XCTAssertNil(CloudDockIntentBridge.consumePendingSharedURL())
    }
}
