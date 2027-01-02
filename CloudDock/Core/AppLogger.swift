import Foundation
import OSLog
import os

/// 统一结构化日志入口（基于 Apple Unified Logging / `os.Logger`）。
///
/// 所有模块按固定 `Category` 写入系统日志，既可通过 Console.app / `sysdiagnose` 检索，
/// 也可通过 `AppLogReader`（`OSLogStore`）在手机「开发者选项 → 运行日志」内实时查看与脱敏导出。
enum AppLog {
    /// 统一使用 Bundle Identifier 作为 subsystem，测试或未配置场景回退到通用标识。
    static let subsystem: String = Bundle.main.bundleIdentifier ?? "io.clouddock.app"

    /// 所有日志分类名称（用于端内日志面板筛选）
    static let allCategories: [String] = [
        "App", "Account", "WebView", "Network", "Sync", "Security",
        "CloudFlow", "CircleStore", "Widget", "WiFiDrop", "JSBridge",
        "Offline", "Scanner"
    ]

    /// App 生命周期、根容器初始化与数据迁移
    static let app = Logger(subsystem: subsystem, category: "App")
    /// 账号认证、多账号切换与成员管理
    static let account = Logger(subsystem: subsystem, category: "Account")
    /// WebView 池、冷启动、崩溃恢复与沙盒清理
    static let webview = Logger(subsystem: subsystem, category: "WebView")
    /// 通用网络请求与诊断
    static let network = Logger(subsystem: subsystem, category: "Network")
    /// CloudFlow 自动化任务
    static let flow = Logger(subsystem: subsystem, category: "CloudFlow")
    /// CircleStore 应用市场与离线包分发
    static let store = Logger(subsystem: subsystem, category: "CircleStore")
    /// 桌面小组件渲染与刷新
    static let widget = Logger(subsystem: subsystem, category: "Widget")
    /// 局域网 Wi-Fi 快传
    static let wifiDrop = Logger(subsystem: subsystem, category: "WiFiDrop")
    /// 隐私锁、权限闸门、凭据与加密校验
    static let security = Logger(subsystem: subsystem, category: "Security")
    /// 云端同步、SSE 实时推送与事件分发
    static let sync = Logger(subsystem: subsystem, category: "Sync")
    /// JSBridge 原生-网页双向协调
    static let bridge = Logger(subsystem: subsystem, category: "JSBridge")
    /// 离线小程序安装、回滚与下载管理
    static let offline = Logger(subsystem: subsystem, category: "Offline")
    /// 文档扫描、OCR 与二维码
    static let scanner = Logger(subsystem: subsystem, category: "Scanner")
}

extension Logger {
    /// 记录 Swift `Error` 并附带调用点位置信息（避免与系统 `Logger.error(_: OSLogMessage)` 产生重载歧义）。
    func logError(
        _ error: Error,
        context: String = "",
        file: String = #fileID,
        function: String = #function,
        line: Int = #line
    ) {
        let prefix = context.isEmpty ? "" : "[\(context)] "
        self.error("\(prefix, privacy: .public)\(String(describing: error), privacy: .public) — \(file, privacy: .public):\(line, privacy: .public) \(function, privacy: .public)")
    }
}

// MARK: - 端内运行日志读取与脱敏导出（基于 OSLogStore，零额外权限）

enum AppLogLevel: String, CaseIterable, Identifiable, Sendable {
    case debug = "DEBUG"
    case info = "INFO"
    case notice = "NOTICE"
    case error = "ERROR"
    case fault = "FAULT"

    var id: String { rawValue }

    var severityRank: Int {
        switch self {
        case .debug: return 0
        case .info: return 1
        case .notice: return 2
        case .error: return 3
        case .fault: return 4
        }
    }

    init(osLogLevel: OSLogEntryLog.Level) {
        switch osLogLevel {
        case .debug: self = .debug
        case .info: self = .info
        case .notice: self = .notice
        case .error: self = .error
        case .fault: self = .fault
        case .undefined: self = .info
        @unknown default: self = .info
        }
    }
}

