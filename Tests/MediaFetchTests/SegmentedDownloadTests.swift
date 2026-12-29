import XCTest
@testable import MediaFetchCloud

#if !MEDIAFETCH_STORE_PROFILE
/// In-memory HTTP server for `URLSession`: serves byte ranges, can drop a
/// connection mid-body, expire a link, or change the file between requests.
final class MockFileServer: URLProtocol {
    struct File {
        var data: Data
        var etag = "\"v1\""
        var acceptsRanges = true
        var name: String?
        /// Responds 403 until the URL carries `?sig=fresh`.
        var requiresFreshSignature = false
        /// The first N body requests stop after half of their bytes.
        var dropFirst = 0
        /// The first N requests (probe included) answer 429; -1 = every request.
        var throttleFirst = 0
        var retryAfter: String?
        /// The first `failCount` requests answer `failStatus`.
        var failStatus = 0
        var failCount = 0
        var requests: [String] = []
    }

    static let lock = NSLock()
    nonisolated(unsafe) static var files: [String: File] = [:]

    static func host(_ path: String, _ file: File) { lock.withLock { files[path] = file } }
    static func file(_ path: String) -> File? { lock.withLock { files[path] } }
    static func update(_ path: String, _ change: (inout File) -> Void) { lock.withLock { if var f = files[path] { change(&f); files[path] = f } } }

    static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockFileServer.self]
        return configuration
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "files.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let path = url.path
        let range = request.value(forHTTPHeaderField: "Range")
        Self.update(path) { $0.requests.append(range ?? "full") }
        guard let file = Self.file(path) else { return respond(404, [:], Data()) }
        if file.requiresFreshSignature && !(url.query ?? "").contains("sig=fresh") { return respond(403, [:], Data()) }
        if file.failCount > 0 {
            Self.update(path) { $0.failCount -= 1 }
            return respond(file.failStatus, [:], Data())
        }
        if file.throttleFirst != 0 {
            Self.update(path) { if $0.throttleFirst > 0 { $0.throttleFirst -= 1 } }
            return respond(429, file.retryAfter.map { ["Retry-After": $0] } ?? [:], Data())
        }
        var headers = ["ETag": file.etag, "Content-Type": "application/octet-stream"]
        if let name = file.name { headers["Content-Disposition"] = "attachment; filename*=UTF-8''" + name.addingPercentEncoding(withAllowedCharacters: .alphanumerics)! }
        let ifRange = request.value(forHTTPHeaderField: "If-Range")
        if file.acceptsRanges, let range, ifRange == nil || ifRange == file.etag,
           let spec = range.split(separator: "=").last {
            let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
            let start = Int(bounds[0])!
            let end = min(bounds.count > 1 && !bounds[1].isEmpty ? Int(bounds[1])! : file.data.count - 1, file.data.count - 1)
            headers["Content-Range"] = "bytes \(start)-\(end)/\(file.data.count)"
            var body = file.data.subdata(in: start..<(end + 1))
            var drop = false
            if body.count > 1, file.dropFirst > 0 {
                Self.update(path) { $0.dropFirst -= 1 }
                body = body.prefix(body.count / 2)
                drop = true
            }
            return respond(206, headers, body, drop: drop)
        }
        headers["Content-Length"] = "\(file.data.count)"
        respond(200, headers, file.data)
    }

    private func respond(_ status: Int, _ headers: [String: String], _ body: Data, drop: Bool = false) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        // Deliver in chunks like a socket would.
        var offset = 0
        while offset < body.count {
            let size = min(64 * 1024, body.count - offset)
            client?.urlProtocol(self, didLoad: body.subdata(in: offset..<(offset + size)))
            offset += size
        }
        if drop { client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)) }
        else { client?.urlProtocolDidFinishLoading(self) }
    }
}

