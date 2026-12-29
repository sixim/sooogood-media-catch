import XCTest
@testable import MediaFetchCloud
@testable import MediaFetchCore

#if !MEDIAFETCH_STORE_PROFILE
/// A fake Quark share API plus its file server.
final class MockQuark: URLProtocol {
    static let lock = NSLock()
    nonisolated(unsafe) static var files: [String: Data] = [:]
    nonisolated(unsafe) static var requests: [URLRequest] = []
    nonisolated(unsafe) static var refuseLinks = false

    static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockQuark.self]
        return configuration
    }

    override class func canInit(with request: URLRequest) -> Bool { ["drive-pc.quark.cn", "dl.quark.test"].contains(request.url?.host ?? "") }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    private var body: [String: Any] {
        var data = request.httpBody
        if data == nil, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 65536); var out = Data()
            while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; out.append(buffer, count: n) }
            data = out
        }
        return data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    }

    override func startLoading() {
        let url = request.url!
        Self.lock.withLock { Self.requests.append(request) }
        let query = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        if url.host == "dl.quark.test" { return serve(url.lastPathComponent) }
        guard query["pr"] == "ucpro", query["fr"] == "pc" else { return json(["status": 400, "code": 1, "message": "bad params"]) }
        switch url.path {
        case "/1/clouddrive/share/sharepage/token":
            let body = self.body
            guard body["pwd_id"] as? String == "abc123", body["passcode"] as? String == "Xy12" else {
                return json(["status": 400, "code": 41008, "message": "提取码错误"])
            }
            json(["status": 200, "code": 0, "data": ["stoken": "st-1"]])
        case "/1/clouddrive/share/sharepage/detail":
            guard query["stoken"] == "st-1" else { return json(["status": 400, "code": 1, "message": "stoken"]) }
            let page = Int(query["_page"] ?? "1") ?? 1
            switch (query["pdir_fid"], page) {
            case ("0", 1):
                json(["status": 200, "code": 0, "metadata": ["_total": 2],
                      "data": ["list": [["fid": "d1", "file_name": "Day 1", "dir": true, "size": 0, "share_fid_token": "td1"],
                                        ["fid": "f1", "file_name": "cover.jpg", "dir": false, "size": 5000, "share_fid_token": "t1"]]]])
            case ("d1", 1):
                json(["status": 200, "code": 0, "metadata": ["_total": 1],
                      "data": ["list": [["fid": "f2", "file_name": "A001.mov", "dir": false, "size": 3_000_000, "share_fid_token": "t2"]]]])
            default:
                json(["status": 200, "code": 0, "data": ["list": []]])
            }
        case "/1/clouddrive/file/download":
            if Self.lock.withLock({ Self.refuseLinks }) { return json(["status": 400, "code": 23018, "message": "需要转存"]) }
            let body = self.body
            let fids = body["fids"] as? [String] ?? []
            let tokens = body["fids_token"] as? [String] ?? []
            guard body["stoken"] as? String == "st-1", fids.count == tokens.count else { return json(["status": 400, "code": 1, "message": "x"]) }
            json(["status": 200, "code": 0, "data": fids.map { ["fid": $0, "download_url": "https://dl.quark.test/\($0)"] }])
        default:
            json(["status": 404, "code": 1, "message": "no"])
        }
    }

    private func json(_ object: [String: Any]) {
        let data = try! JSONSerialization.data(withJSONObject: object)
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func serve(_ fid: String) {
        guard request.value(forHTTPHeaderField: "User-Agent")?.contains("quark-cloud-drive") == true,
              request.value(forHTTPHeaderField: "Referer") == "https://pan.quark.cn/",
              let data = Self.lock.withLock({ Self.files[fid] }) else {
            let response = HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: "HTTP/1.1", headerFields: [:])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            return client!.urlProtocolDidFinishLoading(self)
        }
        var status = 200
        var body = data
        var headers = ["Content-Length": "\(data.count)"]
        if let range = request.value(forHTTPHeaderField: "Range")?.split(separator: "=").last {
            let bounds = range.split(separator: "-", omittingEmptySubsequences: false)
            let start = Int(bounds[0])!, end = min(Int(bounds[1]) ?? data.count - 1, data.count - 1)
            body = data.subdata(in: start..<(end + 1))
            status = 206
            headers = ["Content-Range": "bytes \(start)-\(end)/\(data.count)", "Content-Length": "\(body.count)"]
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
final class ShareWithoutSavingTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("mf-share-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        MockQuark.lock.withLock {
            MockQuark.files = ["f1": Data(repeating: 7, count: 5000), "f2": Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0) })]
            MockQuark.requests = []
            MockQuark.refuseLinks = false
        }
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private var share: CloudShareLink {
        CloudShareLink(provider: .quark, url: URL(string: "https://pan.quark.cn/s/abc123")!, shareID: "abc123", accessCode: "Xy12")
    }

    func testClientOpensListsAndLinksAShare() async throws {
        let client = QuarkShareClient(flavor: .quark, cookie: "__pus=a; __puus=b", session: URLSession(configuration: MockQuark.configuration))
        let stoken = try await client.openShare(pwdID: "abc123", passcode: "Xy12")
        let files = try await client.walk(pwdID: "abc123", stoken: stoken)
        XCTAssertEqual(files.map { $0.0.name }, ["A001.mov", "cover.jpg"])
        XCTAssertEqual(files.map(\.1), ["Day 1", ""])
        let links = try await client.links(pwdID: "abc123", stoken: stoken, items: files.map(\.0))
        XCTAssertEqual(links["f2"]?.url.absoluteString, "https://dl.quark.test/f2")
        XCTAssertEqual(links["f2"]?.headers["Cookie"], "__pus=a; __puus=b")
        let api = MockQuark.lock.withLock { MockQuark.requests.filter { $0.url?.host == "drive-pc.quark.cn" } }
        XCTAssertTrue(api.allSatisfy { $0.value(forHTTPHeaderField: "Cookie") == "__pus=a; __puus=b" })
        do {
            _ = try await client.openShare(pwdID: "abc123", passcode: "nope")
            XCTFail("wrong code must fail")
        } catch {
            XCTAssertEqual(error as? QuarkShareClient.ShareError, .api("提取码错误"))
        }
    }

    func testQuarkShareDownloadsWithoutSavingKeepingFolders() async throws {
        let service = CloudService(defaultDirectory: root, historyURL: root.appendingPathComponent("h.json"),
                                   sessionConfiguration: MockQuark.configuration, engineFactory: { nil })
        service.isRotational = { _ in false }
        guard case .queued(let jobs) = try await service.addShare(share, directory: root) else { return XCTFail("not queued") }
        XCTAssertEqual(jobs.count, 2)
        await service.waitUntilIdle()
        let movie = root.appendingPathComponent("Day 1/A001.mov")
        XCTAssertEqual(try Data(contentsOf: movie), MockQuark.files["f2"])
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("cover.jpg")).count, 5000)
        XCTAssertTrue(service.jobs.allSatisfy { $0.state == .completed && $0.provider == .quark }, "\(service.jobs.map { ($0.title, $0.state, $0.error ?? "", $0.filePath ?? "") })")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("cloud-manifest.json").path))
    }

    func testRefusedShareFallsBackToSavingIntoOwnDrive() async throws {
        MockQuark.lock.withLock { MockQuark.refuseLinks = true }
        let service = CloudService(defaultDirectory: root, historyURL: root.appendingPathComponent("h.json"),
                                   sessionConfiguration: MockQuark.configuration, engineFactory: { nil })
        let outcome = try await service.addShare(share, directory: root)
        guard case .saveToOwnDrive(let provider, _, let code, _) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(provider, .quark)
        XCTAssertEqual(code, "Xy12")
        XCTAssertTrue(service.jobs.isEmpty)
        XCTAssertNotNil(service.errorMessage)
    }

    func testWebLoginNeedsTheSessionCookiesOfTheDrive() {
        func cookie(_ name: String, _ domain: String, expires: Date? = nil) -> HTTPCookie {
            var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: "v-\(name)", .domain: domain, .path: "/"]
            if let expires { properties[.expires] = expires }
            return HTTPCookie(properties: properties)!
        }
        XCTAssertNil(CloudWebLogin.cookieHeader([cookie("__pus", ".quark.cn")], for: .quark), "needs __puus too")
        XCTAssertEqual(CloudWebLogin.cookieHeader([cookie("__pus", ".quark.cn"), cookie("__puus", "pan.quark.cn"),
                                                   cookie("other", ".example.com")], for: .quark),
                       "__pus=v-__pus; __puus=v-__puus")
        XCTAssertNil(CloudWebLogin.cookieHeader([cookie("__pus", ".uc.cn"), cookie("__puus", ".uc.cn", expires: Date(timeIntervalSinceNow: -10))],
                                                for: .uc), "expired cookies do not count")
        XCTAssertNil(CloudWebLogin.cookieHeader([cookie("UID", ".115.com"), cookie("CID", ".115.com")], for: .pan115))
        XCTAssertNotNil(CloudWebLogin.cookieHeader([cookie("UID", ".115.com"), cookie("CID", ".115.com"), cookie("SEID", ".115.com")], for: .pan115))
        XCTAssertNil(CloudWebLogin.site(for: .baidu), "Baidu signs in with a token, not a cookie")
    }
}
#endif
