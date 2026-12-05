import Foundation
import SwiftUI
import UniformTypeIdentifiers
import R2Core

/// App-wide state. Owns the configured client/engine and mirrors transfer
/// updates into SwiftUI.
@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var credentials: StoredCredentials?
    @Published private(set) var jobs: [TransferJob] = []
    @Published private(set) var rates: [UUID: Double] = [:]
    @Published private(set) var isConfigured = false
    @Published private(set) var databaseSize: Int64 = 0
    @Published var lastError: String?
    @Published var toast: String?

    private let store: any DataStore
    private var engine: TransferEngine?
    private var client: R2Client?
    private var observerID: UUID?
    private var didBootstrap = false
    private var rateMeters: [UUID: RateMeter] = [:]
    private var lastTransferred: [UUID: Int64] = [:]
    private var toastTask: Task<Void, Never>?

    nonisolated init(store: any DataStore = Persistence.makeStore()) {
        self.store = store
    }

    // MARK: - Lifecycle

    func bootstrap() async {
        guard !didBootstrap else { return }
        didBootstrap = true
        do {
            if let stored = try store.loadCredentials() {
                credentials = stored
                await configure(with: stored)
            }
        } catch {
            if !isCancellation(error) { lastError = describe(error) }
        }
        await refreshJobs()
        refreshDatabaseSize()
        await drainShareInbox()
    }

    private func configure(with stored: StoredCredentials) async {
        do {
            try stored.config.validate()
        } catch {
            isConfigured = false
            if !isCancellation(error) { lastError = describe(error) }
            return
        }

        let transport = URLSessionTransport()
        let client = R2Client(config: stored.config, transport: transport)
        let engine = TransferEngine(client: client, store: store, settings: stored.settings)

        self.client = client
        self.engine = engine
        isConfigured = true

        if let observerID {
            await engine.removeObserver(observerID)
        }
        observerID = await engine.addObserver { [weak self] job in
            Task { @MainActor in
                self?.upsert(job)
            }
        }

        _ = try? await engine.restoreAfterLaunch()
        await refreshJobs()
    }

    // MARK: - Jobs

    private func upsert(_ job: TransferJob) {
        if let index = jobs.firstIndex(where: { $0.id == job.id }) {
            jobs[index] = job
        } else {
            jobs.insert(job, at: 0)
        }
        jobs.sort { $0.updatedAt > $1.updatedAt }
        refreshRate(for: job)
    }

    /// Turns the delta in `transferredBytes` into a smoothed MB/s figure.
    private func refreshRate(for job: TransferJob) {
        let previous = lastTransferred[job.id] ?? 0
        let delta = max(0, job.transferredBytes - previous)
        lastTransferred[job.id] = job.transferredBytes

        if job.state.isTerminal {
            rateMeters.removeValue(forKey: job.id)
            rates[job.id] = 0
            return
        }

        var meter = rateMeters[job.id] ?? RateMeter(window: 3)
        meter.record(bytes: delta)
        rateMeters[job.id] = meter
        rates[job.id] = meter.bytesPerSecond()
    }

    /// Cancellation is a normal consequence of leaving a screen or pausing a
    /// transfer. Surfacing it as a failure alert is wrong, so every catch
    /// filters it out.
    private func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        if let r2Error = error as? R2Error, case .cancelled = r2Error { return true }
        return false
    }

    /// Includes the underlying domain and code so a failure can be identified
    /// without attaching a debugger.
    private func describe(_ error: Error) -> String {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain || nsError.domain == NSURLErrorDomain {
            return "\(error.localizedDescription)（\(nsError.domain) \(nsError.code)）"
        }
        return error.localizedDescription
    }

    func refreshJobs() async {
        guard let engine else {
            jobs = []
            return
        }
        jobs = (try? await engine.allJobs()) ?? []
        jobs.sort { $0.updatedAt > $1.updatedAt }
    }

    func upload(fileURL: URL, key: String, contentType: String) async {
        guard let engine else {
            lastError = "请先在设置中配置账户"
            return
        }
        do {
            _ = try await engine.enqueueUpload(
                fileURL: fileURL,
                objectKey: key,
                contentType: contentType
            )
            await refreshJobs()
        } catch {
            if !isCancellation(error) { lastError = describe(error) }
        }
    }

    func download(key: String) async {
        guard let engine else {
            lastError = "请先在设置中配置账户"
            return
        }
        let filename = (key as NSString).lastPathComponent
        let destination = Persistence.downloadsDirectory()
            .appendingPathComponent(filename.isEmpty ? "download" : filename)
        do {
            _ = try await engine.enqueueDownload(objectKey: key, destination: destination)
            await refreshJobs()
            showToast("已加入下载队列")
        } catch {
            if !isCancellation(error) { lastError = describe(error) }
        }
    }

    /// Queues several picked files at once.
    func uploadMany(fileURLs: [URL]) async {
        guard !fileURLs.isEmpty else { return }
        guard let engine else {
            lastError = "请先在设置中配置账户"
            return
        }

        var queued = 0
        for url in fileURLs {
            let contentType = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
                ?? "application/octet-stream"
            do {
                _ = try await engine.enqueueUpload(
                    fileURL: url,
                    objectKey: Persistence.uploadKey(for: url.lastPathComponent),
                    contentType: contentType
                )
                queued += 1
            } catch {
                if !isCancellation(error) { lastError = describe(error) }
            }
        }
        await refreshJobs()
        guard queued > 0 else { return }
        showToast(queued == 1 ? "已加入上传队列" : "已加入 \(queued) 个上传任务")
    }

    // MARK: - Object management

    func deleteObject(key: String) async throws {
        guard let client else { throw R2Error.notConfigured }
        try await client.deleteObject(key: key)
        showToast("已删除")
    }

    func presignedURL(for key: String, expiresIn: Int = 3600) -> URL? {
        client?.presignedGetURL(key: key, expiresIn: expiresIn)
    }

    /// Downloads a small object to a temporary file so QuickLook can render it.
    func fetchForPreview(key: String, maxBytes: Int64 = 50 * 1024 * 1024) async throws -> URL {
        guard let client else { throw R2Error.notConfigured }
        let head = try await client.headObject(key: key)
        guard head.size <= maxBytes else {
            throw R2Error.unknown("文件超过 50 MB，请先下载再查看")
        }
        let data = try await client.getObject(key: key)
        let name = (key as NSString).lastPathComponent
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("preview-\(UUID().uuidString)-\(name)")
        try data.write(to: url)
        return url
    }

    func showToast(_ message: String) {
        toast = message
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            toast = nil
        }
    }

    // MARK: - External files

    /// Handles files delivered by "Open in…", AirDrop, drag & drop, or the
    /// Files app. The security-scoped URL is only valid inside this call, so
    /// the bytes are copied into the sandbox before queueing.
    func handleIncomingFile(_ url: URL) async {
        guard url.isFileURL else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let name = url.lastPathComponent.isEmpty ? "shared" : url.lastPathComponent
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + "-" + name)
        do {
            try FileManager.default.copyItem(at: url, to: temporary)
        } catch {
            lastError = "读取分享文件失败：\(error.localizedDescription)"
            return
        }

        let contentType = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
            ?? "application/octet-stream"
        await upload(
            fileURL: temporary,
            key: Persistence.uploadKey(for: name),
            contentType: contentType
        )
    }

    /// Picks up files dropped by the Share Extension. Requires the App Group
    /// entitlement; without it the inbox is nil and this is a no-op.
    func drainShareInbox() async {
        guard isConfigured, let inbox = Persistence.shareInboxDirectory() else { return }
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: inbox,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ), !entries.isEmpty else { return }

        for file in entries {
            let name = file.lastPathComponent
            let temporary = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString + "-" + name)
            do {
                try FileManager.default.copyItem(at: file, to: temporary)
            } catch {
                continue
            }
            let contentType = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType
                ?? "application/octet-stream"
            await upload(
                fileURL: temporary,
                key: Persistence.uploadKey(for: name),
                contentType: contentType
            )
            try? FileManager.default.removeItem(at: file)
        }
    }

    func pause(_ job: TransferJob) async {
        await engine?.pause(job.id)
        await refreshJobs()
    }

    func resume(_ job: TransferJob) async {
        await engine?.resume(job.id)
        await refreshJobs()
    }

    func cancel(_ job: TransferJob) async {
        await engine?.cancel(job.id)
        await refreshJobs()
    }

    func remove(_ job: TransferJob) async {
        do {
            if let engine {
                try await engine.remove(job.id)
            }
        } catch {
            if !isCancellation(error) { lastError = describe(error) }
        }
        await refreshJobs()
    }

    func clearFinished() async {
        do {
            try store.deleteCompleted()
        } catch {
            if !isCancellation(error) { lastError = describe(error) }
        }
        await refreshJobs()
        refreshDatabaseSize()
    }

    // MARK: - Credentials

    func save(config: R2Config, settings: TransferSettings) async throws {
        try config.validate()
        let stored = StoredCredentials(config: config, settings: settings)
        try store.saveCredentials(stored)
        credentials = stored
        await configure(with: stored)
        refreshDatabaseSize()
    }

    // MARK: - Browsing

    func list(prefix: String) async throws -> ObjectListing {
        guard let client else {
            throw R2Error.notConfigured
        }
        return try await client.listObjectsV2(prefix: prefix, delimiter: "/")
    }

    // MARK: - Misc

    func clearError() {
        lastError = nil
    }

    private func refreshDatabaseSize() {
        #if canImport(SQLite3)
        if let sqlite = store as? SQLiteStore {
            databaseSize = sqlite.databaseSize()
        } else {
            databaseSize = 0
        }
        #else
        databaseSize = 0
        #endif
    }
}
