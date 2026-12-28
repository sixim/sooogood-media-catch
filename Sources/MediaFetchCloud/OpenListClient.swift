import Foundation
import MediaFetchCore

#if !MEDIAFETCH_STORE_PROFILE
public enum OpenListError: LocalizedError, Equatable {
    case engineMissing
    case notRunning(String)
    case api(code: Int, message: String)
    case badResponse
    case missingFields([String])
    case unsupported(String)

    public var errorDescription: String? {
        switch self {
        case .engineMissing: return String(localized: "未安装 OpenList。请执行：brew install openlist")
        case .notRunning(let detail): return String(localized: "网盘引擎没有启动：\(detail)")
        case .api(_, let message): return String(localized: "网盘引擎返回错误：\(message)")
        case .badResponse: return String(localized: "网盘引擎返回了无法读取的内容")
        case .missingFields(let names): return String(localized: "还需要填写：\(names.joined(separator: "、"))")
        case .unsupported(let what): return String(localized: "当前网盘引擎不支持：\(what)")
        }
    }
}

/// One input field of an OpenList driver, as the engine describes it.
public struct OpenListDriverField: Equatable, Sendable, Identifiable {
    public let name: String
    public let type: String
    public let defaultValue: String
    public let options: [String]
    public let required: Bool
    public let help: String
    public var id: String { name }

    /// Credentials are typed into a secure field and never shown again.
    public var isSecret: Bool {
        let lowered = name.lowercased()
        return ["cookie", "token", "password", "secret", "bduss", "key"].contains { lowered.contains($0) }
            && !lowered.contains("share") && !["pwd", "share_pwd"].contains(lowered)
    }

    init(_ json: JSONValue) {
        name = json["name"]?.stringValue ?? ""
        type = json["type"]?.stringValue ?? "string"
        defaultValue = json["default"]?.stringValue ?? json["default"].map { value in
            if case .bool(let flag) = value { return flag ? "true" : "false" }
            if case .number(let number) = value { return number.rounded() == number ? String(Int(number)) : String(number) }
            return ""
        } ?? ""
        options = (json["options"]?.stringValue ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        required = json["required"]?.boolValue ?? false
        help = json["help"]?.stringValue ?? ""
    }
}

public struct OpenListDriver: Equatable, Sendable, Identifiable {
    public let name: String
    public let fields: [OpenListDriverField]
    public var id: String { name }
}

public struct OpenListStorage: Equatable, Sendable, Identifiable {
    public let id: Int
    public let mountPath: String
    public let driver: String
    public let status: String
    public let disabled: Bool
    public let remark: String
    /// Driver settings; may hold credentials, so it is never logged or shown.
    let addition: [String: JSONValue]

    public var isWorking: Bool { status.lowercased() == "work" && !disabled }
    public var provider: CloudProvider? {
        CloudProvider.allCases.first { $0.accountDrivers.contains(driver) || $0.shareDrivers.contains(driver) }
    }
    public var isShareMount: Bool { CloudProvider.allCases.contains { $0.shareDrivers.contains(driver) } && mountPath.hasPrefix(OpenListClient.shareRoot) }
}

public struct OpenListEntry: Equatable, Sendable, Identifiable, Hashable {
    public let name: String
    public let path: String
    public let size: Int64
    public let isDirectory: Bool
    public let modified: Date?
    public let sign: String?
    public var id: String { path }
}

/// Talks to a local OpenList over its HTTP API. All calls go to 127.0.0.1.
public final class OpenListClient: @unchecked Sendable {
    public static let shareRoot = "/Sooogood 分享"

    public let baseURL: URL
    private let session: URLSession
    private let lock = NSLock()
    private var token: String?
    private let credentials: @Sendable () -> (username: String, password: String)?

    public init(baseURL: URL, session: URLSession = .shared, credentials: @escaping @Sendable () -> (username: String, password: String)?) {
        self.baseURL = baseURL
        self.session = session
        self.credentials = credentials
    }

    // MARK: Transport

    private func call(_ method: String, _ path: String, query: [URLQueryItem] = [], body: JSONValue? = nil,
                      authorized: Bool = true, retryLogin: Bool = true) async throws -> JSONValue {
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query }
        var request = URLRequest(url: components.url!, timeoutInterval: 60)
        request.httpMethod = method
        if let body {
            request.httpBody = try JSONEncoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if authorized { request.setValue(try await currentToken(), forHTTPHeaderField: "Authorization") }
        let data: Data
        do { (data, _) = try await session.data(for: request) }
        catch { throw OpenListError.notRunning(error.localizedDescription) }
        guard let json = try? JSONDecoder().decode(JSONValue.self, from: data) else { throw OpenListError.badResponse }
        let code = json["code"]?.intValue ?? 0
        if code == 401, authorized, retryLogin {
            lock.withLock { token = nil }
            return try await call(method, path, query: query, body: body, authorized: true, retryLogin: false)
        }
        guard code == 200 else { throw OpenListError.api(code: code, message: json["message"]?.stringValue ?? "\(code)") }
        return json["data"] ?? .null
    }

