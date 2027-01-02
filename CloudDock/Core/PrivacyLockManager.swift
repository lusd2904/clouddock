import Foundation
import LocalAuthentication
import SwiftUI

/// 全局隐私锁、单应用生物识别锁、隐藏空间解锁与后台防偷窥遮罩管理器
@MainActor
final class PrivacyLockManager: ObservableObject {
    static let shared = PrivacyLockManager()

    @Published private(set) var isGlobalLocked: Bool = false
    @Published private(set) var isHiddenSpaceUnlocked: Bool = false
    @Published private(set) var unlockedAppIds: Set<String> = []
    @Published var showPrivacyCurtain: Bool = false
    @Published private(set) var lastAuthError: String? = nil

    private var backgroundedAt: Date? = nil
    private var isAuthenticating: Bool = false

    private init() {}

    /// 当前设备生物识别展示名
    var biometryDisplayName: String {
        let ctx = LAContext()
        _ = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        switch ctx.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        default: return "设备密码"
        }
    }

    var biometryIconName: String {
        let ctx = LAContext()
        _ = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        switch ctx.biometryType {
        case .faceID: return "faceid"
        case .touchID: return "touchid"
        case .opticID: return "opticid"
        default: return "lock.shield.fill"
        }
    }

    /// 冷启动初始化锁状态
    func configureOnLaunch(settings: AppSettings) {
        if settings.globalPrivacyLockEnabled {
            isGlobalLocked = true
        }
    }

    /// 响应 App 前后台切换：防偷窥遮罩 + 超时自动重锁
    func handleScenePhaseChange(
        _ phase: ScenePhase,
        settings: AppSettings,
        onRelocked: (() -> Void)? = nil
    ) {
        switch phase {
        case .inactive:
            if settings.privacyCurtainEnabled {
                showPrivacyCurtain = true
            }
        case .background:
            backgroundedAt = Date()
            if settings.privacyCurtainEnabled {
                showPrivacyCurtain = true
            }
            // 退后台立即隐藏隐藏空间并触发上层回调（例如清空自动登录 FaceID 缓存）
            if isHiddenSpaceUnlocked {
                isHiddenSpaceUnlocked = false
            }
            onRelocked?()
        case .active:
            showPrivacyCurtain = false
            if let bgAt = backgroundedAt {
                backgroundedAt = nil
                let elapsed = Date().timeIntervalSince(bgAt)
                let timeout = TimeInterval(max(0, settings.privacyLockTimeoutSeconds))
                if elapsed >= timeout {
                    unlockedAppIds.removeAll()
                    isHiddenSpaceUnlocked = false
                    if settings.globalPrivacyLockEnabled {
                        isGlobalLocked = true
                    }
                    onRelocked?()
                }
            }
        @unknown default:
            break
        }
    }

    func lockGlobal() {
        isGlobalLocked = true
        unlockedAppIds.removeAll()
        isHiddenSpaceUnlocked = false
    }

    func unlockGlobal(reason: String = "验证身份以解锁云壳") async -> Bool {
        let ok = await evaluateOwnerAuthentication(reason: reason)
        if ok {
            isGlobalLocked = false
            lastAuthError = nil
        }
        return ok
    }

    func isAppUnlocked(_ appId: String) -> Bool {
        unlockedAppIds.contains(appId)
    }

    func requiresUnlock(for app: CloudApp) -> Bool {
        guard app.requireLock else { return false }
        return !unlockedAppIds.contains(app.id)
    }

    func unlockApp(_ app: CloudApp) async -> Bool {
        guard app.requireLock else { return true }
        if unlockedAppIds.contains(app.id) { return true }
        let ok = await evaluateOwnerAuthentication(reason: "验证身份以打开受保护应用「\(app.name)」")
        if ok {
            unlockedAppIds.insert(app.id)
            lastAuthError = nil
        }
        return ok
    }

    func lockApp(_ appId: String) {
        unlockedAppIds.remove(appId)
    }

    /// 解锁隐藏空间（优先校验可选自定义暗码，再走生物识别/设备锁屏密码）
    func unlockHiddenSpace(passcode: String? = nil) async -> Bool {
        let savedCode = SecurePreferencesStore.readHiddenSpacePasscode()
        if !savedCode.isEmpty, let passcode, !passcode.isEmpty {
            if passcode == savedCode {
                isHiddenSpaceUnlocked = true
                lastAuthError = nil
                return true
            }
            lastAuthError = "隐藏空间暗码不正确"
            return false
        }
        let ok = await evaluateOwnerAuthentication(reason: "验证身份以进入隐藏应用空间")
        if ok {
            isHiddenSpaceUnlocked = true
            lastAuthError = nil
        }
        return ok
    }

    func lockHiddenSpace() {
        isHiddenSpaceUnlocked = false
    }

    /// 通用高敏操作二次鉴权（例如导出密码、执行危险运维 Webhook）
    func authenticateSensitiveAction(reason: String) async -> Bool {
        await evaluateOwnerAuthentication(reason: reason)
    }

    private func evaluateOwnerAuthentication(reason: String) async -> Bool {
        guard !isAuthenticating else { return false }
        isAuthenticating = true
        defer { isAuthenticating = false }

        let context = LAContext()
        context.localizedCancelTitle = "取消"
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            lastAuthError = error?.localizedDescription ?? "设备未开启生物识别或锁屏密码"
            return false
        }
        do {
            let success = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            if !success {
                lastAuthError = "身份验证未通过"
                AppLog.security.warning("本地身份验证未通过")
            } else {
                AppLog.security.info("本地身份验证通过")
            }
            return success
        } catch {
            lastAuthError = error.localizedDescription
            AppLog.security.logError(error, context: "本地身份验证异常")
            return false
        }
    }
}
