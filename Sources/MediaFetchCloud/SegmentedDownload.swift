import Foundation
import MediaFetchCore

#if !MEDIAFETCH_STORE_PROFILE
public struct HTTPDownloadRequest: Sendable, Equatable {
    public var url: URL
    /// Sent with every request (User-Agent, Referer, Cookie…). Never persisted.
    public var headers: [String: String]
    public var destinationDirectory: URL
    /// Used when the server names no file.
    public var suggestedName: String?
    public var connections: Int
    /// 0 = unlimited.
    public var maxBytesPerSecond: Int64
    /// The caller knows the real name (a drive file): use it over whatever
    /// the server's URL or headers say.
    public var nameIsKnown = false

    public init(url: URL, headers: [String: String] = [:], destinationDirectory: URL, suggestedName: String? = nil,
                connections: Int = 8, maxBytesPerSecond: Int64 = 0) {
        self.url = url
        self.headers = headers
        self.destinationDirectory = destinationDirectory
        self.suggestedName = suggestedName
        self.connections = max(1, min(connections, 32))
        self.maxBytesPerSecond = max(0, maxBytesPerSecond)
    }
}

public struct HTTPDownloadProgress: Sendable, Equatable {
    public var received: Int64
    public var total: Int64?
    public var bytesPerSecond: Double
    public var connections: Int
    /// Set while the server is throttling (429/503) and every connection waits.
    public var waitingUntil: Date? = nil
    /// Bytes from the start of the file that are already on disk without a
    /// gap: what a player can read while the rest still downloads.
    public var contiguous: Int64 = 0
    /// The growing partial file, once its name is known.
    public var partFile: URL? = nil

    public var fraction: Double { total.map { $0 > 0 ? min(1, Double(received) / Double($0)) : 0 } ?? 0 }
    public var etaSeconds: Double? {
        guard let total, bytesPerSecond > 1 else { return nil }
        return Double(max(0, total - received)) / bytesPerSecond
    }
}

public enum HTTPDownloadError: LocalizedError, Equatable {
    case httpStatus(Int)
    /// The signed link expired (403/410); the caller can fetch a fresh one.
    case linkExpired
    case changedOnServer
    case notEnoughSpace(needed: Int64, available: Int64)
    case incomplete(expected: Int64, actual: Int64)
    case cancelled
    case paused
    case transport(String)
    /// The server kept answering 429/503 for longer than the download waits.
    case throttled(Int)

    public var errorDescription: String? {
        switch self {
        case .httpStatus(let code): return String(localized: "服务器返回 HTTP \(code)")
        case .linkExpired: return String(localized: "下载链接已过期，需要重新获取")
        case .changedOnServer: return String(localized: "服务器上的文件已变化，已从头重新下载")
        case .notEnoughSpace(let needed, let available):
            return String(localized: "磁盘空间不足：需要 \(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file))，可用 \(ByteCountFormatter.string(fromByteCount: available, countStyle: .file))")
        case .incomplete(let expected, let actual):
            return String(localized: "文件不完整：应为 \(expected) 字节，实际 \(actual) 字节")
        case .cancelled: return String(localized: "已取消")
        case .paused: return String(localized: "已暂停")
        case .transport(let message): return message
        case .throttled(let code):
            return String(localized: "服务器持续限流（HTTP \(code)），等待 15 分钟仍未恢复。已下载的部分都保留着，稍后点「继续」会从断点接着下。")
        }
    }
}

/// What a resumed download needs to continue where it stopped. Stored next to
/// the partial file; holds no headers or cookies.
struct SegmentedDownloadState: Codable, Equatable {
    struct Segment: Codable, Equatable {
        var start: Int64
        var end: Int64
        var received: Int64
        var isDone: Bool { start + received > end }
        var nextByte: Int64 { start + received }
    }

    var sourceURL: String
    var fileName: String
    var total: Int64?
    var acceptsRanges: Bool
    var validator: String?
    var segments: [Segment]

