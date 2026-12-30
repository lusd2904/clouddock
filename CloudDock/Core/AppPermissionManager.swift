import Foundation
import SwiftData
import SwiftUI

/// 待用户确认的硬件能力权限弹窗请求模型
struct PermissionPromptRequest: Identifiable, Equatable {
    let id: UUID
    let appId: String
    let appName: String
    let permission: CapabilityPermission
    let detail: String

    init(
        id: UUID = UUID(),
        appId: String,
        appName: String,
        permission: CapabilityPermission,
        detail: String
    ) {
        self.id = id
        self.appId = appId
        self.appName = appName
        self.permission = permission
        self.detail = detail
    }
}

/// 云壳 v3.0 细粒度硬件能力权限闸门（基于 SwiftData `AppPermissionGrant` + 串行排队防续体覆盖）
@MainActor
final class AppPermissionManager: ObservableObject {
    static let shared = AppPermissionManager()

    /// 可由主容器启动时注入默认 `ModelContext`，使未显式传参的桥接调用也能自动落库
    var defaultModelContext: ModelContext? = nil

    /// 当前正在等待用户弹窗决策的权限请求（Wave 2 UI 直接绑定展示权限弹窗）
    @Published var pendingRequest: PermissionPromptRequest? = nil

    private struct QueuedPrompt {
        let request: PermissionPromptRequest
        let context: ModelContext?
        let continuation: CheckedContinuation<Bool, Never>
    }

    private var activePrompt: QueuedPrompt? = nil
    private var promptQueue: [QueuedPrompt] = []

    /// 内存兜底持久化键（当调用方未传入 ModelContext 且未设置 defaultModelContext 时保持持久决策）
    private static let fallbackDefaultsKey = "clouddock.v3.permission.grants.fallback"
    private var fallbackGrants: [String: String] = [:]

    private init() {
        if let dict = UserDefaults.standard.dictionary(forKey: Self.fallbackDefaultsKey) as? [String: String] {
            fallbackGrants = dict
        }
    }

    // MARK: - 请求授权（挂起等待用户决策）

    /// 检查并按需弹窗请求某应用对某项原生能力的授权
    func requestPermission(
        _ permission: CapabilityPermission,
        appId: String,
        appName: String,
        detail: String,
        context: ModelContext? = nil
    ) async -> Bool {
        let effectiveContext = context ?? defaultModelContext
        let grantId = AppPermissionGrant.makeId(appId: appId, permission: permission)

        // 1. 优先查询 SwiftData 持久化授权记录
        if let ctx = effectiveContext, let existing = fetchGrant(id: grantId, in: ctx) {
            syncFallback(grantId: grantId, status: existing.status)
            return existing.status == .always
        }

        // 2. 兜底查询 UserDefaults 缓存（无 ModelContext 时）
        if effectiveContext == nil, let cachedRaw = fallbackGrants[grantId],
           let status = PermissionGrantStatus(rawValue: cachedRaw) {
            return status == .always
        }

        // 3. 未决定：入队并挂起 CheckedContinuation 等待用户通过 resolvePending 裁决
        let req = PermissionPromptRequest(
            appId: appId,
            appName: appName.isEmpty ? appId : appName,
            permission: permission,
            detail: detail.isEmpty ? permission.riskDescription : detail
        )

        return await withCheckedContinuation { continuation in
            let item = QueuedPrompt(request: req, context: effectiveContext, continuation: continuation)
            if self.activePrompt == nil {
                self.activePrompt = item
                self.pendingRequest = item.request
            } else {
                self.promptQueue.append(item)
            }
        }
    }

