import Foundation
import SwiftUI

/// iPad / 外接键盘全局快捷键命令桥（通过 NotificationCenter 解耦 Scene Commands 与 RootContainerView）
enum CloudDockKeyboardCommand {
    static let notification = Notification.Name("com.clouddock.keyboard.command")

    enum Action: String {
        case spotlight
        case goHome
        case reloadActiveWebView
        case goBack
        case goForward
        case openSettings
        case openMessages
        case openDockSlot1
        case openDockSlot2
        case openDockSlot3
        case openDockSlot4
    }

    static func send(_ action: Action) {
        NotificationCenter.default.post(
            name: notification,
            object: nil,
            userInfo: ["action": action.rawValue]
        )
    }

    static func action(from note: Notification) -> Action? {
        guard let raw = note.userInfo?["action"] as? String else { return nil }
        return Action(rawValue: raw)
    }
}

struct CloudDockCommands: Commands {
    var body: some Commands {
        CommandMenu("云壳导航") {
            Button("全局搜索") {
                CloudDockKeyboardCommand.send(.spotlight)
            }
            .keyboardShortcut("k", modifiers: .command)

            Button("返回云桌面") {
                CloudDockKeyboardCommand.send(.goHome)
            }
            .keyboardShortcut("h", modifiers: [.command, .shift])

            Button("刷新当前页面") {
                CloudDockKeyboardCommand.send(.reloadActiveWebView)
            }
            .keyboardShortcut("r", modifiers: .command)

            Button("网页后退") {
                CloudDockKeyboardCommand.send(.goBack)
            }
            .keyboardShortcut("[", modifiers: .command)

            Button("网页前进") {
                CloudDockKeyboardCommand.send(.goForward)
            }
            .keyboardShortcut("]", modifiers: .command)

            Divider()

            Button("系统设置") {
                CloudDockKeyboardCommand.send(.openSettings)
            }
            .keyboardShortcut(",", modifiers: .command)

            Button("消息中心") {
                CloudDockKeyboardCommand.send(.openMessages)
            }
            .keyboardShortcut("m", modifiers: [.command, .shift])

            Divider()

            Button("切换底栏应用 1") {
                CloudDockKeyboardCommand.send(.openDockSlot1)
            }
            .keyboardShortcut("1", modifiers: .command)

            Button("切换底栏应用 2") {
                CloudDockKeyboardCommand.send(.openDockSlot2)
            }
            .keyboardShortcut("2", modifiers: .command)

            Button("切换底栏应用 3") {
                CloudDockKeyboardCommand.send(.openDockSlot3)
            }
            .keyboardShortcut("3", modifiers: .command)

            Button("切换底栏应用 4") {
                CloudDockKeyboardCommand.send(.openDockSlot4)
            }
            .keyboardShortcut("4", modifiers: .command)
        }
    }
}
