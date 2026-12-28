import XCTest
@testable import MediaFetch
@testable import MediaFetchCore

#if !MEDIAFETCH_STORE_PROFILE
@MainActor
final class CaptureTests: XCTestCase {
    func testBrowserDownloadRequestsGoToTheDownloadManagerWithHints() throws {
        var components = URLComponents(string: "sooogood://add")!
        components.queryItems = [
            .init(name: "url", value: "https://cdn.example.test/get?id=42"),
            .init(name: "referer", value: "https://example.test/page"),
            .init(name: "filename", value: "素材包.zip"),
            .init(name: "kind", value: "download")
        ]
        let request = try XCTUnwrap(BrowserRequest(url: components.url!))
        XCTAssertEqual(request.items, [.directFile(URL(string: "https://cdn.example.test/get?id=42")!)])
        XCTAssertEqual(request.hints["https://cdn.example.test/get?id=42"], IntakeHint(referer: "https://example.test/page", fileName: "素材包.zip"))
    }

    func testBrowserLinkRequestsAreClassifiedAndUnsafeInputIgnored() throws {
        var components = URLComponents(string: "sooogood://add")!
        components.queryItems = [
            .init(name: "url", value: "https://pan.quark.cn/s/abc123?pwd=ab12"),
            .init(name: "url", value: "magnet:?xt=urn:btih:\(String(repeating: "a", count: 40))"),
            .init(name: "url", value: "file:///etc/passwd"),
            .init(name: "url", value: "javascript:alert(1)"),
            .init(name: "referer", value: "javascript:alert(1)")
        ]
        let request = try XCTUnwrap(BrowserRequest(url: components.url!))
        XCTAssertEqual(request.items.map(\.destination), [.cloud, .torrent])
        XCTAssertNil(request.hints.values.first?.referer)
        XCTAssertNil(BrowserRequest(url: URL(string: "sooogood://add?url=file:///etc/passwd")!))
        XCTAssertNil(BrowserRequest(url: URL(string: "sooogood://delete?url=https://x.test/a.zip")!))
        XCTAssertEqual(IntakeOffer(origin: .browser, items: request.items).summary, "1 个网盘/文件链接 · 1 个磁力/种子")
    }

    func testClipboardOffersOnlyDownloadableLinks() {
        XCTAssertTrue(ClipboardWatcher.links(in: "随便一段话").isEmpty)
        XCTAssertTrue(ClipboardWatcher.links(in: "https://github.com/sixim/project").isEmpty, "a plain web page is not an offer")
        XCTAssertTrue(ClipboardWatcher.links(in: "/Users/me/Movies/a.mov").isEmpty)
        XCTAssertEqual(ClipboardWatcher.links(in: "链接: https://pan.baidu.com/s/1AbC 提取码: x1y2").count, 1)
        XCTAssertEqual(ClipboardWatcher.links(in: "https://www.youtube.com/watch?v=abc").count, 1)
        XCTAssertEqual(ClipboardWatcher.links(in: "https://example.test/LUT.cube").count, 1)
    }

    func testIntakeRoutesCloudItemsToTheCloudPage() {
        let intake = IntakeCoordinator()
        let route = intake.route(InputClassifier.classify("https://pan.baidu.com/s/1AbC 提取码: x1y2"))
        XCTAssertEqual(route, .cloud)
        XCTAssertEqual(intake.pendingCloudInputs.count, 1)
        XCTAssertNil(intake.notice)
    }
}
#endif