    /// Bytes at the start of the file that have arrived without a gap.
    var contiguousBytes: Int64 {
        var bytes: Int64 = 0
        for segment in segments.sorted(by: { $0.start < $1.start }) {
            guard segment.start == bytes else { break }
            bytes += min(segment.received, segment.end - segment.start + 1)
            if !segment.isDone { break }
        }
        return bytes
    }

    /// One segment per connection. The first one runs from byte 0 straight
    /// through, so a player can start on the file early. When a connection
    /// finishes, it takes over the back half of the largest segment still
    /// running (see `claimWork`), so a slow connection holds nobody up and the
    /// server sees few requests (many short ones get 429 from mirrors that
    /// limit requests per second).
    static func plan(total: Int64, connections: Int, minimumSegment: Int64 = 1 << 20) -> [Segment] {
        let count = Int(max(1, min(Int64(connections), total / minimumSegment)))
        let size = total / Int64(count)
        return (0..<count).map { index in
            let start = Int64(index) * size
            let end = index == count - 1 ? total - 1 : start + size - 1
            return Segment(start: start, end: end, received: 0)
        }
    }
}

/// Multi-connection HTTP download with resume, retries, link refresh and an
/// optional speed limit. Writes `<name>.sooogood-part` and renames it only
/// when every byte arrived; never overwrites an existing file.
public final class SegmentedDownload: @unchecked Sendable {
    public typealias LinkRefresher = @Sendable () async throws -> (url: URL, headers: [String: String])

    public static let partExtension = "sooogood-part"
    static let maxAttemptsPerSegment = 6
    /// How long a download keeps waiting out a throttling server before it fails.
    var maxThrottleWait: TimeInterval = 15 * 60
    /// Shared by every download of the process; tests use their own.
    var throttle = HostThrottle.shared
    private var host: String { lock.withLock { request.url.host ?? "" } }

    private var request: HTTPDownloadRequest
    private let configuration: URLSessionConfiguration
    private let refreshLink: LinkRefresher?
    private let lock = NSLock()
    private var state: SegmentedDownloadState?
    private var session: URLSession?
    private var stopReason: HTTPDownloadError?
    private var work: Task<URL, Error>?
    private var limiter: RateLimiter?
    private var pendingSegments: [Int] = []
    private var claimedSegments: Set<Int> = []
    /// Retry pacing; tests shorten it.
    var backoffUnit: TimeInterval = 1

    public init(request: HTTPDownloadRequest, configuration: URLSessionConfiguration = .default,
                refreshLink: LinkRefresher? = nil) {
        self.request = request
        self.configuration = configuration
        self.refreshLink = refreshLink
    }

    /// Stops and keeps the partial file for a later `start()`.
    public func pause() { stop(.paused) }
    /// Stops; the partial file stays so nothing downloaded is thrown away.
    public func cancel() { stop(.cancelled) }

    private func stop(_ reason: HTTPDownloadError) {
        let (session, work): (URLSession?, Task<URL, Error>?) = lock.withLock {
            stopReason = reason
            return (self.session, self.work)
        }
        // Cancel the tasks but keep the session valid: a segment loop that is
        // between attempts must not create a task on an invalidated session.
        // Cancelling the work also wakes segments that wait before a retry.
        work?.cancel()
        session?.getAllTasks { tasks in tasks.forEach { $0.cancel() } }
    }

    private var stopped: HTTPDownloadError? { lock.withLock { stopReason } }

    // MARK: Run

    /// Downloads and returns the final file. Throws `.paused`/`.cancelled` when stopped.
    public func start(progress: @escaping @Sendable (HTTPDownloadProgress) -> Void = { _ in }) async throws -> URL {
        lock.withLock { stopReason = nil }
        limiter = request.maxBytesPerSecond > 0 ? RateLimiter(bytesPerSecond: request.maxBytesPerSecond) : nil
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration, delegate: nil, delegateQueue: queue)
        lock.withLock { self.session = session }
        defer { session.finishTasksAndInvalidate() }