    private func currentToken() async throws -> String {
        if let token = lock.withLock({ token }) { return token }
        guard let credentials = credentials() else { throw OpenListError.notRunning(String(localized: "缺少管理员凭据")) }
        let data = try await call("POST", "api/auth/login",
                                  body: ["username": .string(credentials.username), "password": .string(credentials.password)],
                                  authorized: false)
        guard let token = data["token"]?.stringValue else { throw OpenListError.badResponse }
        lock.withLock { self.token = token }
        return token
    }

    public func ping() async -> Bool {
        var request = URLRequest(url: baseURL.appendingPathComponent("ping"), timeoutInterval: 2)
        request.httpMethod = "GET"
        guard let (data, response) = try? await session.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200 && String(decoding: data, as: UTF8.self).contains("pong")
    }

    // MARK: Drivers & storages

    public func drivers() async throws -> [OpenListDriver] {
        let data = try await call("GET", "api/admin/driver/list")
        guard let object = data.objectValue else { throw OpenListError.badResponse }
        return object.map { name, info in
            let additional = info["additional"]?.arrayValue ?? []
            return OpenListDriver(name: name, fields: additional.map(OpenListDriverField.init).filter { !$0.name.isEmpty })
        }.sorted { $0.name < $1.name }
    }

    public func storages() async throws -> [OpenListStorage] {
        let data = try await call("GET", "api/admin/storage/list", query: [.init(name: "page", value: "1"), .init(name: "per_page", value: "500")])
        return (data["content"]?.arrayValue ?? []).compactMap { item in
            guard let id = item["id"]?.intValue, let mount = item["mount_path"]?.stringValue else { return nil }
            let addition = item["addition"]?.stringValue.flatMap { try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }?.objectValue ?? [:]
            return OpenListStorage(id: id, mountPath: mount, driver: item["driver"]?.stringValue ?? "",
                                   status: item["status"]?.stringValue ?? "", disabled: item["disabled"]?.boolValue ?? false,
                                   remark: item["remark"]?.stringValue ?? "", addition: addition)
        }.sorted { $0.mountPath < $1.mountPath }
    }

    /// Mounts a drive. Downloads always go through the local engine (web
    /// proxy), so provider headers and signatures are handled in one place.
    @discardableResult
    public func createStorage(driver: String, mountPath: String, addition: [String: JSONValue], remark: String = "") async throws -> Int {
        let additionText = String(decoding: try JSONEncoder().encode(JSONValue.object(addition)), as: UTF8.self)
        let data = try await call("POST", "api/admin/storage/create", body: [
            "mount_path": .string(mountPath), "driver": .string(driver), "order": 0, "remark": .string(remark),
            "cache_expiration": 30, "web_proxy": true, "webdav_policy": "native_proxy", "down_proxy_url": "",
            "extract_folder": "", "enable_sign": false, "order_by": "name", "order_direction": "asc",
            "addition": .string(additionText)
        ])
        return data["id"]?.intValue ?? 0
    }

    public func deleteStorage(id: Int) async throws {
        _ = try await call("POST", "api/admin/storage/delete", query: [.init(name: "id", value: String(id))])
    }

    // MARK: Files

    public func list(_ path: String, refresh: Bool = false, password: String = "") async throws -> [OpenListEntry] {
        let data = try await call("POST", "api/fs/list", body: [
            "path": .string(path), "password": .string(password), "page": 1, "per_page": 0, "refresh": .bool(refresh)
        ])
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        return (data["content"]?.arrayValue ?? []).compactMap { item in
            guard let name = item["name"]?.stringValue else { return nil }
            let modified = item["modified"]?.stringValue.flatMap { formatter.date(from: $0) ?? plain.date(from: $0) }
            return OpenListEntry(name: name, path: Self.join(path, name), size: Int64(item["size"]?.doubleValue ?? 0),
                                 isDirectory: item["is_dir"]?.boolValue ?? false, modified: modified,
                                 sign: item["sign"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 })
        }
    }

    /// A URL that serves the file through the local engine, freshly signed.
    public func downloadLink(for path: String, password: String = "") async throws -> (url: URL, headers: [String: String], size: Int64) {
        let data = try await call("POST", "api/fs/get", body: ["path": .string(path), "password": .string(password)])
        let sign = data["sign"]?.stringValue ?? ""
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        components.percentEncodedPath = "/p" + path.split(separator: "/").map { Self.encodePathComponent(String($0)) }.map { "/" + $0 }.joined()
        if !sign.isEmpty { components.queryItems = [.init(name: "sign", value: sign)] }
        guard let url = components.url else { throw OpenListError.badResponse }
        return (url, ["Authorization": try await currentToken()], Int64(data["size"]?.doubleValue ?? 0))
    }

