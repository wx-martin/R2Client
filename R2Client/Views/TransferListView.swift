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
                                    TransferRow(job: job, rate: model.rates[job.id] ?? 0)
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
                                    TransferRow(job: job, rate: model.rates[job.id] ?? 0)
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
            .sheet(isPresented: $showImporter) {
                DocumentPicker(
                    contentTypes: UTType.uploadable,
                    onPick: { url in
                        showImporter = false
                        Task { await upload(url) }
                    },
                    onCancel: { showImporter = false }
                )
                .ignoresSafeArea()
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
            .appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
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
    let rate: Double

    var body: some View {
        HStack(alignment: .top, spacing: Theme.rowSpacing) {
            Image(systemName: job.kind.symbolName)
                .font(.title3)
                .foregroundStyle(accentColor)
                .frame(width: Theme.iconWidth, alignment: .center)

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(job.displayName)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(job.state.displayName)
                        .font(.caption)
                        .foregroundStyle(job.statusColor)
                }

                Text(detailText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                if job.showsProgress {
                    HStack(spacing: 8) {
                        ProgressView(value: job.progress)
                            .progressViewStyle(.linear)
                            .tint(accentColor)
                        Text("\(Int(job.progress * 100))%")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 34, alignment: .trailing)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var accentColor: Color {
        job.kind == .upload ? .accentColor : .green
    }

    private var detailText: String {
        if job.state == .failed, let message = job.errorMessage {
            return message
        }
        if job.state == .completed {
            return ByteFormatter.string(job.totalBytes)
        }

        let progressText = "\(ByteFormatter.string(job.transferredBytes)) / \(ByteFormatter.string(job.totalBytes))"

        if job.state == .paused {
            return progressText + " · 已暂停"
        }
        if job.state == .cancelled {
            return progressText + " · 已取消"
        }

        var pieces: [String] = [progressText]
        if rate > 1 {
            pieces.append(ByteFormatter.speed(rate))
            if let eta = etaText {
                pieces.append("剩余 \(eta)")
            }
        } else if job.state == .queued {
            pieces.append("等待中")
        }
        return pieces.joined(separator: " · ")
    }

    private var etaText: String? {
        guard rate > 1, job.totalBytes > job.transferredBytes else { return nil }
        let remaining = Double(job.totalBytes - job.transferredBytes) / rate
        guard remaining.isFinite, remaining > 0 else { return nil }
        return DurationFormatter.string(seconds: remaining)
    }
}
