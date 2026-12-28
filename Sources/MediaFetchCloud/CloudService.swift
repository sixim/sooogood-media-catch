import Combine
import Foundation
import MediaFetchCore

#if !MEDIAFETCH_STORE_PROFILE
public struct CloudJob: Codable, Identifiable, Equatable, Sendable {
    public enum Source: Codable, Equatable, Sendable {
        /// A plain URL (pasted, or sent by the browser extension).
        case direct(url: String, referer: String?)
        /// A file inside a drive mounted in the local OpenList engine.
        case openList(path: String, provider: CloudProvider?)
    }

    public enum State: String, Codable, Sendable {
        case queued, downloading, paused, completed, failed, cancelled
        public var isActive: Bool { self == .queued || self == .downloading }
    }

    public let id: UUID
    public var title: String
    public var source: Source
    public var destinationDirectory: String
    /// Set for files of one folder download; they share a manifest at `batchRoot`.
    public var batchID: UUID?
    public var batchRoot: String?
    public var state: State
    public var received: Int64
    public var total: Int64?
    public var bytesPerSecond: Double
    public var connections: Int
    /// Set while the server throttles this download (429/503) and it waits.
    public var waitingUntil: Date? = nil
    public var filePath: String?
    public var manifestPath: String?
    public var sha256: String?
    public var error: String?
    public let createdAt: Date
    public var completedAt: Date?

    public var fraction: Double {
        if state == .completed { return 1 }
        guard let total, total > 0 else { return 0 }
        return min(1, Double(received) / Double(total))
    }

    public var provider: CloudProvider? {
        if case .openList(_, let provider) = source { return provider }
        if case .direct(let url, _) = source, let url = URL(string: url) { return CloudShareLink.parse(url)?.provider }
        return nil
    }
}

public enum CloudShareOutcome: Equatable, Sendable {
    /// Downloaded straight from the provider (Dropbox).
    case queued([CloudJob])
    /// Mounted in the engine; browse this path to pick files.
    case mounted(path: String)
    /// The engine cannot open this provider's shares: save the share into the
    /// user's own drive on the provider's page, then browse the account.
    case saveToOwnDrive(provider: CloudProvider, url: URL, accessCode: String?, accountPath: String?)
}

/// UI-facing façade for cloud-drive and plain HTTP downloads: queue,
/// multi-connection downloads, pause/resume across launches, SHA-256
/// manifests, and the private OpenList engine for drive accounts and shares.
/// Never deletes downloaded files.
@MainActor
public final class CloudService: ObservableObject {
    public enum EngineStatus: Equatable {
        case idle, starting, running, unavailable(String)
    }

    @Published public private(set) var engineStatus: EngineStatus = .idle
    @Published public private(set) var jobs: [CloudJob]
    @Published public private(set) var storages: [OpenListStorage] = []
    @Published public private(set) var drivers: [OpenListDriver] = []
    @Published public var errorMessage: String?

    public var defaultDirectory: URL
    public var maxConcurrentJobs: Int { didSet { pump() } }
    public var connectionsPerJob: Int
    /// 0 = unlimited, per job.
    public var maxBytesPerSecond: Int64

    private let engineFactory: () -> OpenListEngine?
    private let historyURL: URL
    private let sessionConfiguration: URLSessionConfiguration
    private var engine: OpenListEngine?
    private var client: OpenListClient?
    private var startTask: Task<OpenListClient, Error>?
    private var running: [UUID: SegmentedDownload] = [:]
    /// Cookies/headers from the browser extension; held in memory only.
    private var transientHeaders: [UUID: [String: String]] = [:]
    private var saveScheduled = false
    private var lastProgressSave = Date.distantPast

    public nonisolated static let maxConcurrentKey = "MediaFetch.cloud.maxConcurrent"
    public nonisolated static let connectionsKey = "MediaFetch.cloud.connections"
    public nonisolated static let speedLimitKey = "MediaFetch.cloud.speedLimitKBps"

