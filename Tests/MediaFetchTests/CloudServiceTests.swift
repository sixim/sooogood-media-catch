import XCTest
@testable import MediaFetchCloud
@testable import MediaFetchCore

#if !MEDIAFETCH_STORE_PROFILE
/// A fake OpenList: the admin/fs API plus `/p/<path>` file serving with ranges.
final class MockOpenList: URLProtocol {
    static let lock = NSLock()
    nonisolated(unsafe) static var files: [String: Data] = [:]
    nonisolated(unsafe) static var storages: [[String: Any]] = []
    nonisolated(unsafe) static var calls: [(path: String, auth: String?, body: [String: Any])] = []
    nonisolated(unsafe) static var expireTokenOnce = false

    static func reset(files: [String: Data]) {
        lock.withLock {
            self.files = files
            storages = [["id": 1, "mount_path": "/百度网盘", "driver": "BaiduNetdisk", "status": "work", "disabled": false,
                         "remark": "", "addition": #"{"refresh_token":"rt-secret","cookie":"BDUSS=abc"}"#]]
            calls = []
            expireTokenOnce = false
        }
    }

    static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockOpenList.self]
        return configuration
    }

    static let base = URL(string: "https://openlist.test")!

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "openlist.test" }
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
        let path = url.path
        let auth = request.value(forHTTPHeaderField: "Authorization")
        let body = self.body
        Self.lock.withLock { Self.calls.append((path, auth, body)) }
        if path == "/ping" { return send(200, Data("pong".utf8)) }
        if path.hasPrefix("/p/") { return serveFile(String(path.dropFirst(2))) }
        if path == "/api/auth/login" {
            guard body["username"] as? String == "admin", body["password"] as? String == "pw" else { return api(400, "password is incorrect") }
            return api(200, data: ["token": "tok-1"])
        }
        guard auth == "tok-1" else { return api(401, "unauthorized") }
        if Self.lock.withLock({ let e = Self.expireTokenOnce; Self.expireTokenOnce = false; return e }) { return api(401, "token expired") }
        switch path {
        case "/api/admin/storage/list":
            api(200, data: ["content": Self.lock.withLock { Self.storages }, "total": 1])
        case "/api/admin/driver/list":
            api(200, data: [
                "BaiduNetdisk": ["additional": [["name": "refresh_token", "type": "string", "required": true]]],
                // Field names as OpenList 4.2.10 reports them.
                "AliyundriveOpen": ["additional": [["name": "refresh_token", "type": "string", "required": true]]],
                "AliyundriveShare": ["additional": [["name": "refresh_token", "type": "string", "required": true],
                                                    ["name": "share_id", "type": "string", "required": true], ["name": "share_pwd", "type": "string"],
                                                    ["name": "root_folder_id", "type": "string", "required": true, "default": "root"]]]
            ])
        case "/api/admin/storage/create":
            Self.lock.withLock {
                Self.storages.append(["id": Self.storages.count + 1, "mount_path": body["mount_path"] ?? "", "driver": body["driver"] ?? "",
                                      "status": "work", "disabled": false, "remark": body["remark"] ?? "", "addition": body["addition"] ?? "{}"])
            }
            api(200, data: ["id": 2])
        case "/api/fs/list":
            let dir = body["path"] as? String ?? "/"
            let prefix = dir.hasSuffix("/") ? dir : dir + "/"
            var names: [String: (Bool, Int)] = [:]
            for (file, data) in Self.lock.withLock({ Self.files }) where file.hasPrefix(prefix) {
                let rest = file.dropFirst(prefix.count)
                if let slash = rest.firstIndex(of: "/") { names[String(rest[..<slash])] = (true, 0) } else { names[String(rest)] = (false, data.count) }
            }
            api(200, data: ["content": names.sorted { $0.key < $1.key }.map { ["name": $0.key, "is_dir": $0.value.0, "size": $0.value.1,
                                                                             "modified": "2026-12-01T10:00:00Z", "sign": ""] }])
        case "/api/fs/get":
            let file = body["path"] as? String ?? ""
            guard let data = Self.lock.withLock({ Self.files[file] }) else { return api(500, "object not found") }
            api(200, data: ["name": (file as NSString).lastPathComponent, "size": data.count, "is_dir": false, "sign": "sig1"])
        default:
            api(404, "no route")
        }
    }

    private func serveFile(_ path: String) {
        guard request.value(forHTTPHeaderField: "Authorization") == "tok-1", URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "sign" })?.value == "sig1",
              let data = Self.lock.withLock({ Self.files[path] }) else { return send(403, Data()) }
        if let range = request.value(forHTTPHeaderField: "Range"), let spec = range.split(separator: "=").last {
            let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
            let start = Int(parts[0])!, end = min(Int(parts[1]) ?? data.count - 1, data.count - 1)
            return send(206, data.subdata(in: start..<(end + 1)), ["Content-Range": "bytes \(start)-\(end)/\(data.count)", "ETag": "\"e\""])
        }
        send(200, data, ["Content-Length": "\(data.count)"])
    }

    private func api(_ code: Int, _ message: String = "success", data: Any = NSNull()) {
        send(200, try! JSONSerialization.data(withJSONObject: ["code": code, "message": message, "data": data]))
    }

    private func send(_ status: Int, _ body: Data, _ headers: [String: String] = [:]) {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
final class CloudServiceTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("mf-cloud-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func client() -> OpenListClient {
        OpenListClient(baseURL: MockOpenList.base, session: URLSession(configuration: MockOpenList.configuration)) { ("admin", "pw") }
    }

    private func service(_ client: OpenListClient? = nil) -> CloudService {
        CloudService(defaultDirectory: root.appendingPathComponent("Downloads"), historyURL: root.appendingPathComponent("history.json"),
                     sessionConfiguration: MockOpenList.configuration, client: client ?? self.client(), engineFactory: { nil })
    }

    private func bytes(_ count: Int, seed: UInt8) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: $0) &+ seed }) }

    func testClientLogsInSendsBareTokenAndRelogsOnExpiry() async throws {
        MockOpenList.reset(files: ["/百度网盘/a.mov": bytes(10, seed: 1)])
        let client = client()
        let storages = try await client.storages()
        XCTAssertEqual(storages.first?.provider, .baidu)
        XCTAssertEqual(storages.first?.isWorking, true)
        MockOpenList.lock.withLock { MockOpenList.expireTokenOnce = true }
        let entries = try await client.list("/百度网盘")
        XCTAssertEqual(entries.map(\.name), ["a.mov"])
        XCTAssertEqual(entries.first?.path, "/百度网盘/a.mov")
        let logins = MockOpenList.lock.withLock { MockOpenList.calls.filter { $0.path == "/api/auth/login" }.count }
        XCTAssertEqual(logins, 2)
        let authorized = MockOpenList.lock.withLock { MockOpenList.calls.filter { $0.path.hasPrefix("/api/admin") }.compactMap(\.auth) }
        XCTAssertEqual(Set(authorized), ["tok-1"], "token must be sent without a Bearer prefix")
    }

    func testDownloadLinkIsSignedAndPercentEncoded() async throws {
        MockOpenList.reset(files: ["/百度网盘/素材 #1.mov": bytes(10, seed: 1)])
        let link = try await client().downloadLink(for: "/百度网盘/素材 #1.mov")
        XCTAssertEqual(link.url.path, "/p/百度网盘/素材 #1.mov")
        XCTAssertTrue(link.url.absoluteString.contains("%E7%B4%A0%E6%9D%90%20%231.mov?sign=sig1"), link.url.absoluteString)
        XCTAssertEqual(link.size, 10)
    }

    func testShareMountUsesCodeAndTheSignedInAccountSession() async throws {
        MockOpenList.reset(files: [:])
        let service = service()
        await service.refreshStorages()
        let share = CloudShareLink(provider: .aliyun, url: URL(string: "https://www.alipan.com/s/AbCdEfGh1")!, shareID: "AbCdEfGh1", accessCode: "x1y2")
        // The share driver reads with the viewer's own refresh token: no Aliyun account yet.
        do {
            _ = try await service.addShare(share)
            XCTFail("needs an Aliyun session")
        } catch let error as OpenListError {
            guard case .missingFields = error else { return XCTFail("\(error)") }
        }
        MockOpenList.lock.withLock {
            MockOpenList.storages.append(["id": 2, "mount_path": "/阿里云盘", "driver": "AliyundriveOpen", "status": "work", "disabled": false,
                                          "remark": "", "addition": #"{"refresh_token":"ali-rt"}"#])
        }
        await service.refreshStorages()
        let outcome = try await service.addShare(share)
        guard case .mounted(let path) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertTrue(path.hasPrefix(OpenListClient.shareRoot))
        let created = try XCTUnwrap(MockOpenList.lock.withLock { MockOpenList.calls.last { $0.path == "/api/admin/storage/create" }?.body })
        XCTAssertEqual(created["driver"] as? String, "AliyundriveShare")
        XCTAssertEqual(created["web_proxy"] as? Bool, true)
        let addition = try XCTUnwrap((created["addition"] as? String).flatMap { try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: String] })
        XCTAssertEqual(addition["share_id"], "AbCdEfGh1")
        XCTAssertEqual(addition["share_pwd"], "x1y2")
        XCTAssertEqual(addition["refresh_token"], "ali-rt")
        XCTAssertEqual(addition["root_folder_id"], "root")
        // The same share again reuses the mount.
        let again = try await service.addShare(share)
        XCTAssertEqual(again, .mounted(path: path))
    }

    func testBaiduShareIsSavedToOwnDriveInsteadOfMounted() async throws {
        MockOpenList.reset(files: [:])
        let service = service()
        await service.refreshStorages()
        let share = try XCTUnwrap(CloudShareLink.parse(URL(string: "https://pan.baidu.com/s/1AbCdEfG?pwd=x1y2")!))
        let outcome = try await service.addShare(share)
        XCTAssertEqual(outcome, .saveToOwnDrive(provider: .baidu, url: share.url, accessCode: "x1y2", accountPath: "/百度网盘"))
        XCTAssertFalse(MockOpenList.lock.withLock { MockOpenList.calls.contains { $0.path == "/api/admin/storage/create" } })
    }

    func testFolderDownloadKeepsStructureAndWritesOneManifest() async throws {
        let a = bytes(3 * 1024 * 1024, seed: 3), b = bytes(1000, seed: 9)
        MockOpenList.reset(files: ["/百度网盘/项目/A001.braw": a, "/百度网盘/项目/音频/mix.wav": b])
        let service = service()
        await service.refreshStorages()
        let folder = try await service.list("/百度网盘")
        XCTAssertEqual(folder.map(\.name), ["项目"])
        let added = try await service.download(folder)
        XCTAssertEqual(added.count, 2)
        XCTAssertTrue(added.allSatisfy { $0.provider == .baidu })
        await service.waitUntilIdle()
        XCTAssertEqual(service.jobs.map(\.state), [.completed, .completed], "\(service.jobs.map(\.error))")
        let base = root.appendingPathComponent("Downloads/项目")
        XCTAssertEqual(try Data(contentsOf: base.appendingPathComponent("A001.braw")), a)
        XCTAssertEqual(try Data(contentsOf: base.appendingPathComponent("音频/mix.wav")), b)
        let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: base.appendingPathComponent("cloud-manifest.json"))) as? [String: Any]
        let files = try XCTUnwrap(manifest?["files"] as? [[String: Any]])
        XCTAssertEqual(files.compactMap { $0["relativePath"] as? String }, ["A001.braw", "音频/mix.wav"])
        XCTAssertEqual(files.first?["sha256"] as? String, try ManifestWriter.sha256(base.appendingPathComponent("A001.braw")))
        XCTAssertEqual(manifest?["provider"] as? String, "baidu")
        XCTAssertEqual(CloudService.connections(for: .baidu, preferred: 8), 2)
    }

    func testDropboxShareQueuesADirectDownloadAndHistorySurvivesRestart() async throws {
        MockOpenList.reset(files: [:])
        let first = service()
        first.maxConcurrentJobs = 0
        let share = try XCTUnwrap(CloudShareLink.parse(URL(string: "https://www.dropbox.com/scl/fi/abc/clip.mov?rlkey=k&dl=0")!))
        let outcome = try await first.addShare(share)
        guard case .queued(let jobs) = outcome, case .direct(let url, _) = jobs.first?.source else { return XCTFail("\(outcome)") }
        XCTAssertTrue(url.hasSuffix("dl=1"))
        let cookie = first.addDirect(URL(string: "https://example.test/f.zip")!, referer: "https://example.test/page", headers: ["Cookie": "s=1"])
        try await Task.sleep(nanoseconds: 300_000_000)
        let history = try String(contentsOf: root.appendingPathComponent("history.json"), encoding: .utf8)
        XCTAssertFalse(history.contains("s=1"), "cookies must never be persisted")
        let second = service()
        XCTAssertEqual(second.jobs.count, 2)
        XCTAssertEqual(second.jobs.first?.id, cookie.id)
        XCTAssertEqual(Set(second.jobs.map(\.state)), [.paused])
    }

    func testEngineConfigIsLoopbackOnlyWithoutExtraServers() throws {
        let engine = OpenListEngine(configuration: .init(executable: URL(fileURLWithPath: "/usr/bin/true"), dataDirectory: root,
                                                         credentials: InMemoryOpenListCredentialStore()))
        try Data(#"{"scheme":{"address":"0.0.0.0","http_port":5244},"jwt_secret":"keep","ftp":{"enable":true,"listen":":5221"}}"#.utf8)
            .write(to: root.appendingPathComponent("config.json"))
        try engine.writeConfig(port: 40123)
        let config = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("config.json"))) as? [String: Any])
        let scheme = try XCTUnwrap(config["scheme"] as? [String: Any])
        XCTAssertEqual(scheme["address"] as? String, "127.0.0.1")
        XCTAssertEqual(scheme["http_port"] as? Int, 40123)
        XCTAssertEqual((config["ftp"] as? [String: Any])?["enable"] as? Bool, false)
        XCTAssertEqual((config["s3"] as? [String: Any])?["enable"] as? Bool, false)
        XCTAssertEqual(config["jwt_secret"] as? String, "keep")
        let mode = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("config.json").path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    func testMasksAdminPasswordInEngineLogsInPlace() throws {
        let logs = root.appendingPathComponent("log")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try Data("created admin, password is: s3cret-pw\nok\n".utf8).write(to: root.appendingPathComponent("engine.log"))
        try Data("a s3cret-pw b s3cret-pw\n".utf8).write(to: logs.appendingPathComponent("openlist.log"))
        OpenListEngine.mask("s3cret-pw", inLogsUnder: root)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("engine.log"), encoding: .utf8), "created admin, password is: *********\nok\n")
        XCTAssertEqual(try String(contentsOf: logs.appendingPathComponent("openlist.log"), encoding: .utf8), "a ********* b *********\n")
    }

    /// Runs the real Homebrew engine: `MF_LIVE_OPENLIST=1 swift test --filter testLiveEngine`.
    func testLiveEngineCreatesAdminListsDriversAndMountsLocalFolder() async throws {
        guard ProcessInfo.processInfo.environment["MF_LIVE_OPENLIST"] == "1", let executable = OpenListEngine.findExecutable() else {
            throw XCTSkip("set MF_LIVE_OPENLIST=1 with openlist installed")
        }
        let engine = OpenListEngine(configuration: .init(executable: executable, dataDirectory: root.appendingPathComponent("engine"),
                                                         credentials: InMemoryOpenListCredentialStore()))
        defer { engine.stop() }
        let client = try await engine.start()
        let drivers = try await client.drivers()
        let names = Set(drivers.map(\.name))
        for provider in CloudProvider.allCases {
            XCTAssertFalse(Set(provider.accountDrivers).isDisjoint(with: names), "\(provider) has no account driver")
            for share in provider.shareDrivers { XCTAssertTrue(names.contains(share), "\(provider): \(share) is not a driver") }
        }
        XCTAssertTrue(try XCTUnwrap(drivers.first { $0.name == "BaiduNetdisk" }).fields.contains { $0.name == "download_api" })
        let shared = root.appendingPathComponent("shared/sub")
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        let payload = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        try payload.write(to: shared.appendingPathComponent("clip 1.bin"))
        _ = try await client.createStorage(driver: "Local", mountPath: "/local", addition: ["root_folder_path": .string(root.appendingPathComponent("shared").path)])
        let top = try await client.list("/local")
        XCTAssertEqual(top.map(\.name), ["sub"])
        let files = try await client.list("/local/sub")
        let file = try XCTUnwrap(files.first)
        let link = try await client.downloadLink(for: "/local/sub/\(file.name)")
        let downloaded = try await SegmentedDownload(request: HTTPDownloadRequest(url: link.url, headers: link.headers,
                                                                                   destinationDirectory: root.appendingPathComponent("out"),
                                                                                   connections: 3)).start()
        XCTAssertEqual(try Data(contentsOf: downloaded), payload)
        let log = try String(contentsOf: root.appendingPathComponent("engine/engine.log"), encoding: .utf8)
        XCTAssertFalse(log.contains("initial password is: ") && !log.contains("initial password is: *"), "admin password must be masked")
    }

    func testShareFieldsFollowRealDriverNames() throws {
        func field(_ name: String, _ type: String = "string", required: Bool = false, options: [String] = [], defaultValue: String = "") -> OpenListDriverField {
            OpenListDriverField(.object(["name": .string(name), "type": .string(type), "default": .string(defaultValue),
                                         "options": .string(options.joined(separator: ",")), "required": .bool(required)]))
        }
        let lanzou = OpenListDriver(name: "Lanzou", fields: [field("type", "select", options: ["account", "cookie", "url"], defaultValue: "cookie"),
                                                             field("account"), field("password"), field("share_password"),
                                                             field("shareUrl", required: true), field("root_folder_id", required: true, defaultValue: "-1")])
        let share = try XCTUnwrap(CloudShareLink.parse(URL(string: "https://wwi.lanzoui.com/iAbc123?pwd=7x9k")!))
        let (addition, missing) = OpenListClient.shareAddition(for: share, driver: lanzou, accounts: [])
        XCTAssertEqual(missing, [])
        XCTAssertEqual(addition["type"], "url")
        XCTAssertEqual(addition["shareUrl"], .string(share.url.absoluteString))
        XCTAssertEqual(addition["share_password"], "7x9k")
        XCTAssertNil(addition["password"], "the access code must not land in the account password")

        let onedrive = OpenListDriver(name: "Onedrive Sharelink", fields: [field("url", required: true), field("password")])
        let od = CloudShareLink(provider: .oneDrive, url: URL(string: "https://1drv.ms/f/s!abc")!, shareID: "abc", accessCode: "pw1")
        XCTAssertEqual(OpenListClient.shareAddition(for: od, driver: onedrive, accounts: []).addition["password"], "pw1")

        XCTAssertEqual(OpenListClient.lockedValues(forDriver: "BaiduNetdisk"), ["download_api": "official"])
        XCTAssertTrue(OpenListClient.isHiddenAccountField(field("custom_crack_ua"), driver: "BaiduNetdisk"))
        XCTAssertTrue(CloudProvider.baidu.savesShareToOwnDrive)
        XCTAssertTrue(CloudProvider.quark.savesShareToOwnDrive)
        XCTAssertFalse(CloudProvider.aliyun.savesShareToOwnDrive)
        XCTAssertFalse(CloudProvider.dropbox.savesShareToOwnDrive)
    }

    func testRedactsSignedQueries() {
        XCTAssertEqual(CloudManifestWriter.redacted("https://u:p@cdn.test/a.zip?token=secret"), "https://cdn.test/a.zip")
    }
}
#endif