    /// 用户在权限弹窗中点击「仅本次允许 / 始终允许 / 拒绝」后调用
    func resolvePending(decision: PermissionDecision) {
        guard let current = activePrompt else {
            pendingRequest = nil
            return
        }

        let req = current.request
        let grantId = AppPermissionGrant.makeId(appId: req.appId, permission: req.permission)
        let allowed: Bool

        switch decision {
        case .allowOnce:
            allowed = true
        case .allowAlways:
            allowed = true
            persistGrant(
                appId: req.appId,
                appName: req.appName,
                permission: req.permission,
                status: .always,
                context: current.context ?? defaultModelContext
            )
            syncFallback(grantId: grantId, status: .always)
        case .deny:
            allowed = false
            persistGrant(
                appId: req.appId,
                appName: req.appName,
                permission: req.permission,
                status: .denied,
                context: current.context ?? defaultModelContext
            )
            syncFallback(grantId: grantId, status: .denied)
        }

        // 先推进队列，再 resume 避免重入竞态
        if !promptQueue.isEmpty {
            let next = promptQueue.removeFirst()
            activePrompt = next
            pendingRequest = next.request
        } else {
            activePrompt = nil
            pendingRequest = nil
        }

        current.continuation.resume(returning: allowed)
    }

    // MARK: - 权限管理中心（查询 / 撤销 / 清空）

    /// 查询全部持久化授权记录（按更新时间倒序）
    func allGrants(in context: ModelContext) -> [AppPermissionGrant] {
        let descriptor = FetchDescriptor<AppPermissionGrant>(
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        return (try? context.fetch(descriptor)) ?? []
    }

    /// 撤销指定应用与能力的持久化授权
    func revokeGrant(appId: String, permission: CapabilityPermission, context: ModelContext? = nil) {
        let grantId = AppPermissionGrant.makeId(appId: appId, permission: permission)
        removeFallback(grantId: grantId)
        guard let ctx = context ?? defaultModelContext else { return }
        if let existing = fetchGrant(id: grantId, in: ctx) {
            ctx.delete(existing)
            try? ctx.save()
        }
    }

    /// 直接撤销一条 `AppPermissionGrant` 记录
    func revokeGrant(_ grant: AppPermissionGrant, context: ModelContext) {
        removeFallback(grantId: grant.id)
        context.delete(grant)
        try? context.save()
    }

    /// 更新已有授权记录状态（如在权限中心手动切换「始终允许」/「已拒绝」）
    func updateGrantStatus(_ grant: AppPermissionGrant, status: PermissionGrantStatus, context: ModelContext) {
        grant.status = status
        grant.updatedAt = Date()
        syncFallback(grantId: grant.id, status: status)
        try? context.save()
    }

    /// 撤销某应用下的全部授权
    func revokeAllGrants(forAppId appId: String, in context: ModelContext) {
        let all = allGrants(in: context).filter { $0.appId == appId }
        for g in all {
            removeFallback(grantId: g.id)
            context.delete(g)
        }
        try? context.save()
    }

    /// 清空全部授权记录
    func clearAllGrants(in context: ModelContext) {
        let all = allGrants(in: context)
        for g in all {
            context.delete(g)
        }
        fallbackGrants.removeAll()
        UserDefaults.standard.removeObject(forKey: Self.fallbackDefaultsKey)
        try? context.save()
    }

    // MARK: - 内部持久化辅助

    private func fetchGrant(id: String, in context: ModelContext) -> AppPermissionGrant? {
        let targetId = id
        let descriptor = FetchDescriptor<AppPermissionGrant>(
            predicate: #Predicate { $0.id == targetId }
        )
        return (try? context.fetch(descriptor))?.first
    }

    private func persistGrant(
        appId: String,
        appName: String,
        permission: CapabilityPermission,
        status: PermissionGrantStatus,
        context: ModelContext?
    ) {
        guard let context else { return }
        let grantId = AppPermissionGrant.makeId(appId: appId, permission: permission)
        if let existing = fetchGrant(id: grantId, in: context) {
            existing.appName = appName
            existing.status = status
            existing.updatedAt = Date()
        } else {
            let grant = AppPermissionGrant(
                appId: appId,
                appName: appName,
                permission: permission,
                status: status,
                updatedAt: Date()
            )
            context.insert(grant)
        }
        try? context.save()
    }

    private func syncFallback(grantId: String, status: PermissionGrantStatus) {
        fallbackGrants[grantId] = status.rawValue
        UserDefaults.standard.set(fallbackGrants, forKey: Self.fallbackDefaultsKey)
    }

    private func removeFallback(grantId: String) {
        fallbackGrants.removeValue(forKey: grantId)
        UserDefaults.standard.set(fallbackGrants, forKey: Self.fallbackDefaultsKey)
    }
}
