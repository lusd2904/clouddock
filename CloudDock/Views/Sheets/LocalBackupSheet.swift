import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// 本地一键加密配置备份与恢复页面（支持 AES-256-GCM 加密 `.cdbackup` 与明文 `.json`）
struct LocalBackupSheet: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.cloudDockTheme) private var cloudTheme

    @Query(sort: \CloudApp.sortOrder) private var apps: [CloudApp]
    @Query(sort: \CloudWidget.sortOrder) private var widgets: [CloudWidget]
    @Query(sort: \CloudUserScript.updatedAt, order: .reverse) private var userScripts: [CloudUserScript]

    @ObservedObject var settings: AppSettings
    let onRestored: () -> Void
    let onShowToast: (String) -> Void

    @State private var encryptExport: Bool = true
    @State private var exportPassphrase: String = ""
    @State private var exportedFileURL: URL? = nil
    @State private var exportError: String? = nil

    @State private var showImporter: Bool = false
    @State private var pendingImportData: Data? = nil
    @State private var pendingImportEncrypted: Bool = false
    @State private var importPassphrase: String = ""
    @State private var restorePreferences: Bool = true
    @State private var previewBundle: CloudBackupService.CloudDockBackupBundle? = nil
    @State private var importError: String? = nil

    private var nonSystemAppCount: Int {
        apps.filter { !$0.isSystemApp }.count
    }

    var body: some View {
        Form {
            Group {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("当前可备份配置", systemImage: "externaldrive.fill.badge.checkmark")
                            .font(.subheadline.bold())
                        Text("应用 \(nonSystemAppCount) 个 · 小组件 \(widgets.count) 个 · 网页脚本 \(userScripts.count) 个 · 外观与桌面偏好")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("安全说明：备份文件绝不包含 Keychain 密码、云端 JWT 令牌或私有推送 Key。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }

                Section("导出本地备份") {
                    Toggle("使用 AES-256-GCM 密码加密（推荐）", isOn: $encryptExport)

                    if encryptExport {
                        SecureField("设置备份密码（至少 6 位）", text: $exportPassphrase)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }

                    Button {
                        generateExportFile()
                    } label: {
                        Label(encryptExport ? "生成加密备份 (.cdbackup)" : "生成明文备份 (.json)", systemImage: "arrow.up.doc.fill")
                    }
                    .disabled(encryptExport && exportPassphrase.trimmingCharacters(in: .whitespacesAndNewlines).count < 6)

                    if let fileURL = exportedFileURL {
                        ShareLink(item: fileURL) {
                            Label("保存或分享：\(fileURL.lastPathComponent)", systemImage: "square.and.arrow.up")
                                .font(.subheadline.bold())
                                .foregroundStyle(DesignTokens.runningMint)
                        }
                    }

                    if let exportError {
                        Text(exportError)
                            .font(.caption)
                            .foregroundStyle(DesignTokens.dangerCoral)
                    }
                }

                Section("从本地文件恢复") {
                    Button {
                        importError = nil
                        previewBundle = nil
                        pendingImportData = nil
                        importPassphrase = ""
                        showImporter = true
                    } label: {
                        Label("选择备份文件 (.cdbackup / .json)", systemImage: "arrow.down.doc.fill")
                    }

                    if pendingImportData != nil && previewBundle == nil && pendingImportEncrypted {
                        SecureField("输入该备份的解密密码", text: $importPassphrase)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                        Button("解密并预览内容") {
                            decodePendingImport()
                        }
                        .disabled(importPassphrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if let bundle = previewBundle {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("备份预览（v\(bundle.appVersion)）")
                                .font(.subheadline.bold())
                            Text("包含：应用 \(bundle.apps.count) 个 · 小组件 \(bundle.widgets.count) 个 · 网页脚本 \(bundle.userScripts.count) 个")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)

                        Toggle("同时恢复外观与桌面偏好设置", isOn: $restorePreferences)

                        Button {
                            confirmRestore(bundle)
                        } label: {
                            Label("确认合并恢复到本机", systemImage: "checkmark.seal.fill")
                                .foregroundStyle(cloudTheme.accentColor)
                        }
                    }

                    if let importError {
                        Text(importError)
                            .font(.caption)
                            .foregroundStyle(DesignTokens.dangerCoral)
                    }
                }
            }
            .cloudGlassRow(theme: cloudTheme)
        }
        .cloudGlassForm(theme: cloudTheme)
        .navigationTitle("本地加密备份")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.json, .data, .item],
            allowsMultipleSelection: false
        ) { result in
            handlePickedFile(result)
        }
    }

    private func generateExportFile() {
        exportError = nil
        do {
            let bundle = CloudBackupService.createBundle(
                apps: apps,
                widgets: widgets,
                userScripts: userScripts,
                settings: settings
            )
            let pwd = encryptExport ? exportPassphrase.trimmingCharacters(in: .whitespacesAndNewlines) : nil
            let data = try CloudBackupService.encodeBundle(bundle, passphrase: pwd)
            let fmt = DateFormatter()
            fmt.dateFormat = "yyyyMMdd-HHmmss"
            let ext = encryptExport ? "cdbackup" : "json"
            let filename = "CloudDock-Backup-\(fmt.string(from: Date())).\(ext)"
            let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
            try data.write(to: tempURL, options: .atomic)
            exportedFileURL = tempURL
            onShowToast("已生成备份文件：\(filename)")
        } catch {
            exportError = error.localizedDescription
            AppLog.app.logError(error, context: "生成本地备份文件失败")
        }
    }

    private func handlePickedFile(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let err):
            importError = err.localizedDescription
        case .success(let urls):
            guard let url = urls.first else { return }
            let accessed = url.startAccessingSecurityScopedResource()
            defer {
                if accessed { url.stopAccessingSecurityScopedResource() }
            }
            do {
                let data = try Data(contentsOf: url)
                pendingImportData = data
                pendingImportEncrypted = CloudBackupService.isEncryptedBackupData(data)
                if !pendingImportEncrypted {
                    decodePendingImport()
                }
            } catch {
                importError = "无法读取所选文件：\(error.localizedDescription)"
            }
        }
    }

    private func decodePendingImport() {
        guard let data = pendingImportData else { return }
        importError = nil
        do {
            let bundle = try CloudBackupService.decodeBundle(
                from: data,
                passphrase: pendingImportEncrypted ? importPassphrase : nil
            )
            previewBundle = bundle
        } catch {
            importError = error.localizedDescription
        }
    }

    private func confirmRestore(_ bundle: CloudBackupService.CloudDockBackupBundle) {
        importError = nil
        do {
            let summary = try CloudBackupService.applyBackup(
                bundle,
                to: modelContext,
                settings: settings,
                restorePreferences: restorePreferences
            )
            onRestored()
            onShowToast("恢复完成：\(summary.descriptionText)")
            previewBundle = nil
            pendingImportData = nil
            importPassphrase = ""
        } catch {
            importError = error.localizedDescription
            AppLog.app.logError(error, context: "本地备份恢复失败")
        }
    }
}
