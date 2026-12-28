import Combine
import XCTest
@testable import MediaFetchCore
@testable import MediaFetchVideo

#if !MEDIAFETCH_STORE_PROFILE
/// End-to-end checks against synthetic engines (shell scripts, no network).
@MainActor
final class EngineReliabilityTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("mf-reliability-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    /// `body` runs with `$dest` set to the requested download folder.
    private func downloader(engine body: String) throws -> DownloaderService {
        let script = root.appendingPathComponent("engine.sh")
        let text = """
        #!/bin/sh
        if [ "$1" = "--version" ]; then echo x >> '\(root.path)/versions'; echo 2026.01.01; exit 0; fi
        dest=""
        while [ "$#" -gt 0 ]; do case "$1" in --paths) shift; dest="$1";; esac; shift; done
        \(body)
        """
        try text.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let toolchain = VideoToolchain(
            ytDLPURL: script, ffmpegURL: URL(fileURLWithPath: "/usr/bin/true"), allowsBrowserCookies: true,
            processEnvironment: ["PATH": "/usr/bin:/bin", "MF_ROOT": root.path])
        return DownloaderService(jobs: [], toolchain: toolchain, historyWriter: { _ in })
    }

    private func run(_ downloader: DownloaderService, urls: String = "https://vimeo.com/1") async throws {
        downloader.enqueue(urls, profile: .compatibleMP4, destination: root, includeSidecars: false, includeSubtitles: false)
        try await wait(15) { downloader.jobs.allSatisfy { [.completed, .failed].contains($0.status) } }
    }

    private func wait(_ seconds: Double, until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
    }

    private let writePackage = #"""
    pkg="$dest/晴天 [abc]"; mkdir -p "$pkg"
    printf '\000\000\000\030ftypisom\000\000\000\000isomiso2' > "$pkg/晴天 [abc].mp4"
    """#

    func testCharactersSplitAcrossPipeReadsSurvive() async throws {
        // 晴 is E6 99 B4; the engine's buffer flush lands in the middle of it.
        let service = try downloader(engine: writePackage + #"""

        printf 'MF_ID|abc\nMF_TITLE|\346'; sleep 0.3; printf '\231\264天\n'
        printf 'MF_FILE|%s/' "$pkg"; printf '\346\231'; sleep 0.3; printf '\264天 [abc].mp4\n'
        """#)
        try await run(service)
        let job = try XCTUnwrap(service.jobs.first)
        XCTAssertEqual(job.status, .completed, job.errorMessage ?? "")
        XCTAssertEqual(job.title, "晴天")
    }

    func testFinalLineWithoutNewlineIsNotLost() async throws {
        let service = try downloader(engine: writePackage + #"""

        printf 'MF_ID|abc\nMF_FILE|%s' "$pkg/晴天 [abc].mp4"
        """#)
        try await run(service)
        XCTAssertEqual(service.jobs.first?.status, .completed, service.jobs.first?.errorMessage ?? "")
    }

    func testLeftoverChildHoldingThePipeDoesNotStallTheQueue() async throws {
        let service = try downloader(engine: writePackage + #"""

        printf 'MF_FILE|%s\n' "$pkg/晴天 [abc].mp4"
        sleep 20 &
        """#)
        let started = Date()
        try await run(service)
        XCTAssertEqual(service.jobs.first?.status, .completed, service.jobs.first?.errorMessage ?? "")
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    func testProgressBurstIsCoalescedForTheUI() async throws {
        let service = try downloader(engine: writePackage + #"""

        awk 'BEGIN { for (i = 0; i < 5000; i++) printf "MF_PROGRESS| %.2f%%|1|2|3|4\n", i / 50 }'
        printf 'MF_FILE|%s\n' "$pkg/晴天 [abc].mp4"
        """#)
        var updates = 0
        let subscription = service.objectWillChange.sink { updates += 1 }
        try await run(service)
        subscription.cancel()
        XCTAssertEqual(service.jobs.first?.status, .completed)
        XCTAssertEqual(service.jobs.first?.progressFraction, 1)
        print("UI updates for 5000 progress lines: \(updates)")
        XCTAssertLessThan(updates, 200)
    }

    func testAnalysisSurvivesLargeWarningOutput() async throws {
        let service = try downloader(engine: #"""
        awk 'BEGIN { for (i = 0; i < 4000; i++) print "WARNING: a long line of engine chatter to fill the pipe" }' >&2
        printf '{"id":"abc","title":"ok"}\n'
        """#)
        service.analyze("https://vimeo.com/1")
        try await wait(5) { !service.isAnalyzing }
        XCTAssertFalse(service.isAnalyzing, "engine blocked on a full stderr pipe")
        XCTAssertEqual(service.metadata?.title, "ok", service.errorMessage ?? "")
    }

    func testEngineVersionIsProbedOncePerInstall() async throws {
        let service = try downloader(engine: writePackage + #"""

        printf 'MF_FILE|%s\n' "$pkg/晴天 [abc].mp4"
        """#)
        try await run(service, urls: "https://vimeo.com/1 https://vimeo.com/2 https://vimeo.com/3")
        XCTAssertEqual(service.jobs.filter { $0.status == .completed }.count, 3)
        let probes = try String(contentsOf: root.appendingPathComponent("versions"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(probes.count, 1)
    }

    func testOneUnreadableHistoryEntryKeepsTheOthers() throws {
        let job = DownloadJob(sourceURL: "https://vimeo.com/1", profile: .compatibleMP4, destination: root,
                              includeSidecars: false, includeSubtitles: false, browserCookieSource: nil)
        var objects = try XCTUnwrap(JSONSerialization.jsonObject(with: JobHistoryStore.encoded([job, job, job])) as? [[String: Any]])
        objects[1]["status"] = "status-from-a-newer-version"
        let data = try JSONSerialization.data(withJSONObject: objects)
        XCTAssertEqual(try JobHistoryStore.restoredJobs(from: data).count, 2)

        // The file on disk is kept aside before the next save can replace it.
        let file = root.appendingPathComponent("history.json")
        try data.write(to: file)
        XCTAssertEqual(JobHistoryStore.load(from: file).count, 2)
        try Data("not json".utf8).write(to: file, options: .atomic)
        XCTAssertEqual(JobHistoryStore.load(from: file).count, 0)
        let copies = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.contains("unreadable") }
        XCTAssertGreaterThanOrEqual(copies.count, 1, "\(copies)")
    }

    func testLineSplitterHandlesSplitCharactersAndTail() {
        var splitter = LineSplitter()
        let bytes = Array("标题|晴天\r\n尾".utf8)
        var lines: [String] = []
        for byte in bytes { lines += splitter.append(Data([byte])) }
        XCTAssertEqual(lines, ["标题|晴天"])
        XCTAssertEqual(splitter.flush(), "尾")
        XCTAssertNil(splitter.flush())
    }
}
#endif
