import Foundation
import SwiftData
import UserNotifications

/// 交互式消息卡片动作按钮模型（解析自服务端 `extra.actions`）
struct MessageActionItem: Codable, Identifiable, Hashable {
    var label: String
    var url: String
    var method: String
    var confirm: Bool
    var style: String

    var id: String {
        "\(label)|\(method.uppercased())|\(url)"
    }

    init(
        label: String,
        url: String,
        method: String = "POST",
        confirm: Bool = false,
        style: String = "default"
    ) {
        self.label = label
        self.url = url
        self.method = method
        self.confirm = confirm
        self.style = style
    }

    private enum CodingKeys: String, CodingKey {
        case label, url, method, confirm, style
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        label = (try? c.decode(String.self, forKey: .label)) ?? "执行"
        url = (try? c.decode(String.self, forKey: .url)) ?? ""
        method = ((try? c.decode(String.self, forKey: .method)) ?? "POST").uppercased()
        confirm = (try? c.decode(Bool.self, forKey: .confirm)) ?? false
        style = (try? c.decode(String.self, forKey: .style)) ?? "default"
    }
}

@Model
final class CloudMessage {
    @Attribute(.unique) var id: String
    var remoteId: Int = 0
    var title: String
    var body: String
    var group: String
    var level: String
    var jumpUrl: String
    var iconUrl: String
    var isRead: Bool
    var actionsJSON: String? = nil
    var createdAt: Date

    init(
        id: String = UUID().uuidString,
        remoteId: Int = 0,
        title: String,
        body: String,
        group: String = "默认通知",
        level: String = "info",
        jumpUrl: String = "",
        iconUrl: String = "",
        isRead: Bool = false,
        actionsJSON: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.remoteId = remoteId
        self.title = title
        self.body = body
        self.group = group
        self.level = level
        self.jumpUrl = jumpUrl
        self.iconUrl = iconUrl
        self.isRead = isRead
        self.actionsJSON = actionsJSON
        self.createdAt = createdAt
    }

    var actions: [MessageActionItem] {
        get {
            guard let raw = actionsJSON,
                  let data = raw.data(using: .utf8),
                  let items = try? JSONDecoder().decode([MessageActionItem].self, from: data) else {
                return []
            }
            return items
        }
        set {
            if newValue.isEmpty {
                actionsJSON = nil
            } else if let data = try? JSONEncoder().encode(newValue),
                      let str = String(data: data, encoding: .utf8) {
                actionsJSON = str
            }
        }
    }
}

/// iOS 系统本地通知桥（前台与后台均可弹出类 Bark 横幅、支持点击跳转、勿扰时段与静音分组过滤、定时触发）
final class LocalNotificationService: NSObject, UNUserNotificationCenterDelegate {
    static let shared = LocalNotificationService()

    /// 用户点击通知横幅时触发（在主线程回调 jumpUrl）
    var onNotificationTapped: ((String) -> Void)?

    /// 可选自定义拦截策略（返回 true 表示静默不弹横幅）
    var shouldSuppressNotification: ((_ group: String, _ level: String) -> Bool)?

    func configure() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        if ProcessInfo.processInfo.environment["CLOUDDOCK_SKIP_NOTIFY_PROMPT"] == "1" {
            return
        }
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    /// 推送本地或定时提醒（保持向后兼容原有 4 参调用签名）
    func presentNotification(
        title: String,
        subtitle: String = "",
        body: String,
        jumpUrl: String = "",
        group: String = "",
        level: String = "info",
        delaySeconds: TimeInterval = 0
    ) {
        let effectiveGroup = group.isEmpty ? subtitle : group
        let normalizedLevel = level.lowercased()

        // 立即通知遵循勿扰时段与静默分组规则（critical 紧急级别始终穿透）
        if delaySeconds <= 0 && shouldSuppress(group: effectiveGroup, level: normalizedLevel) {
            return
        }

        let content = UNMutableNotificationContent()
        content.title = title
        if !subtitle.isEmpty { content.subtitle = subtitle }
        content.body = body
        content.sound = .default
        if !effectiveGroup.isEmpty {
            content.threadIdentifier = effectiveGroup
        }
        var info: [AnyHashable: Any] = ["level": normalizedLevel]
        if !jumpUrl.isEmpty {
            info["jumpUrl"] = jumpUrl
        }
        if !effectiveGroup.isEmpty {
            info["group"] = effectiveGroup
        }
        content.userInfo = info

        let trigger: UNNotificationTrigger? = delaySeconds > 0
            ? UNTimeIntervalNotificationTrigger(timeInterval: max(1, delaySeconds), repeats: false)
            : nil

        let req = UNNotificationRequest(
            identifier: "clouddock.msg.\(UUID().uuidString)",
            content: content,
            trigger: trigger
        )
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }

    /// 检查当前是否处于勿扰时段或静默分组（紧急 critical 穿透）
    func shouldSuppress(group: String, level: String) -> Bool {
        if level.lowercased() == "critical" {
            return false
        }
        if let custom = shouldSuppressNotification {
            return custom(group, level)
        }

        let defaults = UserDefaults.standard
        // 1. 静音分组过滤
        let trimmedGroup = group.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedGroup.isEmpty,
           let rawMuted = defaults.string(forKey: "clouddock.notify.mutedGroups"),
           !rawMuted.isEmpty {
            let muted = Set(rawMuted.split(separator: "\n").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) })
            if muted.contains(trimmedGroup) {
                return true
            }
        }

        // 2. 勿扰时段过滤（默认 23:00 - 07:30，支持跨午夜）
        if defaults.bool(forKey: "clouddock.notify.dndEnabled") {
            let startHour = defaults.object(forKey: "clouddock.notify.dndStartHour") as? Int ?? 23
            let startMin = defaults.object(forKey: "clouddock.notify.dndStartMinute") as? Int ?? 0
            let endHour = defaults.object(forKey: "clouddock.notify.dndEndHour") as? Int ?? 7
            let endMin = defaults.object(forKey: "clouddock.notify.dndEndMinute") as? Int ?? 30

            let comps = Calendar.current.dateComponents([.hour, .minute], from: Date())
            let nowTotal = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
            let startTotal = startHour * 60 + startMin
            let endTotal = endHour * 60 + endMin

            if startTotal <= endTotal {
                if nowTotal >= startTotal && nowTotal < endTotal { return true }
            } else {
                // 跨午夜时段：如 23:00 -> 07:30
                if nowTotal >= startTotal || nowTotal < endTotal { return true }
            }
        }

        return false
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let info = notification.request.content.userInfo
        let group = (info["group"] as? String) ?? notification.request.content.subtitle
        let level = (info["level"] as? String) ?? "info"
        if shouldSuppress(group: group, level: level) {
            completionHandler([])
            return
        }
        completionHandler([.banner, .sound, .badge])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        let jumpUrl = (info["jumpUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let target = jumpUrl.isEmpty ? "clouddock://messages" : jumpUrl
        DispatchQueue.main.async { [weak self] in
            self?.onNotificationTapped?(target)
        }
        completionHandler()
    }
}
