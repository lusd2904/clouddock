import SwiftData
import SwiftUI

/// 应用权限管理中心（按应用分组管理已授权与已拒绝的设备权限）
struct PermissionCenterSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.cloudDockTheme) private var cloudTheme
    @Query(sort: \AppPermissionGrant.updatedAt, order: .reverse) private var grants: [AppPermissionGrant]

    var embeddedInNavigation: Bool = false
    let onToast: (String) -> Void

    @State private var confirmClearAll: Bool = false

    private struct AppPermissionGroup: Identifiable {
        let id: String
        let appName: String
        let items: [AppPermissionGrant]
    }

    private var groupedGrants: [AppPermissionGroup] {
        var bucket: [String: [AppPermissionGrant]] = [:]
        var nameMap: [String: String] = [:]
        for g in grants {
            bucket[g.appId, default: []].append(g)
            if nameMap[g.appId] == nil || !g.appName.isEmpty {
                nameMap[g.appId] = g.appName.isEmpty ? g.appId : g.appName
            }
        }
        return bucket.keys.sorted { (nameMap[$0] ?? $0) < (nameMap[$1] ?? $1) }.map { appId in
            AppPermissionGroup(
                id: appId,
                appName: nameMap[appId] ?? appId,
                items: bucket[appId] ?? []
            )
        }
    }

    var body: some View {
        Group {
            if embeddedInNavigation {
                permissionList
            } else {
                NavigationStack {
                    permissionList
                }
            }
        }
    }

    private var permissionList: some View {
        List {
            Group {
                if groupedGrants.isEmpty {
                    Section {
                        VStack(spacing: 10) {
                            Image(systemName: "hand.raised.circle")
                                .font(.system(size: 36, weight: .light))
                                .foregroundStyle(.secondary)
                            Text("暂无应用权限记录")
                                .font(.subheadline.bold())
                            Text("当应用申请使用日历、扫描、语音、定位或局域网能力时，你的选择会记录在这里，随时可修改或撤销。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 22)
                    }
                } else {
                    ForEach(groupedGrants) { group in
                        Section {
                            ForEach(group.items) { grant in
                                grantRow(grant)
                                    .swipeActions(edge: .trailing) {
                                        Button(role: .destructive) {
                                            revokeSingle(grant)
                                        } label: {
                                            Label("撤销", systemImage: "trash")
                                        }
                                    }
                            }
                        } header: {
                            HStack {
                                Text(group.appName)
                                Spacer()
                                Button("全部撤销") {
                                    let aid = group.id
                                    let aname = group.appName
                                    AppPermissionManager.shared.revokeAllGrants(forAppId: aid, in: modelContext)
                                    onToast("已撤销「\(aname)」的全部权限")
                                }
                                .font(.caption2.bold())
                                .foregroundStyle(DesignTokens.dangerCoral)
                            }
                        }
                    }
                }
            }
            .cloudGlassRow(theme: cloudTheme)
        }
        .cloudGlassForm(theme: cloudTheme)
        .navigationTitle("应用权限管理")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !embeddedInNavigation {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            if !grants.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Button(role: .destructive) {
                        confirmClearAll = true
                    } label: {
                        Text("全部重置")
                            .font(.caption.bold())
                            .foregroundStyle(DesignTokens.dangerCoral)
                    }
                }
            }
        }
        .alert("确认重置全部权限记录？", isPresented: $confirmClearAll) {
            Button("取消", role: .cancel) {}
            Button("全部重置", role: .destructive) {
                AppPermissionManager.shared.clearAllGrants(in: modelContext)
                onToast("已重置全部应用权限")
            }
        } message: {
            Text("重置后，各应用下次请求设备能力时将重新弹窗询问你。")
        }
    }

    private func grantRow(_ grant: AppPermissionGrant) -> some View {
        let perm = grant.permission
        let isAllowed = grant.status == .always
        return HStack(spacing: 12) {
            Image(systemName: perm?.iconName ?? "lock.shield.fill")
                .font(.subheadline)
                .foregroundStyle(isAllowed ? DesignTokens.runningMint : DesignTokens.dangerCoral)
                .frame(width: 28, height: 28)
                .background((isAllowed ? DesignTokens.runningMint : DesignTokens.dangerCoral).opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(Self.plainPermissionTitle(perm, raw: grant.permissionRaw))
                    .font(.subheadline.weight(.medium))
                Text(isAllowed ? "始终允许" : "已拒绝")
                    .font(.caption2)
                    .foregroundStyle(isAllowed ? DesignTokens.runningMint : DesignTokens.dangerCoral)
            }

            Spacer()

            Toggle("", isOn: Binding(
                get: { grant.status == .always },
                set: { allow in
                    let next: PermissionGrantStatus = allow ? .always : .denied
                    AppPermissionManager.shared.updateGrantStatus(grant, status: next, context: modelContext)
                    onToast(allow ? "已改为始终允许" : "已改为拒绝访问")
                }
            ))
            .labelsHidden()
        }
        .padding(.vertical, 2)
    }

    private func revokeSingle(_ grant: AppPermissionGrant) {
        let permTitle = Self.plainPermissionTitle(grant.permission, raw: grant.permissionRaw)
        AppPermissionManager.shared.revokeGrant(grant, context: modelContext)
        onToast("已撤销「\(permTitle)」授权")
    }

    fileprivate static func plainPermissionTitle(_ perm: CapabilityPermission?, raw: String) -> String {
        guard let perm else { return raw }
        switch perm {
        case .calendarWrite: return "写入日历与提醒"
        case .documentScan: return "扫描文档与提取文字"
        case .speech: return "语音播报与语音输入"
        case .location: return "获取当前位置"
        case .barcodeBatch: return "连续扫描条码"
        case .networkLan: return "访问局域网设备"
        }
    }

    fileprivate static func plainPermissionDetail(_ perm: CapabilityPermission, fallback: String) -> String {
        switch perm {
        case .calendarWrite: return "允许向你的手机日历和提醒事项中添加日程或待办。"
        case .documentScan: return "允许打开相机扫描纸质文档，并在手机本地离线提取文字。"
        case .speech: return "允许朗读文字提示，或使用麦克风把语音转成文字。"
        case .location: return "允许获取你当前的所在位置和地址信息。"
        case .barcodeBatch: return "允许打开相机连续扫描多个二维码或条形码。"
        case .networkLan: return "允许连接同一 Wi-Fi 下的局域网设备或服务。"
        }
    }
}