struct AppLogEntry: Identifiable, Hashable, Sendable {
    let id: String
    let date: Date
    let category: String
    let level: AppLogLevel
    let message: String
}

enum AppLogReader {
    private static let exportDateFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// 读取当前进程内由 CloudDock 写入的最近日志条目（按时间倒序返回，最新在前）
    static func fetchRecentEntries(since: Date? = nil, limit: Int = 500) -> [AppLogEntry] {
        do {
            let store = try OSLogStore(scope: .currentProcessIdentifier)
            let position: OSLogPosition = if let since {
                store.position(date: since)
            } else {
                store.position(timeIntervalSinceLatestBoot: 0)
            }
            let predicate = NSPredicate(format: "subsystem == %@", AppLog.subsystem)
            let rawEntries = try store.getEntries(at: position, matching: predicate)

            var collected: [AppLogEntry] = []
            var seq = 0
            for entry in rawEntries {
                guard let logEntry = entry as? OSLogEntryLog else { continue }
                seq += 1
                collected.append(AppLogEntry(
                    id: "\(Int(logEntry.date.timeIntervalSince1970 * 1000))-\(seq)",
                    date: logEntry.date,
                    category: logEntry.category,
                    level: AppLogLevel(osLogLevel: logEntry.level),
                    message: logEntry.composedMessage
                ))
            }
            if collected.count > limit {
                collected = Array(collected.suffix(limit))
            }
            return collected.reversed()
        } catch {
            AppLog.app.logError(error, context: "读取 OSLogStore 失败")
            return []
        }
    }

    /// 导出前对可能混入的敏感凭证进行自动脱敏（Bearer JWT / pushKey / cd_token / 加密凭证）
    static func sanitizeForExport(_ raw: String) -> String {
        var text = raw
        let rules: [(pattern: String, replacement: String)] = [
            (#"(?i)(Bearer\s+)[A-Za-z0-9\-_]+\.[A-Za-z0-9\-_]+\.[A-Za-z0-9\-_]+"#, "$1[REDACTED_JWT]"),
            (#"\b(cdk_[A-Za-z0-9_\-]{8,})\b"#, "cdk_[REDACTED]"),
            (#"(?i)(cd_token=)[^&\s\"']+"#, "$1[REDACTED]"),
            (#"\b(v[12]\.[0-9a-fA-F]{24}\.[0-9a-fA-F]+\.[0-9a-fA-F]{32})\b"#, "[REDACTED_OPEN_AUTH]"),
            (#"(?i)(\"?\b(?:password|secret|token|pushKey|serverCode)\b\"?\s*[:=]\s*\"?)[^\",\s\n}&]+(\"?)"#, "$1[REDACTED]$2")
        ]
        for rule in rules {
            if let regex = try? NSRegularExpression(pattern: rule.pattern) {
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: rule.replacement)
            }
        }
        return text
    }

    /// 生成可直接分享给开发者或粘贴排障的纯文本诊断日志
    static func formatExportReport(entries: [AppLogEntry], appVersion: String = "") -> String {
        let ver = appVersion.isEmpty
            ? ((Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "unknown")
            : appVersion
        let build = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "-"
        let osVer = ProcessInfo.processInfo.operatingSystemVersionString
        let header = """
        # CloudDock Diagnostic Log
        Generated: \(exportDateFormatter.string(from: Date()))
        App Version: \(ver) (Build \(build))
        OS: \(osVer)
        Subsystem: \(AppLog.subsystem)
        Entries: \(entries.count)
        ---
        """
        // 导出按时间正序更方便阅读因果链
        let lines = entries.reversed().map { entry in
            let ts = exportDateFormatter.string(from: entry.date)
            return "[\(ts)] [\(entry.level.rawValue)] [\(entry.category)] \(sanitizeForExport(entry.message))"
        }
        return ([header] + lines).joined(separator: "\n")
    }
}
