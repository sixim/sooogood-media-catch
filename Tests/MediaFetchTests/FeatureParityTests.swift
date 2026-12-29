import CoreImage
import XCTest
@testable import MediaFetchCloud
@testable import MediaFetchCore

#if !MEDIAFETCH_STORE_PROFILE
/// Chunked downloading, play-while-downloading, link export, QR codes,
/// space checks and automatic retries.
@MainActor
final class FeatureParityTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("mf-parity-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func bytes(_ count: Int) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }) }

    // MARK: Chunks

    func testLargeFilesStartWithOneSegmentPerConnection() {
        let total: Int64 = 1 << 30
        let segments = SegmentedDownloadState.plan(total: total, connections: 8)
        XCTAssertEqual(segments.count, 8, "few, long requests: mirrors throttle many short ones")
        XCTAssertEqual(segments.first?.start, 0)
        XCTAssertEqual(segments.last?.end, total - 1)
        for (a, b) in zip(segments, segments.dropFirst()) { XCTAssertEqual(a.end + 1, b.start) }
        // Small files keep one chunk per connection; tiny ones one chunk.
        XCTAssertEqual(SegmentedDownloadState.plan(total: 10_000_001, connections: 8).count, 8)
        XCTAssertEqual(SegmentedDownloadState.plan(total: 100, connections: 8).count, 1)
    }

    func testContiguousBytesStopAtTheFirstGap() {
        var state = SegmentedDownloadState(sourceURL: "x", fileName: "f", total: 300, acceptsRanges: true, validator: nil,
                                           segments: [.init(start: 0, end: 99, received: 100),
                                                      .init(start: 100, end: 199, received: 40),
                                                      .init(start: 200, end: 299, received: 100)])
        XCTAssertEqual(state.contiguousBytes, 140)
        state.segments[1].received = 100
        XCTAssertEqual(state.contiguousBytes, 300)
        state.segments[0].received = 0
        XCTAssertEqual(state.contiguousBytes, 0)
    }

    func testIdleConnectionTakesOverTheTailOfASlowSegment() async throws {
        let data = bytes(32 << 20)
        // One request breaks off halfway and waits a second before retrying;
        // meanwhile the other connection finishes and splits what is left.
        MockFileServer.host("/steal.bin", .init(data: data, dropFirst: 1))
        let request = HTTPDownloadRequest(url: URL(string: "https://files.test/steal.bin")!, destinationDirectory: root, connections: 2)
        let download = SegmentedDownload(request: request, configuration: MockFileServer.configuration)
        download.throttle = HostThrottle()
        download.minimumSteal = 4 << 20
        let file = try await download.start()
        XCTAssertEqual(try Data(contentsOf: file), data)
        // The retry of the slow segment stops where its split tail begins.
        let ends = MockFileServer.file("/steal.bin")!.requests.compactMap { $0.split(separator: "-").last.flatMap { Int($0) } }
        XCTAssertTrue(ends.contains { ![0, (16 << 20) - 1, (32 << 20) - 1].contains($0) }, "no segment was split: \(ends)")
    }

    func testChunkPoolDownloadsExactlyWithFewWorkers() async throws {
        let data = bytes(40 << 20)
        MockFileServer.host("/pool.bin", .init(data: data))
        // Limited to 16 MB/s so progress is reported while it runs.
        let request = HTTPDownloadRequest(url: URL(string: "https://files.test/pool.bin")!, destinationDirectory: root, connections: 2,
                                          maxBytesPerSecond: 16 << 20)
        let download = SegmentedDownload(request: request, configuration: MockFileServer.configuration)
        download.throttle = HostThrottle()
        let progress = ProgressLog()
        let file = try await download.start { progress.add($0) }
        XCTAssertEqual(try Data(contentsOf: file), data)
        let ranges = MockFileServer.file("/pool.bin")!.requests.filter { $0 != "bytes=0-0" }
        XCTAssertLessThanOrEqual(ranges.count, 4, "two long requests, plus at most a split or two")
        XCTAssertTrue(progress.all.allSatisfy { $0.connections <= 2 }, "never reports more connections than workers")
        XCTAssertTrue(progress.all.contains { $0.partFile?.pathExtension == SegmentedDownload.partExtension }, "\(progress.all.map { ($0.received, $0.partFile?.lastPathComponent ?? "-") })")
    }

    // MARK: Link export

    func testLinkExportFormats() {
        let links = [ExportedLink(fileName: "A B.mov", url: URL(string: "https://d.test/a?sig=1")!, headers: ["User-Agent": "x", "Cookie": "k=v"]),
                     ExportedLink(fileName: "it's.wav", folder: "Show/Day 1", url: URL(string: "https://d.test/b")!)]
        XCTAssertEqual(CloudLinkExport.plain.render(links), "https://d.test/a?sig=1\nhttps://d.test/b\n")
        let curl = CloudLinkExport.curl.render(links)
        XCTAssertTrue(curl.hasPrefix("#!/bin/sh"))
        XCTAssertTrue(curl.contains("curl -L -C - --create-dirs -o 'A B.mov' -H 'Cookie: k=v' -H 'User-Agent: x' 'https://d.test/a?sig=1'"))
        XCTAssertTrue(curl.contains("-o 'Show/Day 1/it'\\''s.wav'"), curl)
        let aria = CloudLinkExport.aria2.render(links)
        XCTAssertEqual(aria, """
        https://d.test/a?sig=1
          out=A B.mov
          header=Cookie: k=v
          header=User-Agent: x
        https://d.test/b
          out=it's.wav
          dir=Show/Day 1

        """)
    }

    // MARK: QR codes

    func testQRCodeFromAnImageIsRead() throws {
        let text = "https://pan.quark.cn/s/abc123def 提取码: Xy12"
        let filter = CIFilter(name: "CIQRCodeGenerator")!
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        let image = filter.outputImage!.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let cgImage = try XCTUnwrap(CIContext().createCGImage(image, from: image.extent.insetBy(dx: -40, dy: -40)))
        XCTAssertEqual(QRCodeReader.payloads(in: cgImage), [text])
        XCTAssertEqual(QRCodeReader.payloads(in: Data("not an image".utf8)), [])
    }

    // MARK: Space

    func testBatchThatDoesNotFitIsRefusedBeforeStarting() {
        func job(_ size: Int64) -> CloudJob {
            CloudJob(id: UUID(), title: "f", source: .direct(url: "https://x", referer: nil), destinationDirectory: "/tmp", batchID: nil,
                     batchRoot: nil, state: .queued, received: 0, total: size, bytesPerSecond: 0, connections: 0, filePath: nil,
                     manifestPath: nil, sha256: nil, error: nil, createdAt: Date(), completedAt: nil)
        }
        XCTAssertThrowsError(try CloudService.checkSpace(for: [job(600 << 20), job(600 << 20)], at: root.appendingPathComponent("new/folder"),
                                                         available: 1 << 30)) { error in
            XCTAssertEqual(error as? HTTPDownloadError, .notEnoughSpace(needed: 1200 << 20, available: 1 << 30))
        }
        XCTAssertNoThrow(try CloudService.checkSpace(for: [job(100 << 20)], at: root, available: 1 << 30))
    }

    func testHardDiskDetectionAnswersForTheStartupDisk() {
        // Every Mac that runs this boots from flash storage.
        XCTAssertFalse(VolumeKind.isRotational(URL(fileURLWithPath: NSHomeDirectory())))
        XCTAssertFalse(VolumeKind.isRotational(URL(fileURLWithPath: "/no/such/place")))
    }

    // MARK: Automatic retry

    func testOnlyNetworkTroubleIsRetriedByItself() {
        XCTAssertTrue(CloudService.isRetriable(HTTPDownloadError.transport("reset")))
        XCTAssertTrue(CloudService.isRetriable(HTTPDownloadError.throttled(429)))
        XCTAssertTrue(CloudService.isRetriable(HTTPDownloadError.httpStatus(502)))
        XCTAssertTrue(CloudService.isRetriable(URLError(.networkConnectionLost)))
        XCTAssertFalse(CloudService.isRetriable(HTTPDownloadError.httpStatus(404)))
        XCTAssertFalse(CloudService.isRetriable(HTTPDownloadError.notEnoughSpace(needed: 1, available: 0)))
        XCTAssertFalse(CloudService.isRetriable(HTTPDownloadError.cancelled))
    }

    func testFailedDownloadRetriesByItselfAndFinishes() async throws {
        let data = bytes(3 << 20)
        MockFileServer.host("/flaky.bin", .init(data: data, failStatus: 408, failCount: 1))
        MockFileServer.host("/gone.bin", .init(data: data, failStatus: 404, failCount: 99))
        let service = CloudService(defaultDirectory: root, historyURL: root.appendingPathComponent("h.json"),
                                   sessionConfiguration: MockFileServer.configuration, engineFactory: { nil })
        service.autoRetryDelay = 0.3
        service.isRotational = { _ in false }
        let flaky = service.addDirect(URL(string: "https://files.test/flaky.bin")!)
        let gone = service.addDirect(URL(string: "https://files.test/gone.bin")!)
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline, service.jobs.first(where: { $0.id == flaky.id })?.state != .completed {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let done = try XCTUnwrap(service.jobs.first { $0.id == flaky.id })
        XCTAssertEqual(done.state, .completed)
        XCTAssertEqual(done.autoRetries, 1)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: done.filePath!)), data)
        let failed = try XCTUnwrap(service.jobs.first { $0.id == gone.id })
        XCTAssertEqual(failed.state, .failed)
        XCTAssertNil(failed.autoRetryAt, "a 404 will not fix itself")
    }

    func testHardDiskTakesOneDownloadAtATime() async throws {
        let data = bytes(2 << 20)
        MockFileServer.host("/hd1.bin", .init(data: data))
        MockFileServer.host("/hd2.bin", .init(data: data))
        let service = CloudService(defaultDirectory: root, historyURL: root.appendingPathComponent("h.json"),
                                   sessionConfiguration: MockFileServer.configuration, engineFactory: { nil })
        service.isRotational = { _ in true }
        service.addDirect(URL(string: "https://files.test/hd1.bin")!)
        service.addDirect(URL(string: "https://files.test/hd2.bin")!)
        XCTAssertEqual(service.jobs.filter { $0.state == .downloading }.count, 1)
        await service.waitUntilIdle()
        XCTAssertEqual(service.jobs.filter { $0.state == .completed }.count, 2)
    }
}

private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [HTTPDownloadProgress] = []
    func add(_ item: HTTPDownloadProgress) { lock.withLock { items.append(item) } }
    var all: [HTTPDownloadProgress] { lock.withLock { items } }
}
#endif