    /// Every file under `path`, depth first, with paths relative to `path`.
    public func walk(_ path: String, limit: Int = 20_000) async throws -> [(entry: OpenListEntry, relative: String)] {
        var result: [(OpenListEntry, String)] = []
        var pending: [(String, String)] = [(path, "")]
        while let (current, prefix) = pending.popLast() {
            for entry in try await list(current) {
                let relative = prefix.isEmpty ? entry.name : prefix + "/" + entry.name
                if entry.isDirectory { pending.append((entry.path, relative)) } else { result.append((entry, relative)) }
                if result.count >= limit { return result }
            }
        }
        return result.sorted { $0.1 < $1.1 }
    }

    // MARK: Offline download (cloud-side)

    /// Tools the engine can hand a link to: the cloud drives' own downloaders
    /// (115, PikPak, Thunder…) fetch magnets on their servers.
    public func offlineDownloadTools() async throws -> [String] {
        let data = try await call("GET", "api/public/offline_download_tools", authorized: false)
        return (data.arrayValue ?? []).compactMap(\.stringValue)
    }

    public func addOfflineDownload(urls: [String], to path: String, tool: String) async throws {
        _ = try await call("POST", "api/fs/add_offline_download", body: [
            "urls": .array(urls.map(JSONValue.string)), "path": .string(path), "tool": .string(tool), "delete_policy": "delete_on_upload_succeed"
        ])
    }

    // MARK: Share links

    /// Field values for mounting `share` with `driver`: the share's id and
    /// code, plus login fields copied from an existing account of the same
    /// provider (a share is read with the viewer's own session).
    public static func shareAddition(for share: CloudShareLink, driver: OpenListDriver,
                                     accounts: [OpenListStorage]) -> (addition: [String: JSONValue], missing: [String]) {
        var addition: [String: JSONValue] = [:]
        let account = accounts.first { $0.provider == share.provider && !$0.isShareMount && $0.isWorking }
        let shareSecretFields: Set<String> = ["pwd", "share_pwd", "share_password", "sharepassword", "receive_code", "passcode", "access_code"]
        // A plain "password" is the share's password only when the driver has no
        // share-specific one (OneDrive); otherwise it is the account password (Lanzou).
        let hasShareSecretField = driver.fields.contains { shareSecretFields.contains($0.name.lowercased()) }
        for field in driver.fields {
            let name = field.name.lowercased()
            if name == "type", field.options.contains("url") {
                addition[field.name] = "url" // Lanzou: open by share link, not by account
            } else if ["share_url", "shareurl", "url", "link", "share_link"].contains(name) {
                addition[field.name] = .string(share.url.absoluteString)
            } else if ["surl", "share_id", "shareid", "share_code", "sharekey", "share_key", "pwd_id"].contains(name)
                        || (name == "code" && share.provider == .tianyi) {
                addition[field.name] = .string(share.shareID)
            } else if shareSecretFields.contains(name) || (name == "password" && !hasShareSecretField) {
                if let code = share.accessCode { addition[field.name] = .string(code) }
            } else if let value = account?.addition[field.name], value != .string("") {
                addition[field.name] = value
            } else if !field.defaultValue.isEmpty {
                addition[field.name] = field.type == "bool" ? .bool(field.defaultValue == "true")
                    : field.type == "number" ? .number(Double(field.defaultValue) ?? 0) : .string(field.defaultValue)
            }
        }
        let missing = driver.fields.filter { $0.required && (addition[$0.name] == nil || addition[$0.name] == .string("")) }.map(\.name)
        return (addition, missing)
    }

    /// Values Sooogood always sets, whatever the form says. Baidu's "crack"
    /// download modes fetch links meant for other clients to get around the
    /// speed limit, which Sooogood does not do.
    public static func lockedValues(forDriver driver: String) -> [String: String] {
        driver == "BaiduNetdisk" ? ["download_api": "official"] : [:]
    }

    /// Fields hidden from the account form: locked values and crack settings.
    public static func isHiddenAccountField(_ field: OpenListDriverField, driver: String) -> Bool {
        lockedValues(forDriver: driver)[field.name] != nil || field.name.lowercased().contains("crack")
    }

    static func join(_ path: String, _ name: String) -> String {
        path.hasSuffix("/") ? path + name : path + "/" + name
    }

    static func encodePathComponent(_ value: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#[]@!$&'()*+,;=%")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}
#endif
