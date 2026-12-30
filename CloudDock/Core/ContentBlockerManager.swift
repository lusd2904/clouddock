import Foundation
import WebKit

/// 原生广告与追踪屏蔽规则管理器
/// 编译并缓存 `BuiltinTools/content-blocker-rules.json` 到 `WKContentRuleListStore.default()`
@MainActor
final class ContentBlockerManager {
    static let shared = ContentBlockerManager()

    private let ruleListIdentifier = "com.clouddock.adblock.rules.v1"
    private var cachedRuleList: WKContentRuleList?
    private var compileTask: Task<WKContentRuleList?, Never>?

    private init() {}

    /// 异步加载或编译规则列表（带内存与系统级缓存）
    func loadRuleList(forceRecompile: Bool = false) async -> WKContentRuleList? {
        if !forceRecompile, let cached = cachedRuleList {
            return cached
        }
        if let existingTask = compileTask {
            return await existingTask.value
        }

        let task = Task<WKContentRuleList?, Never> { @MainActor [weak self] in
            guard let self else { return nil }
            let store = WKContentRuleListStore.default()

            if !forceRecompile, let compiled = await self.lookupExisting(in: store) {
                self.cachedRuleList = compiled
                return compiled
            }

            let jsonString = Self.loadRulesJSONString()
            let compiled = await self.compile(rulesJSON: jsonString, in: store)
            self.cachedRuleList = compiled
            return compiled
        }

        compileTask = task
        let result = await task.value
        compileTask = nil
        return result
    }

    func attach(to webView: WKWebView) async {
        guard let list = await loadRuleList() else { return }
        webView.configuration.userContentController.remove(list)
        webView.configuration.userContentController.add(list)
    }

    func detach(from webView: WKWebView) {
        if let list = cachedRuleList {
            webView.configuration.userContentController.remove(list)
        } else {
            webView.configuration.userContentController.removeAllContentRuleLists()
        }
    }

    private func lookupExisting(in store: WKContentRuleListStore?) async -> WKContentRuleList? {
        guard let store else { return nil }
        return await withCheckedContinuation { continuation in
            store.lookUpContentRuleList(forIdentifier: ruleListIdentifier) { list, _ in
                continuation.resume(returning: list)
            }
        }
    }

    private func compile(rulesJSON: String, in store: WKContentRuleListStore?) async -> WKContentRuleList? {
        guard let store else { return nil }
        return await withCheckedContinuation { continuation in
            store.compileContentRuleList(forIdentifier: ruleListIdentifier, encodedContentRuleList: rulesJSON) { list, _ in
                continuation.resume(returning: list)
            }
        }
    }

    /// 优先从 Bundle `BuiltinTools/content-blocker-rules.json` 读取，若缺失则回退内置精简规则
    private static func loadRulesJSONString() -> String {
        if let url = Bundle.main.url(forResource: "content-blocker-rules", withExtension: "json", subdirectory: "BuiltinTools")
            ?? Bundle.main.url(forResource: "content-blocker-rules", withExtension: "json"),
           let text = try? String(contentsOf: url, encoding: .utf8),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text
        }

        // 内置兜底广告与统计追踪屏蔽规则
        return """
        [
          {"trigger":{"url-filter":".*doubleclick\\\\.net.*","resource-type":["script","image","raw","document"]},"action":{"type":"block"}},
          {"trigger":{"url-filter":".*googlesyndication\\\\.com.*","resource-type":["script","image","raw","document"]},"action":{"type":"block"}},
          {"trigger":{"url-filter":".*googleadservices\\\\.com.*","resource-type":["script","image","raw"]},"action":{"type":"block"}},
          {"trigger":{"url-filter":".*google-analytics\\\\.com.*","resource-type":["script","raw"]},"action":{"type":"block"}},
          {"trigger":{"url-filter":".*googletagmanager\\\\.com/gtm\\\\.js.*","resource-type":["script"]},"action":{"type":"block"}},
          {"trigger":{"url-filter":".*pos\\\\.baidu\\\\.com.*","resource-type":["script","image","raw","document"]},"action":{"type":"block"}},
          {"trigger":{"url-filter":".*cpro\\\\.baidustatic\\\\.com.*","resource-type":["script","image","raw"]},"action":{"type":"block"}},
          {"trigger":{"url-filter":".*hm\\\\.baidu\\\\.com/hm\\\\.js.*","resource-type":["script"]},"action":{"type":"block"}},
          {"trigger":{"url-filter":".*cnzz\\\\.com.*","resource-type":["script","image","raw"]},"action":{"type":"block"}},
          {"trigger":{"url-filter":".*umeng\\\\.com.*","resource-type":["script","raw"]},"action":{"type":"block"}},
          {"trigger":{"url-filter":".*taboola\\\\.com.*","resource-type":["script","image","raw"]},"action":{"type":"block"}},
          {"trigger":{"url-filter":".*outbrain\\\\.com.*","resource-type":["script","image","raw"]},"action":{"type":"block"}},
          {"trigger":{"url-filter":".*adnxs\\\\.com.*","resource-type":["script","image","raw"]},"action":{"type":"block"}}
        ]
        """
    }
}