final class SegmentedDownloadTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("mf-http-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func payload(_ size: Int) -> Data { Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }) }

    private func download(_ path: String, connections: Int = 4, query: String = "",
                          refresh: SegmentedDownload.LinkRefresher? = nil) -> SegmentedDownload {
        let download = SegmentedDownload(
            request: HTTPDownloadRequest(url: URL(string: "https://files.test\(path)\(query)")!, destinationDirectory: root,
                                         connections: connections),
            configuration: MockFileServer.configuration, refreshLink: refresh)
        download.backoffUnit = 0.01
        download.throttle = HostThrottle()
        return download
    }

    // MARK: Throttling (found downloading a real public file: 429 storms)

    func testThrottledServerIsWaitedOutAndFileIsExact() async throws {
        let data = payload(3_000_000)
        MockFileServer.host("/busy.bin", .init(data: data, throttleFirst: 12, retryAfter: "0"))
        let download = download("/busy.bin", connections: 8)
        let file = try await download.start()
        XCTAssertEqual(try Data(contentsOf: file), data)
        let throttled = MockFileServer.file("/busy.bin")!.requests.count
        XCTAssertGreaterThan(throttled, 12, "every throttled request is retried")
    }

    func testFinishedDownloadLeavesNoResumeFiles() async throws {
        let data = payload(2_000_000)
        MockFileServer.host("/clean.bin", .init(data: data))
        let file = try await download("/clean.bin").start()
        try await Task.sleep(nanoseconds: 600_000_000) // past one progress tick
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertEqual(names, [file.lastPathComponent], "found during the real test: the .json came back")
    }

    func testThrottleHalvesConnectionsAndRecovers() {
        let throttle = HostThrottle()
        let host = "files.test"
        let expectation = expectation(description: "slots")
        Task {
            for _ in 0..<8 { try await throttle.acquire(host) }
            throttle.throttled(host, retryAfter: 0, unit: 0.01)
            throttle.throttled(host, retryAfter: 0, unit: 0.01) // same burst: counted once
            XCTAssertEqual(throttle.limit(host), 4)
            for _ in 0..<8 { throttle.release(host) }
            throttle.succeeded(host, cap: 8)
            XCTAssertEqual(throttle.limit(host), 5)
            for _ in 0..<3 { throttle.succeeded(host, cap: 8) }
            XCTAssertNil(throttle.limit(host), "back to unlimited at the cap")
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5)
    }

    func testPersistentThrottlingFailsWithAClearErrorAndKeepsBytes() async throws {
        MockFileServer.host("/never.bin", .init(data: payload(500_000), throttleFirst: -1))
        let download = download("/never.bin")
        download.maxThrottleWait = 0.2
        do {
            _ = try await download.start()
            XCTFail("should fail")
        } catch let error as HTTPDownloadError {
            XCTAssertEqual(error, .throttled(429), "not 'link expired' or 'connection dropped'")
        }
    }

    func testConnectionsPerHostAreCappedAcrossDownloads() {
        let throttle = HostThrottle(perHostCap: 3)
        let done = expectation(description: "cap")
        Task {
            for _ in 0..<3 { try await throttle.acquire("h") }
            let fourth = Task { try await throttle.acquire("h") }
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertEqual(throttle.peakActive("h"), 3, "the fourth waits")
            throttle.release("h")
            try await fourth.value
            XCTAssertEqual(throttle.peakActive("h"), 3)
            try await throttle.acquire("other") // other servers are not held up
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
    }

    func testRetryAfterSecondsAndHTTPDate() {
        func response(_ value: String) -> HTTPURLResponse {
            HTTPURLResponse(url: URL(string: "https://x.test")!, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": value])!
        }
        XCTAssertEqual(SegmentedDownload.retryAfter(response("7")), 7)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        let later = SegmentedDownload.retryAfter(response(formatter.string(from: Date().addingTimeInterval(30))))!
        XCTAssertEqual(later, 30, accuracy: 2)
        XCTAssertNil(SegmentedDownload.retryAfter(HTTPURLResponse(url: URL(string: "https://x.test")!, statusCode: 429,
                                                                  httpVersion: nil, headerFields: [:])!))
    }

    func testTwoDownloadsOnOneHostShareTheThrottle() async throws {
        let a = payload(1_500_000), b = Data(payload(1_500_000).reversed())
        MockFileServer.host("/a.bin", .init(data: a, throttleFirst: 6, retryAfter: "0"))
        MockFileServer.host("/b.bin", .init(data: b))
        let shared = HostThrottle()
        let first = download("/a.bin"), second = download("/b.bin")
        first.throttle = shared
        second.throttle = shared
        async let fileA = first.start()
        async let fileB = second.start()
        let (urlA, urlB) = try await (fileA, fileB)
        XCTAssertEqual(try Data(contentsOf: urlA), a)
        XCTAssertEqual(try Data(contentsOf: urlB), b)
    }

    func testSplitsIntoRangesAndReassemblesExactly() async throws {
        let data = payload(5 * 1024 * 1024 + 123)
        MockFileServer.host("/big.bin", .init(data: data))
        let file = try await download("/big.bin", connections: 4).start()
        XCTAssertEqual(try Data(contentsOf: file), data)
        XCTAssertEqual(file.lastPathComponent, "big.bin")
        let ranges = MockFileServer.file("/big.bin")!.requests.filter { $0 != "bytes=0-0" }
        XCTAssertEqual(ranges.count, 4, "\(ranges)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path + ".sooogood-part"))
    }

    func testDroppedConnectionsResumeFromTheLastByte() async throws {
        let data = payload(3 * 1024 * 1024)
        MockFileServer.host("/flaky.bin", .init(data: data, dropFirst: 3))
        let file = try await download("/flaky.bin", connections: 3).start()
        XCTAssertEqual(try Data(contentsOf: file), data)
        let resumed = MockFileServer.file("/flaky.bin")!.requests.filter { $0.hasPrefix("bytes=") && !$0.hasSuffix("=0-0") }
        XCTAssertGreaterThan(resumed.count, 3, "\(resumed)")
    }

    func testExpiredLinkIsRefreshedAndKeepsGoing() async throws {
        let data = payload(1 << 20)
        MockFileServer.host("/signed.bin", .init(data: data, requiresFreshSignature: true))
        let file = try await download("/signed.bin", query: "?sig=old") {
            (URL(string: "https://files.test/signed.bin?sig=fresh")!, [:])
        }.start()
        XCTAssertEqual(try Data(contentsOf: file), data)
    }

    func testPauseKeepsPartialAndResumeFinishes() async throws {
        let data = payload(4 * 1024 * 1024)
        MockFileServer.host("/resume.bin", .init(data: data, dropFirst: 4))
        let first = download("/resume.bin", connections: 4)
        first.backoffUnit = 5 // stall after the drops so the pause lands mid-download
        // Pause only once bytes have actually landed: a fixed sleep raced the
        // mock server when the whole suite runs in parallel.
        let gotBytes = expectation(description: "bytes received")
        gotBytes.assertForOverFulfill = false
        let running = Task { try await first.start { if $0.received > 0 { gotBytes.fulfill() } } }
        await fulfillment(of: [gotBytes], timeout: 10)
        try await Task.sleep(nanoseconds: 500_000_000) // let the periodic state save run
        first.pause()
        do { _ = try await running.value; XCTFail("should have paused") } catch let error as HTTPDownloadError {
            XCTAssertEqual(error, .paused)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("resume.bin.sooogood-part").path))
        let saved = try JSONDecoder().decode(SegmentedDownloadState.self, from: Data(contentsOf: root.appendingPathComponent("resume.bin.sooogood-part.json")))
        XCTAssertGreaterThan(saved.segments.reduce(0) { $0 + $1.received }, 0, "nothing recorded at pause")
        let before = MockFileServer.file("/resume.bin")!.requests.count
        let file = try await download("/resume.bin", connections: 4).start()
        XCTAssertEqual(try Data(contentsOf: file), data)
        // Every segment continues exactly where the saved state says it stopped.
        let resumed = Set(MockFileServer.file("/resume.bin")!.requests.dropFirst(before).filter { $0.hasPrefix("bytes=") && $0 != "bytes=0-0" })
        let expected = Set(saved.segments.filter { !$0.isDone }.map { "bytes=\($0.nextByte)-\($0.end)" })
        XCTAssertEqual(resumed, expected)
    }

    func testFileChangedOnServerRestartsCleanly() async throws {
        let old = payload(2 * 1024 * 1024)
        MockFileServer.host("/changed.bin", .init(data: old, dropFirst: 2))
        let first = download("/changed.bin", connections: 2)
        first.backoffUnit = 5
        let running = Task { try await first.start() }
        try await Task.sleep(nanoseconds: 300_000_000)
        first.pause()
        _ = try? await running.value
        let new = Data(old.reversed())
        MockFileServer.update("/changed.bin") { $0.data = new; $0.etag = "\"v2\""; $0.dropFirst = 0 }
        let file = try await download("/changed.bin", connections: 2).start()
        XCTAssertEqual(try Data(contentsOf: file), new)
    }

    func testServerWithoutRangesStillDownloadsAndNeverOverwrites() async throws {
        let data = payload(300_000)
        MockFileServer.host("/plain.bin", .init(data: data, acceptsRanges: false, name: "素材 包.zip"))
        try Data("keep".utf8).write(to: root.appendingPathComponent("素材 包.zip"))
        let file = try await download("/plain.bin").start()
        XCTAssertEqual(file.lastPathComponent, "素材 包 2.zip")
        XCTAssertEqual(try Data(contentsOf: file), data)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("素材 包.zip"), encoding: .utf8), "keep")
    }

    func testSpeedLimitIsRespected() async throws {
        let data = payload(600_000)
        MockFileServer.host("/slow.bin", .init(data: data))
        var request = HTTPDownloadRequest(url: URL(string: "https://files.test/slow.bin")!, destinationDirectory: root, connections: 2)
        request.maxBytesPerSecond = 400_000
        let started = Date()
        let file = try await SegmentedDownload(request: request, configuration: MockFileServer.configuration).start()
        XCTAssertEqual(try Data(contentsOf: file), data)
        XCTAssertGreaterThan(Date().timeIntervalSince(started), 0.4)
    }

    func testPlanCoversEveryByteOnce() {
        let segments = SegmentedDownloadState.plan(total: 10_000_001, connections: 8)
        XCTAssertEqual(segments.count, 8)
        XCTAssertEqual(segments.first?.start, 0)
        XCTAssertEqual(segments.last?.end, 10_000_000)
        for (a, b) in zip(segments, segments.dropFirst()) { XCTAssertEqual(a.end + 1, b.start) }
        XCTAssertEqual(SegmentedDownloadState.plan(total: 100, connections: 8).count, 1)
    }

    func testContentDispositionNames() {
        func name(_ value: String) -> String? {
            SegmentedDownload.fileName(from: HTTPURLResponse(url: URL(string: "https://x.test/d")!, statusCode: 200, httpVersion: nil,
                                                             headerFields: ["Content-Disposition": value])!)
        }
        XCTAssertEqual(name("attachment; filename*=UTF-8''%E7%B4%A0%E6%9D%90.mov"), "素材.mov")
        XCTAssertEqual(name("attachment; filename=\"clip.mov\""), "clip.mov")
        XCTAssertEqual(SegmentedDownload.sanitized("a/b:c."), "a／b：c")
    }
}
#endif
