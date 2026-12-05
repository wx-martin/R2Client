import SwiftUI
import R2Core

struct BrowserView: View {
    @State private var path: [String] = []

    var body: some View {
        NavigationStack(path: $path) {
            ObjectListView(prefix: "")
                .navigationDestination(for: String.self) { prefix in
                    ObjectListView(prefix: prefix)
                }
        }
    }
}

struct ObjectListView: View {
    let prefix: String
    @EnvironmentObject private var model: AppModel

    @State private var objects: [RemoteObject] = []
    @State private var prefixes: [String] = []
    @State private var isLoading = false
    @State private var hasLoaded = false

    var body: some View {
        List {
            if !prefixes.isEmpty {
                Section("文件夹") {
                    ForEach(prefixes, id: \.self) { item in
                        NavigationLink(value: item) {
                            Label(displayName(item), systemImage: "folder.fill")
                                .foregroundStyle(.primary)
                        }
                    }
                }
            }

            Section("对象") {
                if objects.isEmpty {
                    if isLoading {
                        HStack {
                            Spacer()
                            ProgressView()
                            Spacer()
                        }
                    } else {
                        Text(hasLoaded ? "此位置没有对象" : "下拉刷新")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }

                ForEach(objects) { object in
                    Button {
                        Task { await model.download(key: object.key) }
                    } label: {
                        ObjectRow(object: object)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(prefix.isEmpty ? .large : .inline)
        .refreshable { await load() }
        .task(id: prefix) { await load() }
    }

    private var title: String {
        prefix.isEmpty ? "文件" : displayName(prefix)
    }

    private func displayName(_ value: String) -> String {
        let trimmed = value.hasSuffix("/") ? String(value.dropLast()) : value
        let last = (trimmed as NSString).lastPathComponent
        return last.isEmpty ? value : last
    }

    private func load() async {
        guard model.isConfigured else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let listing = try await model.list(prefix: prefix)
            objects = listing.objects
            prefixes = listing.prefixes
        } catch {
            model.lastError = error.localizedDescription
        }
        hasLoaded = true
    }
}

struct ObjectRow: View {
    let object: RemoteObject

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "doc")
                .foregroundStyle(.secondary)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(ByteFormatter.string(object.size))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Image(systemName: "arrow.down.circle")
                .foregroundStyle(.tint)
        }
        .contentShape(Rectangle())
    }

    private var name: String {
        let last = (object.key as NSString).lastPathComponent
        return last.isEmpty ? object.key : last
    }
}