        let work = Task { () throws -> URL in
            var restartedAfterChange = false
            while true {
                do {
                    return try await self.run(session: session, progress: progress)
                } catch HTTPDownloadError.changedOnServer where !restartedAfterChange {
                    restartedAfterChange = true
                    self.discardPartial()
                }
            }
        }
        lock.withLock { self.work = work }
        if stopped != nil { work.cancel() }
        do {
            return try await work.value
        } catch {
            if let stopped { throw stopped }
            if error is CancellationError { throw HTTPDownloadError.cancelled }
            throw error
        }
    }

    private func run(session: URLSession, progress: @escaping @Sendable (HTTPDownloadProgress) -> Void) async throws -> URL {
        try FileManager.default.createDirectory(at: request.destinationDirectory, withIntermediateDirectories: true)
        var state = try await prepareState(session: session)
        let partURL = partFile(for: state.fileName)
        if !FileManager.default.fileExists(atPath: partURL.path) {
            for index in state.segments.indices { state.segments[index].received = 0 }
            FileManager.default.createFile(atPath: partURL.path, contents: nil)
        }
        if let total = state.total {
            let remaining = total - state.segments.reduce(0) { $0 + $1.received }
            if let available = Self.availableBytes(at: request.destinationDirectory), available < remaining + (64 << 20) {
                throw HTTPDownloadError.notEnoughSpace(needed: remaining, available: available)
            }
        }
        lock.withLock { self.state = state }
        try saveState()

        let meter = ThroughputMeter()
        let reporter = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 400_000_000)
                guard let self, let snapshot = self.lock.withLock({ self.state }) else { continue }
                let received = snapshot.segments.reduce(0) { $0 + $1.received }
                let active = snapshot.segments.filter { !$0.isDone }.count
                let waiting = self.throttle.waitingUntil(self.host)
                progress(HTTPDownloadProgress(received: received, total: snapshot.total,
                                              bytesPerSecond: meter.record(received),
                                              connections: waiting == nil ? max(1, min(active, self.request.connections)) : 0,
                                              waitingUntil: waiting, contiguous: snapshot.contiguousBytes, partFile: partURL))
                try? self.saveState()
            }
        }
        defer {
            reporter.cancel()
            // Paused, failed or finished: the bytes that arrived are on record.
            try? saveState()
        }

        // `connections` workers take the pending segments front to back, then
        // split the largest running one.
        let pending = state.segments.indices.filter { !state.segments[$0].isDone || state.total == nil }
        lock.withLock {
            self.pendingSegments = pending
            self.claimedSegments = []
        }
        let workers = max(1, request.connections)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<workers {
                group.addTask {
                    while let index = self.claimWork() {
                        try await self.runSegment(index, session: session, partURL: partURL)
                        self.lock.withLock { _ = self.claimedSegments.remove(index) }
                    }
                }
            }
            try await group.waitForAll()
        }
        if let stopped { throw stopped }

        guard let finished = lock.withLock({ self.state }) else { throw HTTPDownloadError.cancelled }
        let size = (try? partURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        if let total = finished.total, size != total { throw HTTPDownloadError.incomplete(expected: total, actual: size) }
        let final = Self.availableName(finished.fileName, in: request.destinationDirectory)
        try FileManager.default.moveItem(at: partURL, to: final)
        // Finished: forget the state first, or the deferred save writes the
        // resume file back next to the finished download.
        lock.withLock { self.state = nil }
        reporter.cancel()
        try? FileManager.default.removeItem(at: stateFile(for: finished.fileName))
        let received = finished.total ?? size
        progress(HTTPDownloadProgress(received: received, total: received, bytesPerSecond: 0, connections: 0))
        return final
    }

    // MARK: Probe & resume

    private func prepareState(session: URLSession) async throws -> SegmentedDownloadState {
        let probe = try await probe(session: session)
        let named = request.nameIsKnown ? request.suggestedName ?? probe.fileName : probe.fileName ?? request.suggestedName
        let fileName = Self.sanitized(named ?? request.url.lastPathComponent)
        if let saved = loadState(for: fileName), saved.sourceURL == request.url.absoluteString || saved.fileName == fileName,
           saved.total == probe.total, saved.acceptsRanges, probe.acceptsRanges,
           saved.validator == nil || probe.validator == nil || saved.validator == probe.validator {
            return saved
        }
        discardPartial(named: fileName)
        let segments: [SegmentedDownloadState.Segment]
        if let total = probe.total, probe.acceptsRanges, total > 0 {
            segments = SegmentedDownloadState.plan(total: total, connections: request.connections)
        } else {
            // One stream; with a known length it is done when every byte arrived.
            segments = [.init(start: 0, end: (probe.total ?? Int64.max) - 1, received: 0)]
        }
        return SegmentedDownloadState(sourceURL: request.url.absoluteString, fileName: fileName, total: probe.total,
                                      acceptsRanges: probe.acceptsRanges && probe.total != nil, validator: probe.validator,
                                      segments: segments)
    }

    struct Probe { var total: Int64?; var acceptsRanges: Bool; var validator: String?; var fileName: String? }

    private func probe(session: URLSession) async throws -> Probe {
        var attempt = 0
        var throttledSince: Date?
        while true {
            var urlRequest = makeRequest()
            urlRequest.setValue("bytes=0-0", forHTTPHeaderField: "Range")
            do {
                try await throttle.acquire(host)
                let response: URLResponse
                do {
                    let (bytes, received) = try await session.bytes(for: urlRequest)
                    bytes.task.cancel()
                    response = received
                } catch {
                    throttle.release(host)
                    throw error
                }
                guard let http = response as? HTTPURLResponse else {
                    throttle.release(host)
                    throw HTTPDownloadError.transport(String(localized: "不是 HTTP 响应"))
                }
                if http.statusCode == 429 || http.statusCode == 503 {
                    throttle.throttled(host, retryAfter: Self.retryAfter(http), unit: backoffUnit)
                    throttle.release(host)
                    let since = throttledSince ?? Date()
                    throttledSince = since
                    if Date().timeIntervalSince(since) > maxThrottleWait { throw HTTPDownloadError.throttled(http.statusCode) }
                    continue
                }
                throttle.release(host)
                attempt += 1
                switch http.statusCode {
                case 206:
                    let total = (http.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last).flatMap { Int64($0) }
                    return Probe(total: total, acceptsRanges: total != nil, validator: Self.validator(http), fileName: Self.fileName(from: http))
                case 200:
                    let length = http.expectedContentLength
                    return Probe(total: length > 0 ? length : nil, acceptsRanges: false, validator: Self.validator(http), fileName: Self.fileName(from: http))
                case 403, 410:
                    if attempt >= 3 { throw HTTPDownloadError.linkExpired }
                    try await refresh()
                case 500...599:
                    if attempt >= 3 { throw HTTPDownloadError.httpStatus(http.statusCode) }
                    try await Task.sleep(nanoseconds: UInt64(backoffUnit * Double(1 << attempt) * 1_000_000_000))
                default:
                    throw HTTPDownloadError.httpStatus(http.statusCode)
                }
            } catch let error as HTTPDownloadError {
                throw error
            } catch {
                if let stopped { throw stopped }
                if error is CancellationError { throw HTTPDownloadError.cancelled }
                attempt += 1
                if attempt >= 3 { throw HTTPDownloadError.transport(error.localizedDescription) }
                try await Task.sleep(nanoseconds: UInt64(backoffUnit * Double(1 << attempt) * 1_000_000_000))
            }
        }
    }

    /// `Retry-After` in seconds or as an HTTP date.
    static func retryAfter(_ response: HTTPURLResponse) -> TimeInterval? {
        guard let value = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces) else { return nil }
        if let seconds = TimeInterval(value) { return max(0, seconds) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value).map { max(0, $0.timeIntervalSinceNow) }
    }

    private func refresh() async throws {
        guard let refreshLink else { throw HTTPDownloadError.linkExpired }
        let fresh = try await refreshLink()
        lock.withLock {
            request.url = fresh.url
            request.headers.merge(fresh.headers) { $1 }
        }
    }

    // MARK: Segments

    private func runSegment(_ index: Int, session: URLSession, partURL: URL) async throws {
        var failures = 0
        var throttledSince: Date?
        while true {
            if let stopped { throw stopped }
            guard let snapshot = lock.withLock({ self.state }) else { return }
            let segment = snapshot.segments[index]
            if Task.isCancelled { throw HTTPDownloadError.cancelled }
            if snapshot.total != nil && segment.isDone { return }
            var urlRequest = makeRequest()
            if snapshot.acceptsRanges {
                urlRequest.setValue("bytes=\(segment.nextByte)-\(segment.end)", forHTTPHeaderField: "Range")
                if let validator = snapshot.validator { urlRequest.setValue(validator, forHTTPHeaderField: "If-Range") }
            } else {
                lock.withLock { self.state?.segments[index].received = 0 }
            }
            let ranged = snapshot.acceptsRanges
            let writer = try SegmentWriter(file: partURL, offset: ranged ? segment.nextByte : 0,
                                           truncate: !ranged, limiter: limiter, room: { [weak self] in
                // The segment may have been split while this request runs:
                // stop at its current end.
                guard ranged, let self else { return Int64.max }
                return self.lock.withLock {
                    guard let current = self.state?.segments[index] else { return 0 }
                    return max(0, current.end - current.nextByte + 1)
                }
            }) { [weak self] count in
                self?.lock.withLock { self?.state?.segments[index].received += count }
            }
            let host = self.host
            try await throttle.acquire(host)
            let outcome = await writer.run(urlRequest, session: session, expectRange: snapshot.acceptsRanges)
            if case .status(let code, let retryAfter) = outcome, code == 429 || code == 503 {
                // Throttling is not a broken connection: every connection to this
                // host backs off together, with fewer of them, for as long as the
                // server asks. It only fails after waiting `maxThrottleWait`.
                throttle.throttled(host, retryAfter: retryAfter, unit: backoffUnit)
                throttle.release(host)
                let since = throttledSince ?? Date()
                throttledSince = since
                if Date().timeIntervalSince(since) > maxThrottleWait { throw HTTPDownloadError.throttled(code) }
                continue
            }
            throttle.release(host)
            throttledSince = nil
            switch outcome {
            case .finished:
                throttle.succeeded(host, cap: request.connections)
                if snapshot.total == nil {
                    // Unknown length: the stream's end is the file's end.
                    lock.withLock {
                        if let received = self.state?.segments[index].received { self.state?.total = received }
                    }
                }
                if let current = lock.withLock({ self.state?.segments[index] }), snapshot.total == nil || current.isDone { return }
                failures += 1 // connection closed early: continue from where it stopped
            case .status(let code, _) where code == 200 && snapshot.acceptsRanges:
                // If-Range failed: the file changed, so the bytes we have are stale.
                throw HTTPDownloadError.changedOnServer
            case .status(let code, _) where code == 403 || code == 410:
                try await refresh()
                failures += 1
            case .status(let code, _) where code == 416:
                return
            case .status(let code, _) where (500...599).contains(code):
                failures += 1
            case .status(let code, _):
                throw HTTPDownloadError.httpStatus(code)
            case .failed(let message):
                if let stopped { throw stopped }
                failures += 1
                if failures >= Self.maxAttemptsPerSegment { throw HTTPDownloadError.transport(message) }
            }
            if failures >= Self.maxAttemptsPerSegment { throw HTTPDownloadError.transport(String(localized: "连接多次中断")) }
            if failures > 0 {
                try await Task.sleep(nanoseconds: UInt64(backoffUnit * min(30, Double(1 << min(failures, 5))) * 1_000_000_000))
            }
        }
    }

    /// Smallest piece worth a new request when splitting a running segment:
    /// every split is one more request, and mirrors count requests.
    var minimumSteal: Int64 = 16 << 20

    /// The next segment for an idle connection: a pending one, or else the
    /// back half of the running segment with the most bytes left.
    func claimWork() -> Int? {
        lock.withLock {
            if !pendingSegments.isEmpty {
                let index = pendingSegments.removeFirst()
                claimedSegments.insert(index)
                return index
            }
            guard var state, state.acceptsRanges, state.total != nil else { return nil }
            // A throttled server wants fewer connections, not more requests.
            let host = request.url.host ?? ""
            guard throttle.limit(host) == nil, throttle.waitingUntil(host) == nil else { return nil }
            func remaining(_ index: Int) -> Int64 { state.segments[index].end - state.segments[index].nextByte + 1 }
            guard let victim = claimedSegments.filter({ !state.segments[$0].isDone }).max(by: { remaining($0) < remaining($1) }),
                  remaining(victim) >= 2 * minimumSteal else { return nil }
            let segment = state.segments[victim]
            let middle = segment.nextByte + remaining(victim) / 2
            state.segments[victim].end = middle - 1
            state.segments.append(.init(start: middle, end: segment.end, received: 0))
            self.state = state
            let index = state.segments.count - 1
            claimedSegments.insert(index)
            return index
        }
    }

    private func makeRequest() -> URLRequest {
        let (url, headers) = lock.withLock { (request.url, request.headers) }
        var urlRequest = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        for (name, value) in headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
        if headers.keys.first(where: { $0.lowercased() == "user-agent" }) == nil {
            urlRequest.setValue("Sooogood-Media-Catch/\(MediaFetchRelease.version)", forHTTPHeaderField: "User-Agent")
        }
        urlRequest.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return urlRequest
    }

    // MARK: Files

    private func partFile(for name: String) -> URL {
        request.destinationDirectory.appendingPathComponent(name + "." + Self.partExtension)
    }

    private func stateFile(for name: String) -> URL {
        request.destinationDirectory.appendingPathComponent(name + "." + Self.partExtension + ".json")
    }

    private func loadState(for name: String) -> SegmentedDownloadState? {
        guard FileManager.default.fileExists(atPath: partFile(for: name).path),
              let data = try? Data(contentsOf: stateFile(for: name)) else { return nil }
        return try? JSONDecoder().decode(SegmentedDownloadState.self, from: data)
    }

    private func saveState() throws {
        guard let state = lock.withLock({ self.state }) else { return }
        try JSONEncoder().encode(state).write(to: stateFile(for: state.fileName), options: .atomic)
    }

    private func discardPartial(named name: String? = nil) {
        guard let name = name ?? lock.withLock({ self.state?.fileName }) else { return }
        try? FileManager.default.removeItem(at: partFile(for: name))
        try? FileManager.default.removeItem(at: stateFile(for: name))
        lock.withLock { self.state = nil }
    }

    static func availableBytes(at url: URL) -> Int64? {
        (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
    }

    static func validator(_ response: HTTPURLResponse) -> String? {
        if let etag = response.value(forHTTPHeaderField: "ETag"), !etag.hasPrefix("W/") { return etag }
        return response.value(forHTTPHeaderField: "Last-Modified")
    }

    /// `Content-Disposition` (RFC 6266, including `filename*=UTF-8''…`), then the final URL's last path component.
    static func fileName(from response: HTTPURLResponse) -> String? {
        if let disposition = response.value(forHTTPHeaderField: "Content-Disposition") {
            for part in disposition.split(separator: ";").map({ $0.trimmingCharacters(in: .whitespaces) }) {
                if part.lowercased().hasPrefix("filename*=") {
                    let value = part.dropFirst("filename*=".count)
                    let encoded = value.components(separatedBy: "''").last ?? String(value)
                    if let decoded = encoded.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).removingPercentEncoding, !decoded.isEmpty {
                        return decoded
                    }
                }
            }
            for part in disposition.split(separator: ";").map({ $0.trimmingCharacters(in: .whitespaces) }) where part.lowercased().hasPrefix("filename=") {
                let raw = part.dropFirst("filename=".count).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                // Servers often send UTF-8 bytes in a Latin-1 header value.
                if let bytes = raw.data(using: .isoLatin1), let utf8 = String(data: bytes, encoding: .utf8), !utf8.isEmpty { return utf8 }
                if !raw.isEmpty { return raw }
            }
        }
        guard let last = response.url?.lastPathComponent, !last.isEmpty, last != "/" else { return nil }
        return last.removingPercentEncoding ?? last
    }

    static func sanitized(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: "/", with: "／").replacingOccurrences(of: ":", with: "：")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        let limited = String(cleaned.prefix(200))
        return limited.isEmpty ? "download" : limited
    }

    static func availableName(_ name: String, in directory: URL) -> URL {
        var candidate = directory.appendingPathComponent(name)
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var suffix = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent(ext.isEmpty ? "\(base) \(suffix)" : "\(base) \(suffix).\(ext)")
            suffix += 1
        }
        return candidate
    }
}