    public nonisolated static var historyURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MediaFetch", isDirectory: true)
            .appendingPathComponent("cloud-history.json")
    }

    public init(defaultDirectory: URL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0],
                historyURL: URL = CloudService.historyURL,
                sessionConfiguration: URLSessionConfiguration = .default,
                client: OpenListClient? = nil,
                engineFactory: (() -> OpenListEngine?)? = nil) {
        self.defaultDirectory = defaultDirectory
        self.historyURL = historyURL
        self.sessionConfiguration = sessionConfiguration
        self.client = client
        let defaults = UserDefaults.standard
        maxConcurrentJobs = defaults.object(forKey: Self.maxConcurrentKey) as? Int ?? 3
        connectionsPerJob = defaults.object(forKey: Self.connectionsKey) as? Int ?? 8
        maxBytesPerSecond = Int64(defaults.integer(forKey: Self.speedLimitKey)) * 1024
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        jobs = TolerantJSONList.load(CloudJob.self, from: historyURL, decoder: decoder).map { job in
            var job = job
            // Interrupted by quit: the partial file is still there; resume on demand.
            if job.state == .downloading || job.state == .queued { job.state = .paused }
            job.bytesPerSecond = 0
            return job
        }
        self.engineFactory = engineFactory ?? {
            OpenListEngine.findExecutable().map { OpenListEngine(configuration: .init(executable: $0)) }
        }
        if client != nil { engineStatus = .running }
    }

    public var engineInstalled: Bool { client != nil || OpenListEngine.findExecutable() != nil }
    public var activeCount: Int { jobs.filter { $0.state.isActive }.count }

    // MARK: Engine

    @discardableResult
    public func ensureEngine() async throws -> OpenListClient {
        if let client { return client }
        if let startTask { return try await startTask.value }
        guard let engine = engineFactory() else {
            engineStatus = .unavailable(OpenListError.engineMissing.localizedDescription)
            throw OpenListError.engineMissing
        }
        self.engine = engine
        engineStatus = .starting
        let task = Task { try await engine.start() }
        startTask = task
        defer { startTask = nil }
        do {
            let client = try await task.value
            self.client = client
            engineStatus = .running
            await refreshStorages()
            return client
        } catch {
            engineStatus = .unavailable(error.localizedDescription)
            throw error
        }
    }

    public func stopEngine() {
        for download in running.values { download.pause() }
        engine?.stop()
        engine = nil
        client = nil
        if engineStatus != .idle { engineStatus = .idle }
    }

    public func refreshStorages() async {
        guard let client else { return }
        do {
            storages = try await client.storages()
            if drivers.isEmpty { drivers = try await client.drivers() }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func driver(named name: String) -> OpenListDriver? { drivers.first { $0.name == name } }

    /// The first account driver of `provider` that the running engine has.
    public func accountDriver(for provider: CloudProvider) -> OpenListDriver? {
        provider.accountDrivers.lazy.compactMap { self.driver(named: $0) }.first
    }

    public func addAccount(provider: CloudProvider, driver: String, values: [String: String]) async throws {
        let client = try await ensureEngine()
        guard let definition = self.driver(named: driver) else { throw OpenListError.unsupported(driver) }
        var addition: [String: JSONValue] = [:]
        let locked = OpenListClient.lockedValues(forDriver: driver)
        for field in definition.fields {
            let value = (locked[field.name] ?? values[field.name] ?? field.defaultValue).trimmingCharacters(in: .whitespacesAndNewlines)
            if value.isEmpty { continue }
            switch field.type {
            case "bool": addition[field.name] = .bool(value == "true")
            case "number": addition[field.name] = Double(value).map(JSONValue.number) ?? .string(value)
            default: addition[field.name] = .string(value)
            }
        }
        let missing = definition.fields.filter { $0.required && addition[$0.name] == nil }.map(\.name)
        guard missing.isEmpty else { throw OpenListError.missingFields(missing) }
        let mount = uniqueMountPath("/" + provider.displayName)
        try await client.createStorage(driver: driver, mountPath: mount, addition: addition, remark: "Sooogood")
        await refreshStorages()
    }

    public func removeAccount(_ storage: OpenListStorage) async throws {
        let client = try await ensureEngine()
        try await client.deleteStorage(id: storage.id)
        await refreshStorages()
    }

    private func uniqueMountPath(_ base: String) -> String {
        var candidate = base
        var index = 2
        while storages.contains(where: { $0.mountPath == candidate }) {
            candidate = "\(base) \(index)"
            index += 1
        }
        return candidate
    }

    // MARK: Browsing

    public func list(_ path: String, refresh: Bool = false) async throws -> [OpenListEntry] {
        try await ensureEngine().list(path, refresh: refresh)
    }

    // MARK: Adding

    @discardableResult
    public func addDirect(_ url: URL, referer: String? = nil, headers: [String: String] = [:],
                          fileName: String? = nil, directory: URL? = nil) -> CloudJob {
        var job = makeJob(title: fileName ?? (url.lastPathComponent.isEmpty ? url.host ?? "download" : url.lastPathComponent),
                          source: .direct(url: url.absoluteString, referer: referer), directory: directory ?? defaultDirectory)
        if let fileName { job.title = fileName }
        var allHeaders = headers
        if let referer, !referer.isEmpty { allHeaders["Referer"] = referer }
        if !allHeaders.isEmpty { transientHeaders[job.id] = allHeaders }
        jobs.insert(job, at: 0)
        persist()
        pump()
        return job
    }

    /// Dropbox shares download directly; every other share is mounted in the
    /// engine (read with the signed-in account of that drive, if any).
    public func addShare(_ share: CloudShareLink, directory: URL? = nil) async throws -> CloudShareOutcome {
        if let direct = share.directDownloadURL {
            return .queued([addDirect(direct, directory: directory)])
        }
        if share.provider.savesShareToOwnDrive {
            if engineStatus == .running { await refreshStorages() }
            let account = storages.first { $0.provider == share.provider && !$0.isShareMount && $0.isWorking }
            return .saveToOwnDrive(provider: share.provider, url: share.url, accessCode: share.accessCode, accountPath: account?.mountPath)
        }
        let client = try await ensureEngine()
        if let existing = storages.first(where: { $0.isShareMount && $0.remark == share.url.absoluteString }) {
            return .mounted(path: existing.mountPath)
        }
        guard let driver = share.provider.shareDrivers.lazy.compactMap({ self.driver(named: $0) }).first else {
            throw OpenListError.unsupported(String(localized: "\(share.provider.displayName) 分享链接"))
        }
        let (addition, missing) = OpenListClient.shareAddition(for: share, driver: driver, accounts: storages)
        guard missing.isEmpty else {
            // Share drivers read with the viewer's own session (cookie/token).
            throw OpenListError.missingFields([String(localized: "先在「网盘」页登录\(share.provider.displayName)账号")])
        }
        let mount = uniqueMountPath(OpenListClient.shareRoot + "/" + share.provider.displayName + " " + String(share.shareID.prefix(10)))
        try await client.createStorage(driver: driver.name, mountPath: mount, addition: addition, remark: share.url.absoluteString)
        await refreshStorages()
        return .mounted(path: mount)
    }

    /// Queues files or whole folders from the engine, keeping the folder
    /// structure below `directory`.
    @discardableResult
    public func download(_ entries: [OpenListEntry], directory: URL? = nil) async throws -> [CloudJob] {
        let client = try await ensureEngine()
        let base = directory ?? defaultDirectory
        var added: [CloudJob] = []
        for entry in entries {
            let provider = storages.first { entry.path.hasPrefix($0.mountPath) }?.provider
            if entry.isDirectory {
                let batch = UUID()
                let root = base.appendingPathComponent(SegmentedDownload.sanitized(entry.name), isDirectory: true)
                for (file, relative) in try await client.walk(entry.path) {
                    let folder = (relative as NSString).deletingLastPathComponent
                    let target = folder.isEmpty ? root : root.appendingPathComponent(folder, isDirectory: true)
                    var job = makeJob(title: file.name, source: .openList(path: file.path, provider: provider), directory: target)
                    job.total = file.size > 0 ? file.size : nil
                    job.batchID = batch
                    job.batchRoot = root.path
                    added.append(job)
                }
            } else {
                var job = makeJob(title: entry.name, source: .openList(path: entry.path, provider: provider), directory: base)
                job.total = entry.size > 0 ? entry.size : nil
                added.append(job)
            }
        }
        jobs.insert(contentsOf: added, at: 0)
        persist()
        pump()
        return added
    }

    /// Hands a magnet or link to a drive's own offline downloader (115,
    /// PikPak, Thunder…): the drive fetches it on its servers.
    public func sendToCloudOffline(_ links: [String], storagePath: String, tool: String) async throws {
        try await ensureEngine().addOfflineDownload(urls: links, to: storagePath, tool: tool)
    }

    public func offlineTools() async -> [String] {
        (try? await ensureEngine().offlineDownloadTools()) ?? []
    }

    private func makeJob(title: String, source: CloudJob.Source, directory: URL) -> CloudJob {
        CloudJob(id: UUID(), title: title, source: source, destinationDirectory: directory.path, batchID: nil, batchRoot: nil,
                 state: .queued, received: 0, total: nil, bytesPerSecond: 0, connections: 0, filePath: nil, manifestPath: nil,
                 sha256: nil, error: nil, createdAt: Date(), completedAt: nil)
    }

    // MARK: Control

    public func pause(_ id: UUID) {
        if let download = running[id] { download.pause() }
        update(id) { if $0.state.isActive { $0.state = .paused; $0.bytesPerSecond = 0 } }
        persist()
        pump()
    }

    public func resume(_ id: UUID) {
        update(id) { if [.paused, .failed, .cancelled].contains($0.state) { $0.state = .queued; $0.error = nil } }
        persist()
        pump()
    }

    /// Stops the transfer; the partial file is kept, nothing is deleted.
    public func cancel(_ id: UUID) {
        if let download = running[id] { download.cancel() }
        update(id) { if $0.state != .completed { $0.state = .cancelled; $0.bytesPerSecond = 0 } }
        persist()
        pump()
    }

    public func pauseAll() { jobs.filter(\.state.isActive).forEach { pause($0.id) } }
    public func resumeAll() { jobs.filter { $0.state == .paused }.forEach { resume($0.id) } }

    /// Removes finished entries from the list. Files on disk are untouched.
    public func clearFinished() {
        jobs.removeAll { $0.state == .completed || $0.state == .cancelled }
        persist()
    }

    // MARK: Queue

    func pump() {
        let busy = jobs.filter { $0.state == .downloading }.count
        guard busy < maxConcurrentJobs else { return }
        // Oldest first, so a folder downloads in order.
        let next = jobs.filter { $0.state == .queued && running[$0.id] == nil }.sorted { $0.createdAt < $1.createdAt }
        for job in next.prefix(maxConcurrentJobs - busy) { start(job) }
    }

    private func start(_ job: CloudJob) {
        update(job.id) { $0.state = .downloading; $0.error = nil }
        let id = job.id
        Task { [weak self] in
            guard let self else { return }
            do {
                let (request, refresher) = try await self.makeRequest(for: job)
                let download = SegmentedDownload(request: request, configuration: self.sessionConfiguration, refreshLink: refresher)
                guard self.jobs.first(where: { $0.id == id })?.state == .downloading else { return }
                self.running[id] = download
                let file = try await download.start { progress in
                    Task { @MainActor [weak self] in self?.apply(progress, to: id) }
                }
                self.running[id] = nil
                await self.finish(id, file: file)
            } catch {
                self.running[id] = nil
                self.fail(id, error)
            }
            self.pump()
        }
    }

    private func makeRequest(for job: CloudJob) async throws -> (HTTPDownloadRequest, SegmentedDownload.LinkRefresher?) {
        let directory = URL(fileURLWithPath: job.destinationDirectory, isDirectory: true)
        switch job.source {
        case .direct(let text, _):
            guard let url = URL(string: text) else { throw HTTPDownloadError.httpStatus(400) }
            let host = url.host?.lowercased() ?? ""
            return (HTTPDownloadRequest(url: url, headers: transientHeaders[job.id] ?? [:], destinationDirectory: directory,
                                        suggestedName: job.title, connections: Self.connections(for: host, preferred: connectionsPerJob),
                                        maxBytesPerSecond: maxBytesPerSecond), nil)
        case .openList(let path, let provider):
            let client = try await ensureEngine()
            let link = try await client.downloadLink(for: path)
            let connections = provider.map { Self.connections(for: $0, preferred: connectionsPerJob) } ?? connectionsPerJob
            let refresher: SegmentedDownload.LinkRefresher = {
                let fresh = try await client.downloadLink(for: path)
                return (fresh.url, fresh.headers)
            }
            return (HTTPDownloadRequest(url: link.url, headers: link.headers, destinationDirectory: directory,
                                        suggestedName: job.title, connections: connections,
                                        maxBytesPerSecond: maxBytesPerSecond), refresher)
        }
    }

    /// Conservative per-provider limits: drives that police parallel
    /// connections (Baidu, Quark) get few, so accounts are not flagged.
    nonisolated static func connections(for provider: CloudProvider, preferred: Int) -> Int {
        switch provider {
        case .baidu, .terabox: return min(preferred, 2)
        case .quark, .uc, .aliyun, .lanzou: return min(preferred, 4)
        default: return preferred
        }
    }

    nonisolated static func connections(for host: String, preferred: Int) -> Int {
        if host.contains("baidupcs") || host.contains("baidu.com") { return min(preferred, 2) }
        if host.contains("quark") || host.contains("uc.cn") { return min(preferred, 4) }
        return preferred
    }

    private func apply(_ progress: HTTPDownloadProgress, to id: UUID) {
        update(id) { job in
            guard job.state == .downloading else { return }
            job.received = progress.received
            if let total = progress.total { job.total = total }
            job.bytesPerSecond = progress.bytesPerSecond
            job.connections = progress.connections
            job.waitingUntil = progress.waitingUntil
        }
        if Date().timeIntervalSince(lastProgressSave) > 5 {
            lastProgressSave = Date()
            persist()
        }
    }

    private func fail(_ id: UUID, _ error: Error) {
        update(id) { job in
            job.bytesPerSecond = 0
            job.waitingUntil = nil
            switch error as? HTTPDownloadError {
            case .paused?: if job.state == .downloading { job.state = .paused }
            case .cancelled?: if job.state == .downloading { job.state = .cancelled }
            default:
                if job.state == .downloading || job.state == .queued {
                    job.state = .failed
                    job.error = error.localizedDescription
                }
            }
        }
        persist()
    }

    private func finish(_ id: UUID, file: URL) async {
        guard let job = jobs.first(where: { $0.id == id }) else { return }
        let manifestResult = await Task.detached(priority: .utility) {
            Result { try CloudManifestWriter.record(file: file, job: job) }
        }.value
        update(id) { job in
            job.state = .completed
            job.completedAt = Date()
            job.filePath = file.path
            job.bytesPerSecond = 0
            job.connections = 0
            if let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) {
                job.received = size
                job.total = size
            }
            switch manifestResult {
            case .success(let result):
                job.sha256 = result.sha256
                job.manifestPath = result.manifest.path
            case .failure(let error):
                job.error = String(localized: "清单写入失败：\(error.localizedDescription)")
            }
        }
        transientHeaders[id] = nil
        persist()
    }

    private func update(_ id: UUID, _ change: (inout CloudJob) -> Void) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        var job = jobs[index]
        change(&job)
        if job != jobs[index] { jobs[index] = job }
    }

    private func persist() {
        guard !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.saveScheduled = false
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                encoder.outputFormatting = [.sortedKeys]
                let snapshot = Array(self.jobs.prefix(2000))
                let url = self.historyURL
                DispatchQueue.global(qos: .utility).async {
                    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if let data = try? encoder.encode(snapshot) { try? data.write(to: url, options: .atomic) }
                }
            }
        }
    }

    /// For tests: waits until no job is queued or downloading.
    func waitUntilIdle(timeout: TimeInterval = 20) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline && jobs.contains(where: { $0.state.isActive }) {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}

