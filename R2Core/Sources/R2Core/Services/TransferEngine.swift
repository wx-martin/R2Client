import Foundation

/// Non-UI orchestrator. Owns the transfer services, serializes job lifecycle
/// changes, and pushes updates to observers. The app binds this to SwiftUI.
public actor TransferEngine {
    public typealias Observer = @Sendable (TransferJob) -> Void

    private let client: R2Client
    private let store: TransferStore
    private var settings: TransferSettings
    private var uploadService: UploadService
    private var downloadService: DownloadService

    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var observers: [UUID: Observer] = [:]

    public init(
        client: R2Client,
        store: TransferStore,
        settings: TransferSettings = .default
    ) {
        let normalized = settings.normalized
        self.client = client
        self.store = store
        self.settings = normalized
        self.uploadService = UploadService(
            client: client,
            store: store,
            configuration: .init(settings: normalized)
        )
        self.downloadService = DownloadService(
            client: client,
            store: store,
            configuration: .init(settings: normalized)
        )
    }

    // MARK: - Configuration

    public func update(settings newSettings: TransferSettings) async {
        settings = newSettings.normalized
        await uploadService.update(configuration: .init(settings: newSettings))
        await downloadService.update(configuration: .init(settings: newSettings))
    }

    public func currentSettings() -> TransferSettings { settings }

    // MARK: - Observers

    @discardableResult
    public func addObserver(_ observer: @escaping Observer) -> UUID {
        let id = UUID()
        observers[id] = observer
        return id
    }

    public func removeObserver(_ id: UUID) {
        observers.removeValue(forKey: id)
    }

    private func notify(_ job: TransferJob) {
        for observer in observers.values {
            observer(job)
        }
    }

    // MARK: - Enqueue

    @discardableResult
    public func enqueueUpload(
        fileURL: URL,
        objectKey: String,
        contentType: String
    ) throws -> TransferJob {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw R2Error.fileMissing(fileURL.path)
        }

        if var existing = try store.findResumable(kind: .upload, objectKey: objectKey),
           existing.localPath == fileURL.path {
            existing.state = .queued
            existing.errorMessage = nil
            existing.updatedAt = Date()
            try store.save(existing)
            notify(existing)
            start(existing)
            return existing
        }

        let size = SHA256.fileSize(fileURL)
        var job = TransferJob(
            kind: .upload,
            bucket: client.config.bucket,
            objectKey: objectKey,
            localPath: fileURL.path,
            contentType: contentType,
            totalBytes: size,
            state: .queued,
            displayName: (objectKey as NSString).lastPathComponent
        )
        job.partSize = settings.partSize
        try store.save(job)
        notify(job)
        start(job)
        return job
    }

    @discardableResult
    public func enqueueDownload(objectKey: String, destination: URL) throws -> TransferJob {
        if var existing = try store.findResumable(kind: .download, objectKey: objectKey),
           existing.localPath == destination.path {
            existing.state = .queued
            existing.errorMessage = nil
            existing.updatedAt = Date()
            try store.save(existing)
            notify(existing)
            start(existing)
            return existing
        }

        var job = TransferJob(
            kind: .download,
            bucket: client.config.bucket,
            objectKey: objectKey,
            localPath: destination.path,
            contentType: "application/octet-stream",
            totalBytes: 0,
            state: .queued,
            displayName: (objectKey as NSString).lastPathComponent
        )
        job.partSize = settings.downloadChunkSize
        try store.save(job)
        notify(job)
        start(job)
        return job
    }

    // MARK: - Control

    public func resume(_ id: UUID) {
        guard tasks[id] == nil,
              let stored = try? store.load(id: id),
              var job = stored,
              !job.state.isTerminal else { return }
        job.state = .queued
        job.errorMessage = nil
        job.updatedAt = Date()
        try? store.save(job)
        notify(job)
        start(job)
    }

    public func pause(_ id: UUID) {
        tasks[id]?.cancel()
        tasks[id] = nil
        guard var job = try? store.load(id: id), !job.state.isTerminal else { return }
        // Services persist progress as they go, so pausing is simply a stop.
        job.state = .paused
        job.updatedAt = Date()
        try? store.save(job)
        notify(job)
    }

    public func cancel(_ id: UUID) {
        tasks[id]?.cancel()
        tasks[id] = nil
        guard var job = try? store.load(id: id), !job.state.isTerminal else { return }
        job.state = .cancelled
        job.updatedAt = Date()
        try? store.save(job)
        notify(job)

        if job.kind == .download {
            let partial = DownloadService.partialURL(for: URL(fileURLWithPath: job.localPath))
            try? FileManager.default.removeItem(at: partial)
        }
    }

    public func remove(_ id: UUID) throws {
        tasks[id]?.cancel()
        tasks[id] = nil
        try store.delete(id: id)
    }

    public func allJobs() throws -> [TransferJob] {
        try store.allJobs()
    }

    public func runningCount() -> Int {
        tasks.count
    }

    /// Marks interrupted jobs as paused on launch. Nothing auto-restarts, so a
    /// crash loop can never spin up a transfer storm.
    @discardableResult
    public func restoreAfterLaunch() throws -> [TransferJob] {
        let jobs = try store.allJobs()
        var restored: [TransferJob] = []
        for var job in jobs where !job.state.isTerminal {
            job.state = .paused
            job.updatedAt = Date()
            try? store.save(job)
            restored.append(job)
        }
        return restored
    }

    // MARK: - Execution

    private func start(_ job: TransferJob) {
        guard tasks[job.id] == nil else { return }

        tasks[job.id] = Task { [weak self] in
            guard let self else { return }
            do {
                switch job.kind {
                case .upload:
                    try await self.runUpload(job)
                case .download:
                    try await self.runDownload(job)
                }
            } catch {
                await self.handleFailure(job.id, error: error)
            }
            await self.clearTask(job.id)
        }
    }

    private func runUpload(_ job: TransferJob) async throws {
        let progress: @Sendable (TransferJob) -> Void = { [weak self] updated in
            guard let self else { return }
            Task { await self.notify(updated) }
        }
        _ = try await uploadService.run(job, onProgress: progress)
    }

    private func runDownload(_ job: TransferJob) async throws {
        let progress: @Sendable (TransferJob) -> Void = { [weak self] updated in
            guard let self else { return }
            Task { await self.notify(updated) }
        }
        _ = try await downloadService.run(job, onProgress: progress)
    }

    private func clearTask(_ id: UUID) {
        tasks[id] = nil
    }

    private func handleFailure(_ id: UUID, error: Error) {
        guard let stored = try? store.load(id: id), var job = stored else { return }

        let normalized = UploadService.normalize(error)
        if case .cancelled = normalized {
            if job.state != .cancelled {
                job.state = .paused
                job.updatedAt = Date()
                try? store.save(job)
                notify(job)
            }
            return
        }

        job.state = .failed
        job.errorMessage = normalized.localizedDescription
        job.updatedAt = Date()
        try? store.save(job)
        notify(job)
    }
}
