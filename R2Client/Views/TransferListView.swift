import SwiftUI
import UniformTypeIdentifiers
import R2Core

struct TransferListView: View {
    @EnvironmentObject private var model: AppModel
    @State private var showImporter = false

    private var activeJobs: [TransferJob] {
        model.jobs.filter { !$0.state.isTerminal }
    }

    private var finishedJobs: [TransferJob] {
        model.jobs.filter { $0.state.isTerminal }
    }

    var body: some View {
        NavigationStack {
            List {
                if model.jobs.isEmpty {
                    emptyState
                } else {
                    if !activeJobs.isEmpty {
                        Section("进行中") {
                            ForEach(activeJobs) { job in
                                NavigationLink(value: job) {
                                    TransferRow(job: job)
                                }
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    Button(role: .destructive) {
                                        Task { await model.cancel(job) }
                                    } label: {
                                        Label("取消", systemImage: "xmark")
                                    }
                                }
                            }
                        }
                    }

                    if !finishedJobs.isEmpty {
                        Section("已完成") {
                            ForEach(finishedJobs) { job in
                                NavigationLink(value: job) {
                                    TransferRow(job: job)
                                }
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    Button(role: .destructive) {
                                        Task { await model.remove(job) }
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("传输")
            .navigationDestination(for: TransferJob.self) { job in
                TransferDetailView(jobID: job.id)
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showImporter = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("上传文件")
                }
            }
            .refreshable { await model.refreshJobs() }
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [.item],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    Task { await upload(url) }
                case .failure(let error):
                    model.lastError = error.localizedDescription
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "arrow.up.arrow.down.circle")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.tertiary)
            Text("暂无传输任务")
                .font(.headline)
            Text(model.isConfigured ? "点右上角 + 选择文件开始上传" : "请先在设置中配置 R2 账户")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
        .listRowBackground(Color.clear)
    }

    private func upload(_ url: URL) async {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent(url.lastPathComponent)
        try? FileManager.default.removeItem(at: temporary)
        do {
            try FileManager.default.copyItem(at: url, to: temporary)
        } catch {
            model.lastError = "无法读取所选文件：\(error.localizedDescription)"
            return
        }

        let contentType = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
            ?? "application/octet-stream"
        await model.upload(
            fileURL: temporary,
            key: Persistence.uploadKey(for: url.lastPathComponent),
            contentType: contentType
        )
    }
}

struct TransferRow: View {
    let job: TransferJob

    var body: some View {
        HStack(alignment: .top, spacing: Theme.rowSpacing) {
            Image(systemName: job.kind.symbolName)
                .font(.title3)
                .foregroundStyle(job.kind == .upload ? Color.accentColor : Color.green)
                .frame(width: Theme.iconWidth, alignment: .center)

            VStack(alignment: .leading, spacing: Theme.compactSpacing) {
                HStack(alignment: .firstTextBaseline) {
                    Text(job.displayName)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text(job.state.displayName)
                        .font(.caption)
                        .foregroundStyle(job.statusColor)
                }

                Text(detailText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                if job.showsProgress {
                    ProgressView(value: job.progress)
                        .tint(job.kind == .upload ? .accentColor : .green)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var detailText: String {
        if let message = job.errorMessage, job.state == .failed {
            return message
        }
        if job.state == .completed {
            return ByteFormatter.string(job.totalBytes)
        }
        return job.subtitle
    }
}