// MARK: - 全局权限询问弹窗覆盖层

struct PermissionPromptOverlay: View {
    @Environment(\.cloudDockTheme) private var cloudTheme

    let request: PermissionPromptRequest
    let onDecision: (PermissionDecision) -> Void

    private var actionTitle: String {
        PermissionCenterSheet.plainPermissionTitle(request.permission, raw: request.permission.rawValue)
    }

    private var actionDetail: String {
        let raw = request.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty || raw.contains("OCR") {
            return PermissionCenterSheet.plainPermissionDetail(request.permission, fallback: raw)
        }
        return raw
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.42)
                .ignoresSafeArea()

            VStack(spacing: 16) {
                ZStack {
                    Circle()
                        .fill(cloudTheme.accentColor.opacity(0.16))
                        .frame(width: 56, height: 56)
                    Image(systemName: request.permission.iconName)
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(cloudTheme.accentColor)
                }

                VStack(spacing: 6) {
                    Text("「\(request.appName)」想要\(actionTitle)")
                        .font(.headline)
                        .multilineTextAlignment(.center)

                    Text(actionDetail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(spacing: 8) {
                    Button {
                        onDecision(.allowOnce)
                    } label: {
                        Text("仅本次允许")
                            .font(.subheadline.bold())
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(cloudTheme.primaryButtonGradient, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button {
                        onDecision(.allowAlways)
                    } label: {
                        Text("始终允许")
                            .font(.subheadline.bold())
                            .foregroundStyle(cloudTheme.accentColor)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(cloudTheme.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button {
                        onDecision(.deny)
                    } label: {
                        Text("拒绝")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(DesignTokens.dangerCoral)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(DesignTokens.dangerCoral.opacity(0.10), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(22)
            .frame(maxWidth: 332)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .stroke(DesignTokens.homeWidgetBorder(for: cloudTheme), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.24), radius: 24, y: 10)
            .padding(.horizontal, 24)
        }
    }
}
