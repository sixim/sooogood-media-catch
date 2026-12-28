import XCTest
@testable import MediaFetchCore

final class CloudLinkTests: XCTestCase {
    private func share(_ text: String) -> CloudShareLink? {
        for item in InputClassifier.classify(text) { if case .cloudShare(let link) = item { return link } }
        return nil
    }

    func testRecognisesMainstreamShareLinks() {
        let cases: [(String, CloudProvider, String)] = [
            ("https://pan.baidu.com/s/1AbCdEfG", .baidu, "1AbCdEfG"),
            ("https://pan.baidu.com/share/init?surl=AbCdEfG", .baidu, "1AbCdEfG"),
            ("https://pan.quark.cn/s/4b1a2c3d4e5f", .quark, "4b1a2c3d4e5f"),
            ("https://drive.uc.cn/s/abc123", .uc, "abc123"),
            ("https://www.alipan.com/s/XyZ12345", .aliyun, "XyZ12345"),
            ("https://pan.xunlei.com/s/VNabc", .thunder, "VNabc"),
            ("https://115cdn.com/s/swabc?password=x1y2", .pan115, "swabc"),
            ("https://www.123pan.com/s/abc-def", .pan123, "abc-def"),
            ("https://cloud.189.cn/t/AbCd", .tianyi, "AbCd"),
            ("https://wwi.lanzoui.com/iAbc", .lanzou, "iAbc"),
            ("https://mypikpak.com/s/VOabc", .pikpak, "VOabc"),
            ("https://www.dropbox.com/scl/fi/abc/clip.mov?rlkey=k&dl=0", .dropbox, "fi/abc/clip.mov"),
            ("https://drive.google.com/file/d/1AbC/view", .googleDrive, "1AbC"),
            ("https://mega.nz/file/AbC#key", .mega, "AbC"),
            ("https://www.terabox.com/s/1xyz", .terabox, "1xyz")
        ]
        for (text, provider, id) in cases {
            let link = share(text)
            XCTAssertEqual(link?.provider, provider, text)
            XCTAssertEqual(link?.shareID, id, text)
        }
        XCTAssertEqual(share("https://115cdn.com/s/swabc?password=x1y2")?.accessCode, "x1y2")
        XCTAssertNil(share("https://pan.baidu.com/disk/home"))
        XCTAssertNil(share("https://www.dropbox.com/home"))
    }

    func testShareTextKeepsTheAccessCodeAndDropsTheWords() {
        let text = "链接: https://pan.baidu.com/s/1AbCdEfG 提取码: x1y2 复制这段内容后打开百度网盘手机App，操作更方便哦"
        let items = InputClassifier.classify(text)
        XCTAssertEqual(items.count, 1, "\(items)")
        XCTAssertEqual(share(text)?.accessCode, "x1y2")
        XCTAssertEqual(InputClassifier.primaryDestination(of: items), .cloud)
        XCTAssertEqual(share("我用夸克网盘分享了「素材」，链接：https://pan.quark.cn/s/4b1a2c3d4e5f 密码：AB12")?.accessCode, "AB12")
        XCTAssertEqual(share("https://pan.baidu.com/s/1AbCdEfG?pwd=q9w8")?.accessCode, "q9w8")
    }

    func testDropboxShareBecomesAPlainDownload() throws {
        let link = try XCTUnwrap(share("https://www.dropbox.com/scl/fi/abc/clip.mov?rlkey=k&dl=0"))
        XCTAssertTrue(link.provider.downloadsShareLinksDirectly)
        let direct = try XCTUnwrap(link.directDownloadURL?.absoluteString)
        XCTAssertTrue(direct.contains("rlkey=k"))
        XCTAssertTrue(direct.hasSuffix("dl=1"))
        XCTAssertFalse(direct.contains("dl=0"))
    }

    func testPlainFilesGoToTheDownloadManagerAndPagesToTheMediaEngine() {
        XCTAssertEqual(InputClassifier.classify("https://example.com/LUTs/Film.cube"), [.directFile(URL(string: "https://example.com/LUTs/Film.cube")!)])
        XCTAssertEqual(InputClassifier.classify("https://example.com/app-1.0.dmg").first?.destination, .cloud)
        XCTAssertEqual(InputClassifier.classify("https://example.com/a.tar.gz").first?.destination, .cloud)
        XCTAssertEqual(InputClassifier.classify("https://www.youtube.com/watch?v=abc").first?.destination, .video)
        XCTAssertEqual(InputClassifier.classify("https://example.com/x.torrent").first?.destination, .torrent)
    }
}
