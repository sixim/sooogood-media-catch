import XCTest
@testable import MediaFetchTorrent

#if !MEDIAFETCH_STORE_PROFILE
final class MockFeedServer: URLProtocol {
    static let lock = NSLock()
    nonisolated(unsafe) static var bodies: [String: Data] = [:]
    static func serve(_ path: String, _ body: String) { lock.withLock { bodies[path] = Data(body.utf8) } }
    static func serve(_ path: String, data: Data) { lock.withLock { bodies[path] = data } }
    static var session: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockFeedServer.self]
        return URLSession(configuration: configuration)
    }
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "feeds.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let body = Self.lock.withLock { Self.bodies[request.url!.path] }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: body == nil ? 404 : 200, httpVersion: nil, headerFields: nil)!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
final class RSSTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("mf-rss-" + UUID().uuidString)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private let hashA = String(repeating: "a", count: 40), hashB = String(repeating: "b", count: 40), hashC = String(repeating: "c", count: 40)

    private func rss(_ items: [(String, String)]) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:nyaa="https://nyaa.si/xmlns/nyaa"><channel><title>Test Tracker</title>
        \(items.map { title, hash in "<item><title><![CDATA[\(title)]]></title><guid isPermaLink=\"false\">\(hash)</guid><nyaa:infoHash>\(hash)</nyaa:infoHash><nyaa:size>1.4 GiB</nyaa:size><pubDate>Mon, 21 Dec 2026 10:00:00 +0000</pubDate></item>" }.joined())
        </channel></rss>
        """
    }

    func testParsesRSSWithTrackerExtensionsAndAtomEnclosures() throws {
        let feed = try RSSFeedParser.parse(Data(rss([("[Group] Show - 01 [1080p]", hashA)]).utf8))
        XCTAssertEqual(feed.title, "Test Tracker")
        let item = try XCTUnwrap(feed.items.first)
        XCTAssertEqual(item.title, "[Group] Show - 01 [1080p]")
        XCTAssertTrue(item.magnet?.hasPrefix("magnet:?xt=urn:btih:\(hashA)") == true)
        XCTAssertEqual(item.size, Int64(1.4 * 1024 * 1024 * 1024))
        XCTAssertNotNil(item.published)

        let rssEnclosure = """
        <rss><channel><title>T</title><item><title>Doc.2026.1080p</title><link>https://site.test/page/1</link>
        <enclosure url="https://site.test/dl/1.torrent" length="123456" type="application/x-bittorrent"/></item></channel></rss>
        """
        let enclosure = try XCTUnwrap(RSSFeedParser.parse(Data(rssEnclosure.utf8)).items.first)
        XCTAssertEqual(enclosure.torrentURL, "https://site.test/dl/1.torrent")
        XCTAssertEqual(enclosure.pageURL, "https://site.test/page/1")
        XCTAssertEqual(enclosure.size, 123456)

        let atom = """
        <feed xmlns="http://www.w3.org/2005/Atom"><title>A</title><entry><id>urn:1</id><title>Talk</title>
        <link href="https://site.test/a"/><link rel="enclosure" type="application/x-bittorrent" href="https://site.test/a.torrent"/>
        <updated>2026-12-20T10:00:00Z</updated></entry></feed>
        """
        let entry = try XCTUnwrap(RSSFeedParser.parse(Data(atom.utf8)).items.first)
        XCTAssertEqual(entry.guid, "urn:1")
        XCTAssertEqual(entry.torrentURL, "https://site.test/a.torrent")
        XCTAssertNotNil(entry.published)
        XCTAssertThrowsError(try RSSFeedParser.parse(Data("<html><body>no</body></html>".utf8)))
    }

    func testRuleMatching() {
        let item = RSSItem(guid: "1", title: "[Group] Show S02E05 1080p WEB-DL", magnet: "magnet:?xt=urn:btih:\(hashA)", size: 1_500_000_000)
        let feed = UUID()
        XCTAssertTrue(RSSRule(name: "r", mustContain: "show 1080p|2160p").matches(item, feed: feed))
        XCTAssertFalse(RSSRule(name: "r", mustContain: "show 720p").matches(item, feed: feed))
        XCTAssertFalse(RSSRule(name: "r", mustContain: "show", mustNotContain: "web-dl hdtv").matches(item, feed: feed))
        XCTAssertTrue(RSSRule(name: "r", mustContain: #"S02E\d+"#, useRegex: true).matches(item, feed: feed))
        XCTAssertFalse(RSSRule(name: "r", maxSizeMB: 1000).matches(item, feed: feed))
        XCTAssertFalse(RSSRule(name: "r", feedIDs: [UUID()]).matches(item, feed: feed))
        XCTAssertFalse(RSSRule(name: "r", mustContain: "(", useRegex: true).isValid)
    }

    func testEpisodeKeys() {
        XCTAssertEqual(EpisodeKey.key(for: "Show.Name.S01E05.1080p.WEB"), "show name|s1e5")
        XCTAssertEqual(EpisodeKey.key(for: "[SubsPlease] Show Name - 05 (1080p) [ABCD].mkv"), "show name|s1e5")
        XCTAssertEqual(EpisodeKey.key(for: "[Other] Show Name - 05v2 [720p]"), "show name|s1e5")
        XCTAssertEqual(EpisodeKey.key(for: "剧名 第05集 4K"), "剧名|s1e5")
        XCTAssertNil(EpisodeKey.key(for: "Some.Movie.2026.2160p"))
    }

    func testFirstFetchSkipsBacklogThenNewMatchesDownloadOncePerEpisode() async throws {
        MockFeedServer.serve("/feed", rss([("[A] Show - 01 [1080p]", hashA)]))
        let service = RSSService(directory: root, session: MockFeedServer.session)
        var sent: [String] = []
        service.sink = { source, _ in
            if case .magnet(let link) = source { sent.append(link) }
        }
        let feed = try service.addFeed(name: "", url: "https://feeds.test/feed")
        service.saveRule(RSSRule(name: "Show", mustContain: "show"))
        let first = await service.refresh(feed.id)
        XCTAssertTrue(first.isEmpty, "subscribing must not download the backlog")
        XCTAssertEqual(service.feeds.first?.name, "Test Tracker")
        XCTAssertEqual(service.items[feed.id]?.count, 1)

        // Episode 2 arrives twice (two groups); episode 1 again in another resolution.
        MockFeedServer.serve("/feed", rss([("[B] Show - 02 [720p]", hashC), ("[A] Show - 02 [1080p]", hashB),
                                           ("[A] Show - 01 [1080p]", hashA)]))
        let second = await service.refresh(feed.id)
        XCTAssertEqual(second.map(\.guid), [hashB], "one download per episode")
        XCTAssertEqual(sent.count, 1)

        // State survives restart: nothing is downloaded again.
        let reopened = RSSService(directory: root, session: MockFeedServer.session)
        var again = 0
        reopened.sink = { _, _ in again += 1 }
        _ = await reopened.refresh(feed.id)
        XCTAssertEqual(again, 0)
        XCTAssertEqual(reopened.downloadedLog.first?.guid, hashB)

        // Backlog on demand: episode 1 has not been downloaded yet.
        let backlog = await reopened.applyRulesToCurrentItems(feed.id)
        XCTAssertEqual(backlog.map(\.guid), [hashA])
    }

    func testTorrentEnclosureIsFetchedAndSentAsMetainfo() async throws {
        MockFeedServer.serve("/dl/1.torrent", data: Data("d4:infod4:name3:abcee".utf8))
        let service = RSSService(directory: root, session: MockFeedServer.session)
        var received: TorrentSource?
        service.sink = { source, _ in received = source }
        try await service.download(RSSItem(guid: "g", title: "Doc", torrentURL: "https://feeds.test/dl/1.torrent"))
        guard case .metainfo(let name, let data)? = received else { return XCTFail("\(String(describing: received))") }
        XCTAssertEqual(name, "1.torrent")
        XCTAssertEqual(data.first, UInt8(ascii: "d"))
    }
}
#endif