// MARK: - Plumbing

/// Streams one HTTP response body into the part file at `offset`.
final class SegmentWriter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Outcome: Equatable { case finished, status(Int, retryAfter: TimeInterval?), failed(String) }

    private let handle: FileHandle
    private let onBytes: (Int64) -> Void
    private let room: () -> Int64
    private let limiter: RateLimiter?
    private var trimmed = false
    private var continuation: CheckedContinuation<Outcome, Never>?
    private var expectRange = false
    private var outcome: Outcome?
    private var writeError: String?

    init(file: URL, offset: Int64, truncate: Bool, limiter: RateLimiter?, room: @escaping () -> Int64 = { .max },
         onBytes: @escaping (Int64) -> Void) throws {
        self.room = room
        handle = try FileHandle(forWritingTo: file)
        if truncate { try handle.truncate(atOffset: 0) }
        try handle.seek(toOffset: UInt64(offset))
        self.onBytes = onBytes
        self.limiter = limiter
    }

    deinit { try? handle.close() }

    func run(_ request: URLRequest, session: URLSession, expectRange: Bool) async -> Outcome {
        self.expectRange = expectRange
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            let task = session.dataTask(with: request)
            task.delegate = self
            task.resume()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        let ok = expectRange ? code == 206 : (code == 200 || code == 206)
        if ok {
            completionHandler(.allow)
        } else {
            outcome = .status(code, retryAfter: (response as? HTTPURLResponse).flatMap(SegmentedDownload.retryAfter))
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !trimmed else { return }
        let allowed = Int(min(Int64(data.count), room()))
        limiter?.consume(Int64(allowed))
        do {
            if allowed > 0 {
                try handle.write(contentsOf: allowed == data.count ? data : data.prefix(allowed))
                onBytes(Int64(allowed))
            }
            if allowed < data.count {
                // The rest belongs to a connection that took over this segment's tail.
                trimmed = true
                dataTask.cancel()
            }
        } catch {
            writeError = error.localizedDescription
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? handle.synchronize()
        let result: Outcome
        if let outcome { result = outcome }
        else if trimmed { result = .finished }
        else if let writeError { result = .failed(writeError) }
        else if let error { result = .failed(error.localizedDescription) }
        else { result = .finished }
        continuation?.resume(returning: result)
        continuation = nil
    }
}

/// Per-host connection budget shared by every download in the process: a
/// server throttles a client, not a file. A 429/503 burst halves the host's
/// concurrent connections and holds them all until `Retry-After` (or a
/// growing backoff); each segment that then succeeds gives one back.
final class HostThrottle: @unchecked Sendable {
    static let shared = HostThrottle()

    /// Connections to one server across all downloads. Two files at 8 each
    /// were enough for a public mirror to answer 429 and then drop the IP.
    let perHostCap: Int

    init(perHostCap: Int = 8) { self.perHostCap = max(1, perHostCap) }

    private struct Entry {
        var limit: Int?
        var active = 0
        var notBefore = Date.distantPast
        var lastStrike = Date.distantPast
        var strikes = 0
    }

    private let lock = NSLock()
    private var hosts: [String: Entry] = [:]

    /// Waits until the host accepts another connection.
    func acquire(_ host: String) async throws {
        while true {
            try Task.checkCancellation()
            let wait: TimeInterval = lock.withLock {
                var entry = hosts[host] ?? Entry()
                let now = Date()
                if now < entry.notBefore { return entry.notBefore.timeIntervalSince(now) }
                if entry.active >= min(entry.limit ?? perHostCap, perHostCap) { return 0.2 }
                entry.active += 1
                hosts[host] = entry
                return 0
            }
            if wait <= 0 { return }
            try await Task.sleep(nanoseconds: UInt64(min(wait, 1) * 1_000_000_000))
        }
    }

    func release(_ host: String) {
        lock.withLock {
            guard var entry = hosts[host] else { return }
            entry.active = max(0, entry.active - 1)
            hosts[host] = entry
        }
    }

    /// Called while the throttled connection still counts as active.
    func throttled(_ host: String, retryAfter: TimeInterval?, unit: TimeInterval) {
        lock.withLock {
            var entry = hosts[host] ?? Entry()
            let now = Date()
            // One burst answers every open connection at once: count it once.
            guard now >= entry.notBefore, now.timeIntervalSince(entry.lastStrike) > 1 else { return }
            entry.lastStrike = now
            entry.strikes += 1
            entry.limit = max(1, min(entry.limit ?? Int.max, max(1, entry.active)) / 2)
            let backoff = unit * min(60, pow(2, Double(entry.strikes)))
            entry.notBefore = now.addingTimeInterval(min(300, retryAfter ?? backoff))
            hosts[host] = entry
        }
    }

    func succeeded(_ host: String, cap: Int) {
        lock.withLock {
            guard var entry = hosts[host] else { return }
            entry.strikes = 0
            if let limit = entry.limit { entry.limit = limit + 1 >= cap ? nil : limit + 1 }
            hosts[host] = entry
        }
    }

    func waitingUntil(_ host: String) -> Date? {
        lock.withLock { hosts[host].flatMap { $0.notBefore > Date() ? $0.notBefore : nil } }
    }

    func limit(_ host: String) -> Int? { lock.withLock { hosts[host]?.limit } }
    func peakActive(_ host: String) -> Int { lock.withLock { hosts[host]?.active ?? 0 } }
}

/// Token bucket shared by the connections of one download. Blocks the
/// session's own delegate queue, which back-pressures the sockets.
final class RateLimiter: @unchecked Sendable {
    private let rate: Double
    private let lock = NSLock()
    private var available: Double
    private var last = Date()

    init(bytesPerSecond: Int64) {
        rate = Double(bytesPerSecond)
        available = Double(bytesPerSecond)
    }

    func consume(_ bytes: Int64) {
        let wait: TimeInterval = lock.withLock {
            let now = Date()
            available = min(rate, available + now.timeIntervalSince(last) * rate)
            last = now
            available -= Double(bytes)
            return available < 0 ? -available / rate : 0
        }
        if wait > 0 { Thread.sleep(forTimeInterval: wait) }
    }
}

/// Bytes per second over the last few seconds.
final class ThroughputMeter: @unchecked Sendable {
    private var samples: [(Date, Int64)] = []
    private let lock = NSLock()

    func record(_ received: Int64) -> Double {
        lock.withLock {
            let now = Date()
            samples.append((now, received))
            samples.removeAll { now.timeIntervalSince($0.0) > 4 }
            guard let first = samples.first, now.timeIntervalSince(first.0) > 0.2 else { return 0 }
            return Double(received - first.1) / now.timeIntervalSince(first.0)
        }
    }
}
#endif