/// Provenance for cloud downloads: `<file>.cloud-manifest.json` beside a
/// single file, or one `cloud-manifest.json` in a downloaded folder.
enum CloudManifestWriter {
    struct Manifest: Codable {
        struct File: Codable { var relativePath: String; var byteSize: Int64; var sha256: String; var source: String; var completedAt: Date }
        var schemaVersion = 1
        var kind = "cloud"
        var name: String
        var provider: String?
        var mediaFetch: String
        var files: [File]
    }

    private static let lock = NSLock()

    static func record(file: URL, job: CloudJob) throws -> (sha256: String, manifest: URL) {
        let hash = try ManifestWriter.sha256(file)
        let size = (try file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        let source: String
        switch job.source {
        case .direct(let url, _): source = Self.redacted(url)
        case .openList(let path, _): source = path
        }
        let manifestURL: URL
        let relative: String
        let name: String
        if let root = job.batchRoot {
            let rootURL = URL(fileURLWithPath: root, isDirectory: true)
            manifestURL = rootURL.appendingPathComponent("cloud-manifest.json")
            relative = String(file.standardizedFileURL.path.dropFirst(rootURL.standardizedFileURL.path.count + 1))
            name = rootURL.lastPathComponent
        } else {
            manifestURL = file.deletingLastPathComponent().appendingPathComponent(file.lastPathComponent + ".cloud-manifest.json")
            relative = file.lastPathComponent
            name = file.lastPathComponent
        }
        let entry = Manifest.File(relativePath: relative, byteSize: size, sha256: hash, source: source, completedAt: Date())
        try lock.withLock {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            var manifest = (try? Data(contentsOf: manifestURL)).flatMap { try? decoder.decode(Manifest.self, from: $0) }
                ?? Manifest(name: name, provider: job.provider?.rawValue, mediaFetch: MediaFetchRelease.version, files: [])
            manifest.files.removeAll { $0.relativePath == relative }
            manifest.files.append(entry)
            manifest.files.sort { $0.relativePath < $1.relativePath }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(manifest).write(to: manifestURL, options: .atomic)
        }
        return (hash, manifestURL)
    }

    /// Signed links carry tokens in the query; the manifest keeps only where the file came from.
    static func redacted(_ url: String) -> String {
        guard var components = URLComponents(string: url) else { return url }
        components.query = nil
        components.user = nil
        components.password = nil
        return components.string ?? url
    }
}
#endif
