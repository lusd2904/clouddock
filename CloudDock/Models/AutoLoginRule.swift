import Foundation
import SwiftData

/// 在「设置 → 自动登录管理」中集中维护的网站自动登录规则（密码加密保存在 Keychain）
@Model
final class AutoLoginRule {
    @Attribute(.unique) var id: String
    var siteName: String
    var siteURL: String
    var username: String
    var autoSubmit: Bool
    var requireBiometrics: Bool
    var userSelector: String?
    var passSelector: String?
    var submitSelector: String?
    var isEnabled: Bool
    var createdAt: Date

    init(
        id: String = UUID().uuidString,
        siteName: String,
        siteURL: String,
        username: String,
        autoSubmit: Bool = true,
        requireBiometrics: Bool = false,
        userSelector: String? = nil,
        passSelector: String? = nil,
        submitSelector: String? = nil,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.siteName = siteName
        self.siteURL = siteURL
        self.username = username
        self.autoSubmit = autoSubmit
        self.requireBiometrics = requireBiometrics
        self.userSelector = userSelector
        self.passSelector = passSelector
        self.submitSelector = submitSelector
        self.isEnabled = isEnabled
        self.createdAt = Date()
    }

    var keychainAccountKey: String {
        "rule.\(id)"
    }

    /// 严格 URL 匹配：
    /// 1. 防止 HTTPS 规则降级匹配 HTTP 页面（防中间人降级凭据窃取）
    /// 2. 默认精确 host 匹配；仅当规则显式使用 `*.example.com` 通配符时才匹配子域名
    /// 3. 若规则指定了显式端口，目标端口必须一致
    /// 4. 精确路径段匹配（例如 `/admin` 仅匹配 `/admin` 或 `/admin/...`，不误匹配 `/administrator`）
    func matches(url: URL?) -> Bool {
        guard isEnabled,
              let url,
              let targetScheme = url.scheme?.lowercased(),
              let targetHost = url.host?.lowercased(),
              !targetHost.isEmpty else {
            return false
        }

        let rawRule = siteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawRule.isEmpty else { return false }

        // 支持用户显式写入通配符主域如 `https://*.example.com` 或 `*.example.com`
        var wildcardSubdomain = false
        var ruleCandidate = rawRule
        if let range = ruleCandidate.range(of: "://*.") {
            wildcardSubdomain = true
            ruleCandidate.replaceSubrange(range, with: "://")
        } else if ruleCandidate.hasPrefix("*.") {
            wildcardSubdomain = true
            ruleCandidate = String(ruleCandidate.dropFirst(2))
        }

        let normalizedRule = MetadataFetcher.normalizeURLString(ruleCandidate)
        guard let ruleURL = URL(string: normalizedRule),
              let ruleScheme = ruleURL.scheme?.lowercased(),
              let ruleHost = ruleURL.host?.lowercased(),
              !ruleHost.isEmpty else {
            return false
        }

        // 1. 禁止 https 规则降级匹配 http
        if ruleScheme == "https" && targetScheme != "https" {
            return false
        }
        if ruleScheme != "https" && ruleScheme != "http" && ruleScheme != targetScheme {
            return false
        }

        // 2. Host 匹配（默认精确，显式 *. 时允许子域）
        if wildcardSubdomain {
            guard targetHost == ruleHost || targetHost.hasSuffix(".\(ruleHost)") else {
                return false
            }
        } else {
            guard targetHost == ruleHost else {
                return false
            }
        }

        // 3. 若规则带显式端口则强制端口一致
        if let rulePort = ruleURL.port {
            let effectiveTargetPort = url.port ?? (targetScheme == "https" ? 443 : (targetScheme == "http" ? 80 : nil))
            guard effectiveTargetPort == rulePort else { return false }
        }

        // 4. 精确路径段匹配
        let normalizedRulePath = Self.trimmedPath(ruleURL.path)
        if !normalizedRulePath.isEmpty && normalizedRulePath != "/" {
            let targetPath = Self.trimmedPath(url.path)
            guard targetPath == normalizedRulePath || targetPath.hasPrefix(normalizedRulePath + "/") else {
                return false
            }
        }

        return true
    }

    private static func trimmedPath(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower == "/" { return "/" }
        return lower.hasSuffix("/") ? String(lower.dropLast()) : lower
    }
}
