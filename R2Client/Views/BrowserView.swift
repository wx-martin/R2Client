import SwiftUI
import R2Core

struct BrowserView: View {
    @State private var path = NavigationPath()

    var body: some View {
        NavigationStack(path: $path) {
            ObjectListView(prefix: "")
                .navigationDestination(for: String.self) { prefix in
                    ObjectListView(prefix: prefix)
                }
                .navigationDestination(for: RemoteObject.self) { object in
                    ObjectDetailView(object: object)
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
                    NavigationLink(value: object) {
                        ObjectRow(object: object)
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            Task { await delete(object) }
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                        Button {
                            Task { await model.download(key: object.key) }
                        } label: {
                            Label("下载", systemImage: "arrow.down.circle")
                        }
                    }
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
            hasLoaded = true
        } catch {
            // Leaving the screen cancels the `.task`; that is not a failure.
            if Task.isCancelled { return }
            if let urlError = error as? URLError, urlError.code == .cancelled { return }
            model.lastError = error.localizedDescription
        }
    }

    private func delete(_ object: RemoteObject) async {
        do {
            try await model.deleteObject(key: object.key)
            await load()
        } catch {
            model.lastError = error.localizedDescription
        }
    }
}

struct ObjectRow: View {
    let object: RemoteObject

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: iconName)
                .foregroundStyle(.tint)
                .frame(width: 22)

            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private var name: String {
        let last = (object.key as NSString).lastPathComponent
        return last.isEmpty ? object.key : last
    }

    private var subtitle: String {
        var pieces = [ByteFormatter.string(object.size)]
        if let date = object.lastModified {
            pieces.append(date.formatted(date: .numeric, time: .omitted))
        }
        return pieces.joined(separator: " · ")
    }

    private var iconName: String {
        switch (object.key as NSString).pathExtension.lowercased() {
        case "jpg", "jpeg", "png", "heic", "heif", "gif", "webp", "tiff":
            return "photo"
        case "mp4", "mov", "m4v", "avi", "mkv":
            return "film"
        case "pdf":
            return "doc.richtext"
        case "txt", "md", "json", "xml", "log", "csv":
            return "doc.text"
        case "zip", "rar", "7z", "tar", "gz", "bz2":
            return "archivebox"
        case "mp3", "wav", "m4a", "aac", "flac":
            return "waveform"
        case "doc", "docx", "pages":
            return "doc"
        case "xls", "xlsx", "numbers":
            return "tablecells"
        case "ppt", "pptx", "key":
            return "rectangle.on.rectangle"
        default:
            return "doc"
        }
    }
}
