import SwiftUI
import R2Core

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel

    @State private var authMode: AuthMode = .s3Credentials
    @State private var accountID = ""
    @State private var bucket = ""
    @State private var accessKeyID = ""
    @State private var secretAccessKey = ""
    @State private var apiKey = ""
    @State private var apiKeyHeader: APIKeyHeaderStyle = .bearer
    @State private var endpoint = ""
    @State private var concurrency = 4
    @State private var partSizeMB = 8
    @State private var thresholdMB = 16
    @State private var isSaving = false
    @State private var didSave = false
    @State private var loaded = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("模式", selection: $authMode) {
                        ForEach(AuthMode.allCases, id: \.self) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    Text(authMode.detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("认证方式")
                }

                Section {
                    TextField("Bucket", text: $bucket)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    TextField("Endpoint", text: $endpoint)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)

                    if authMode == .s3Credentials {
                        TextField("Account ID", text: $accountID)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                } header: {
                    Text("服务端")
                } footer: {
                    Text(
                        authMode == .apiKey
                            ? "填写代理服务地址，例如 https://r2-proxy.example.workers.dev。"
                            : "Endpoint 留空时使用 <AccountID>.r2.cloudflarestorage.com。"
                    )
                }

                Section {
                    if authMode == .s3Credentials {
                        TextField("Access Key ID", text: $accessKeyID)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("Secret Access Key", text: $secretAccessKey)
                    } else {
                        SecureField("API Key", text: $apiKey)
                        Picker("请求头", selection: $apiKeyHeader) {
                            ForEach(APIKeyHeaderStyle.allCases, id: \.self) { style in
                                Text(style.displayName).tag(style)
                            }
                        }
                    }
                } header: {
                    Text(authMode == .s3Credentials ? "S3 密钥" : "API Key")
                } footer: {
                    Text(
                        authMode == .s3Credentials
                            ? "密钥写入本机 SQLite，仅用于生成请求签名。"
                            : "API Key 写入本机 SQLite，由代理服务校验后转发到 R2。"
                    )
                }

                Section("传输") {
                    Stepper("并发数 \(concurrency)", value: $concurrency, in: 1...8)
                    Stepper("分片大小 \(partSizeMB) MB", value: $partSizeMB, in: 5...64)
                    Stepper("分片阈值 \(thresholdMB) MB", value: $thresholdMB, in: 8...128)
                }

                Section {
                    Button {
                        Task { await save() }
                    } label: {
                        HStack {
                            Spacer()
                            if isSaving {
                                ProgressView()
                            } else {
                                Text(didSave ? "已保存" : "保存配置")
                                    .fontWeight(.medium)
                            }
                            Spacer()
                        }
                    }
                    .disabled(!canSave || isSaving)
                }

                Section("本地数据") {
                    LabeledContent("数据库大小", value: ByteFormatter.string(model.databaseSize))
                    Button("清除已完成记录", role: .destructive) {
                        Task { await model.clearFinished() }
                    }
                }

                Section("关于") {
                    LabeledContent("版本", value: AppInfo.display)
                    LabeledContent("认证模式", value: model.credentials?.config.authMode.displayName ?? "未配置")
                }
            }
            .navigationTitle("设置")
            .task {
                guard !loaded else { return }
                loadFromModel()
                loaded = true
            }
        }
    }

    private var canSave: Bool {
        guard !bucket.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        switch authMode {
        case .s3Credentials:
            let hasKey = !accessKeyID.trimmingCharacters(in: .whitespaces).isEmpty
            let hasSecret = !secretAccessKey.isEmpty
            let hasHost = !accountID.trimmingCharacters(in: .whitespaces).isEmpty
                || !endpoint.trimmingCharacters(in: .whitespaces).isEmpty
            return hasKey && hasSecret && hasHost
        case .apiKey:
            return !apiKey.trimmingCharacters(in: .whitespaces).isEmpty
                && !endpoint.trimmingCharacters(in: .whitespaces).isEmpty
        }
    }

    private func loadFromModel() {
        guard let stored = model.credentials else { return }
        let config = stored.config
        authMode = config.authMode
        accountID = config.accountID
        bucket = config.bucket
        accessKeyID = config.accessKeyID
        secretAccessKey = config.secretAccessKey
        apiKey = config.apiKey ?? ""
        apiKeyHeader = config.apiKeyHeader
        endpoint = config.endpoint ?? ""
        concurrency = stored.settings.concurrency
        partSizeMB = max(5, Int(stored.settings.partSize / (1024 * 1024)))
        thresholdMB = max(8, Int(stored.settings.multipartThreshold / (1024 * 1024)))
    }

    private func save() async {
        isSaving = true
        didSave = false
        defer { isSaving = false }

        let trimmedEndpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let config = R2Config(
            accountID: accountID.trimmingCharacters(in: .whitespacesAndNewlines),
            bucket: bucket.trimmingCharacters(in: .whitespacesAndNewlines),
            region: "auto",
            accessKeyID: accessKeyID.trimmingCharacters(in: .whitespacesAndNewlines),
            secretAccessKey: secretAccessKey,
            endpoint: trimmedEndpoint.isEmpty ? nil : trimmedEndpoint,
            authMode: authMode,
            apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? nil
                : apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
            apiKeyHeader: apiKeyHeader
        )
        let settings = TransferSettings(
            partSize: Int64(partSizeMB) * 1024 * 1024,
            downloadChunkSize: Int64(partSizeMB) * 1024 * 1024,
            concurrency: concurrency,
            multipartThreshold: Int64(thresholdMB) * 1024 * 1024
        )

        do {
            try await model.save(config: config, settings: settings)
            didSave = true
        } catch {
            model.lastError = error.localizedDescription
        }
    }
}
