import SwiftUI
import R2Core

struct TransferDetailView: View {
    let jobID: UUID
    @EnvironmentObject private var model: AppModel

    private var job: TransferJob? {
        model.jobs.first { $0.id == jobID }
    }

    var body: some View {
        Group {
            if let job {
                content(for: job)
            } else {
                ContentUnavailableShape(text: "任务已删除")
            }
        }
        .navigationTitle(job?.displayName ?? "详情")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func content(for job: TransferJob) -> some View {
        Form {
            Section("状态") {
                LabeledContent("方向", value: job.kind.displayName)
                LabeledContent("状态", value: job.state.displayName)
                LabeledContent("进度", value: "\(Int(job.progress * 100))%")
                LabeledContent("已传输", value: ByteFormatter.string(job.transferredBytes))
                LabeledContent("总大小", value: job.totalBytes > 0 ? ByteFormatter.string(job.totalBytes) : "—")
                if let rate = model.rates[job.id], rate > 1, job.state == .running {
                    LabeledContent("速度", value: ByteFormatter.speed(rate))
                    if job.totalBytes > job.transferredBytes {
                        let remaining = Double(job.totalBytes - job.transferredBytes) / rate
                        LabeledContent(
                            "剩余时间",
                            value: DurationFormatter.string(seconds: remaining)
                        )
                    }
                }
                if job.showsProgress {
                    HStack(spacing: 8) {
                        ProgressView(value: job.progress)
                        Text("\(Int(job.progress * 100))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("对象") {
                LabeledContent("Bucket", value: job.bucket)
                LabeledContent("Key", value: job.objectKey)
                LabeledContent("本地路径", value: URL(fileURLWithPath: job.localPath).lastPathComponent)
            }

            if job.kind == .upload, job.partSize > 0 {
                Section("分片") {
                    LabeledContent("分片大小", value: ByteFormatter.string(job.partSize))
                    LabeledContent("已完成分片", value: "\(job.parts.count)")
                    if let uploadID = job.uploadID {
                        LabeledContent("Upload ID", value: String(uploadID.prefix(12)) + "…")
                    }
                }
            }

            if job.kind == .download, !job.chunks.isEmpty {
                Section("分片") {
                    LabeledContent("分片数量", value: "\(job.chunks.count)")
                    LabeledContent(
                        "已完成分片",
                        value: "\(job.chunks.filter(\.isComplete).count)"
                    )
                }
            }

            if let message = job.errorMessage {
                Section("错误") {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }

            Section {
                controls(for: job)
            }
        }
    }

    @ViewBuilder
    private func controls(for job: TransferJob) -> some View {
        if job.state == .running || job.state == .queued {
            Button("暂停") {
                Task { await model.pause(job) }
            }
        }

        if job.state == .paused || job.state == .failed {
            Button("继续") {
                Task { await model.resume(job) }
            }
        }

        if !job.state.isTerminal {
            Button("取消", role: .destructive) {
                Task { await model.cancel(job) }
            }
        }

        if job.state.isTerminal {
            Button("移除记录", role: .destructive) {
                Task { await model.remove(job) }
            }
        }
    }
}

struct ContentUnavailableShape: View {
    let text: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "tray")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(.tertiary)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
