import SwiftUI
import UIKit
import R2Core

/// Object inspector: preview, download, share link, delete.
struct ObjectDetailView: View {
    let object: RemoteObject

    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var previewURL: URL?
    @State private var showPreview = false
    @State private var preparingPreview = false
    @State private var showDeleteConfirm = false
    @State private var localError: String?

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(displayName)
                        .font(.headline)
                    Text(ByteFormatter.string(object.size))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }

            Section {
                Button {
                    Task { await preparePreview() }
                } label: {
                    Label("预览", systemImage: "eye")
                }
                .disabled(preparingPreview)

                Button {
                    Task { await model.download(key: object.key) }
                } label: {
                    Label("下载", systemImage: "arrow.down.circle")
                }

                Button {
                    copyLink()
                } label: {
                    Label("复制下载链接", systemImage: "link")
                }
            }

            Section("信息") {
                LabeledContent("路径", value: object.key)
                if let etag = object.etag {
                    LabeledContent(
                        "ETag",
                        value: etag.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                    )
                }
                if let modified = object.lastModified {
                    LabeledContent(
                        "修改时间",
                        value: modified.formatted(date: .abbreviated, time: .shortened)
                    )
                }
            }

            Section {
                Button("删除", role: .destructive) {
                    showDeleteConfirm = true
                }
            }
        }
        .navigationTitle(displayName)
        .navigationBarTitleDisplayMode(.inline)
        .overlay {
            if preparingPreview {
                ProgressView("准备预览…")
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .sheet(isPresented: $showPreview) {
            if let previewURL {
                QuickLookPreview(url: previewURL)
                    .ignoresSafeArea()
            }
        }
        .alert("删除此文件？", isPresented: $showDeleteConfirm) {
            Button("删除", role: .destructive) {
                Task { await performDelete() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("删除后无法恢复。")
        }
        .alert(
            "提示",
            isPresented: Binding(
                get: { localError != nil },
                set: { if !$0 { localError = nil } }
            )
        ) {
            Button("好", role: .cancel) {}
        } message: {
            Text(localError ?? "")
        }
    }

    private var displayName: String {
        let last = (object.key as NSString).lastPathComponent
        return last.isEmpty ? object.key : last
    }

    private func preparePreview() async {
        preparingPreview = true
        defer { preparingPreview = false }
        do {
            let url = try await model.fetchForPreview(key: object.key)
            previewURL = url
            showPreview = true
        } catch {
            localError = error.localizedDescription
        }
    }

    private func copyLink() {
        guard let url = model.presignedURL(for: object.key) else {
            localError = "当前认证模式不支持生成分享链接。"
            return
        }
        UIPasteboard.general.string = url.absoluteString
        model.showToast("链接已复制，1 小时内有效")
    }

    private func performDelete() async {
        do {
            try await model.deleteObject(key: object.key)
            dismiss()
        } catch {
            localError = error.localizedDescription
        }
    }
}
