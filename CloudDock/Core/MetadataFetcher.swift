import Foundation

struct FetchedSiteMetadata {
    var title: String
    var iconURL: String?
    var themeColor: String?
}

/// 自动抓取目标网址的标题、apple-touch-icon/favicon 与主题色
/// - 使用 `URLSession.bytes(for:)` 仅流式读取前 128KB，杜绝下载大文件浪费流量和内存
/// - 校验 HTTP 200-299 与 HTML Content-Type
/// - 属性顺序无关的 `<meta>` / `<link>` 标签解析
enum MetadataFetcher {
    private static let maxHTMLBytes = 128 * 1024

    static func fetch(from urlString: String) async -> FetchedSiteMetadata {
        let normalized = normalizeURLString(urlString)
        guard let url = URL(string: normalized),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return FetchedSiteMetadata(title: "未命名应用", iconURL: nil, themeColor: nil)
        }

        let fallbackTitle = url.host?.replacingOccurrences(of: "www.", with: "") ?? "云应用"
        let defaultIcon = baseOrigin(of: url).map { "\($0)/favicon.ico" }

        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml;q=0.9,*/*;q=0.1", forHTTPHeaderField: "Accept")

        do {
            let (bytes, response) = try await URLSession.shared.bytes(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return FetchedSiteMetadata(title: fallbackTitle, iconURL: defaultIcon, themeColor: nil)
            }
            let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            if !contentType.isEmpty && !contentType.contains("html") && !contentType.contains("xhtml") {
                return FetchedSiteMetadata(title: fallbackTitle, iconURL: defaultIcon, themeColor: nil)
            }

            var buffer = Data()
            buffer.reserveCapacity(32 * 1024)
            for try await byte in bytes {
                buffer.append(byte)
                if buffer.count >= maxHTMLBytes {
                    break
                }
            }

            let html = String(data: buffer, encoding: .utf8)
                ?? String(data: buffer, encoding: .isoLatin1)
                ?? ""

            let title = extractFirstMatch(in: html, pattern: "<title[^>]*>([^<]+)</title>")?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .decodingHTMLEntities() ?? fallbackTitle

            let themeColor = extractMetaContent(in: html, named: "theme-color")
            let rawIcon = extractLinkHref(in: html, relContaining: "apple-touch-icon")
                ?? extractLinkHref(in: html, relContaining: "icon")

            let effectiveBase = response.url ?? url
            let resolvedIcon = rawIcon.flatMap { URL(string: $0, relativeTo: effectiveBase)?.absoluteString } ?? defaultIcon
            return FetchedSiteMetadata(
                title: title.isEmpty ? fallbackTitle : title,
                iconURL: resolvedIcon,
                themeColor: themeColor
            )
        } catch {
            return FetchedSiteMetadata(title: fallbackTitle, iconURL: defaultIcon, themeColor: nil)
        }
    }

    static func normalizeURLString(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("http://")
            || trimmed.hasPrefix("https://")
            || trimmed.hasPrefix("clouddock-app://")
            || trimmed.hasPrefix("clouddock-tool://")
            || trimmed.hasPrefix("clouddock-sys://") {
            return trimmed
        }
        return "https://\(trimmed)"
    }

    private static func baseOrigin(of url: URL) -> String? {
        guard let scheme = url.scheme, let host = url.host else { return nil }
        if let port = url.port {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    /// 属性顺序无关提取 `<meta name="theme-color" content="...">` 或 `<meta content="..." name="theme-color">`
    private static func extractMetaContent(in html: String, named targetName: String) -> String? {
        let tags = matchAllTags(in: html, tagName: "meta")
        let target = targetName.lowercased()
        for tag in tags {
            guard let name = extractAttribute("name", in: tag)?.lowercased(), name == target else {
                continue
            }
            if let content = extractAttribute("content", in: tag)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !content.isEmpty {
                return content
            }
        }
        return nil
    }

    /// 属性顺序无关提取 `<link rel="..." href="...">` 或 `<link href="..." rel="...">`
    private static func extractLinkHref(in html: String, relContaining keyword: String) -> String? {
        let tags = matchAllTags(in: html, tagName: "link")
        let needle = keyword.lowercased()
        for tag in tags {
            guard let rel = extractAttribute("rel", in: tag)?.lowercased(), rel.contains(needle) else {
                continue
            }
            if let href = extractAttribute("href", in: tag)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !href.isEmpty {
                return href
            }
        }
        return nil
    }

    private static func matchAllTags(in html: String, tagName: String) -> [String] {
        guard let regex = try? NSRegularExpression(
            pattern: "<\(tagName)\\b[^>]*>",
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) else {
            return []
        }
        let range = NSRange(html.startIndex..., in: html)
        return regex.matches(in: html, options: [], range: range).compactMap { m in
            Range(m.range, in: html).map { String(html[$0]) }
        }
    }

    private static func extractAttribute(_ attrName: String, in tag: String) -> String? {
        let pattern = #"\b\#(attrName)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(tag.startIndex..., in: tag)
        guard let match = regex.firstMatch(in: tag, options: [], range: range) else { return nil }
        for groupIdx in 1...3 {
            let r = match.range(at: groupIdx)
            if r.location != NSNotFound, let swiftRange = Range(r, in: tag) {
                return String(tag[swiftRange]).decodingHTMLEntities()
            }
        }
        return nil
    }

    private static func extractFirstMatch(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
            return nil
        }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges > 1,
              let swiftRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[swiftRange])
    }
}

private extension String {
    func decodingHTMLEntities() -> String {
        self
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
    }
}
