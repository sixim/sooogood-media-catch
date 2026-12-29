import Foundation
import MediaFetchCore

#if !MEDIAFETCH_STORE_PROFILE
/// Quark and UC share links downloaded without saving them into the user's
/// own drive (免转存). Both drives run the same share API: open the share
/// (stoken), list it, then ask for download links of the shared files with
/// their share tokens. Uses the viewer's own signed-in cookie when there is
/// one; without it the drive may still answer, with a guest's quota.
/// Download speed stays whatever the drive gives this account.
public struct QuarkShareClient: Sendable {
    public enum Flavor: Sendable, Equatable {
        case quark, uc

        var apiBase: URL {
            URL(string: self == .quark ? "https://drive-pc.quark.cn" : "https://pc-api.uc.cn")!
        }
        var pr: String { self == .quark ? "ucpro" : "UCBrowser" }
        var clientVersion: String { self == .quark ? "3.14.2" : "1.8.8" }
        var site: String { self == .quark ? "https://pan.quark.cn" : "https://drive.uc.cn" }
        /// The drive's desktop client; its file servers expect the same agent
        /// on the download as on the link request.
        var userAgent: String {
            switch self {
            case .quark:
                return "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) quark-cloud-drive/3.14.2 Chrome/112.0.5615.165 Electron/24.1.3.8 Safari/537.36 Channel/pckk_other_ch"
            case .uc:
                return "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) uc-cloud-drive/2.5.20 Chrome/100.0.4896.160 Electron/18.3.5.4-b478491100 Safari/537.36 Channel/ucpan_other_ch"
            }
        }

        public init?(_ provider: CloudProvider) {
            switch provider {
            case .quark: self = .quark
            case .uc: self = .uc
            default: return nil
            }
        }
    }

    public struct Item: Equatable, Sendable {
        public var fid: String
        public var name: String
        public var size: Int64
        public var isDirectory: Bool
        public var token: String
    }

    public struct Link: Equatable, Sendable {
        public var url: URL
        public var headers: [String: String]
    }

    public enum ShareError: LocalizedError, Equatable {
        case api(String)
        case noLink(String)

        public var errorDescription: String? {
            switch self {
            case .api(let message): return String(localized: "网盘返回：\(message)")
            case .noLink(let name): return String(localized: "网盘没有给出「\(name)」的下载链接")
            }
        }
    }

    public let flavor: Flavor
    public let cookie: String?
    let session: URLSession

    public init(flavor: Flavor, cookie: String?, session: URLSession = .shared) {
        self.flavor = flavor
        self.cookie = cookie.flatMap { $0.isEmpty ? nil : $0 }
        self.session = session
    }

    /// What the file GET needs: the same client, page and session as the link.
    public var downloadHeaders: [String: String] {
        var headers = ["User-Agent": flavor.userAgent, "Referer": flavor.site + "/", "Origin": flavor.site]
        if let cookie { headers["Cookie"] = cookie }
        return headers
    }

    // MARK: Calls

    public func openShare(pwdID: String, passcode: String?) async throws -> String {
        let data = try await call("POST", "/1/clouddrive/share/sharepage/token", query: [:],
                                  body: ["pwd_id": pwdID, "passcode": passcode ?? ""])
        guard let token = (data as? [String: Any])?["stoken"] as? String, !token.isEmpty else {
            throw ShareError.api(String(localized: "分享打不开（可能已失效或提取码不对）"))
        }
        return token
    }

    public func list(pwdID: String, stoken: String, folder: String = "0") async throws -> [Item] {
        var items: [Item] = []
        var page = 1
        while page <= 200 {
            let query = ["pwd_id": pwdID, "stoken": stoken, "pdir_fid": folder, "force": "0", "_page": "\(page)", "_size": "50",
                         "_fetch_banner": "0", "_fetch_share": "0", "_fetch_total": "1", "_sort": "file_type:asc,updated_at:desc",
                         "ver": "2", "fetch_share_full_path": "0"]
            let (data, metadata): (Any?, [String: Any]?)
            if flavor == .quark {
                (data, metadata) = try await callWithMetadata("GET", "/1/clouddrive/share/sharepage/detail", query: query, body: nil)
            } else {
                // UC takes the same parameters in the query and the body.
                var body: [String: Any] = query
                body["_page"] = page
                body["_size"] = 50
                (data, metadata) = try await callWithMetadata("POST", "/1/clouddrive/share/sharepage/v2/detail", query: query, body: body)
            }
            let list = ((data as? [String: Any])?["list"] as? [[String: Any]]) ?? []
            if list.isEmpty { break }
            items += list.compactMap(Self.item)
            if let total = Self.int(metadata?["_total"]), items.count >= total { break }
            page += 1
        }
        return items
    }

    /// Every file below `folder`, with its folder path relative to it.
    public func walk(pwdID: String, stoken: String, folder: String = "0", prefix: String = "") async throws -> [(Item, String)] {
        var files: [(Item, String)] = []
        for item in try await list(pwdID: pwdID, stoken: stoken, folder: folder) {
            if item.isDirectory {
                let path = prefix.isEmpty ? item.name : prefix + "/" + item.name
                files += try await walk(pwdID: pwdID, stoken: stoken, folder: item.fid, prefix: path)
            } else {
                files.append((item, prefix))
            }
        }
        return files
    }

    /// Download links without saving. The links are short-lived (minutes);
    /// the downloader asks again when one expires.
    public func links(pwdID: String, stoken: String, items: [Item]) async throws -> [String: Link] {
        let body: [String: Any] = ["fids": items.map(\.fid), "fids_token": items.map(\.token), "pwd_id": pwdID, "stoken": stoken]
        var query = ["sys": "win32", "ve": flavor.clientVersion]
        if flavor == .quark { query["entry"] = "ft" }
        let data = try await call("POST", "/1/clouddrive/file/download", query: query, body: body)
        let list = (data as? [[String: Any]]) ?? ((data as? [String: Any])?["list"] as? [[String: Any]]) ?? []
        var links: [String: Link] = [:]
        for entry in list {
            guard let fid = entry["fid"] as? String, let text = entry["download_url"] as? String, let url = URL(string: text) else { continue }
            links[fid] = Link(url: url, headers: downloadHeaders)
        }
        return links
    }

    public func link(pwdID: String, passcode: String?, item: Item) async throws -> Link {
        let stoken = try await openShare(pwdID: pwdID, passcode: passcode)
        guard let link = try await links(pwdID: pwdID, stoken: stoken, items: [item])[item.fid] else { throw ShareError.noLink(item.name) }
        return link
    }

    // MARK: Plumbing

    private func call(_ method: String, _ path: String, query: [String: String], body: Any?) async throws -> Any? {
        try await callWithMetadata(method, path, query: query, body: body).0
    }

    private func callWithMetadata(_ method: String, _ path: String, query: [String: String],
                                  body: Any?) async throws -> (Any?, [String: Any]?) {
        var components = URLComponents(url: flavor.apiBase.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "pr", value: flavor.pr), URLQueryItem(name: "fr", value: "pc")]
            + query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        var request = URLRequest(url: components.url!, timeoutInterval: 30)
        request.httpMethod = method
        request.setValue(flavor.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(flavor.site + "/", forHTTPHeaderField: "Referer")
        request.setValue(flavor.site, forHTTPHeaderField: "Origin")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        if let cookie {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
            if flavor == .uc, let csrf = Self.cookieValue("ctoken", in: cookie) { request.setValue(csrf, forHTTPHeaderField: "x-csrf-token") }
        }
        if let body {
            request.setValue("application/json;charset=UTF-8", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await session.data(for: request)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw ShareError.api(status == 200 ? String(localized: "登录已过期，请重新登录") : "HTTP \(status)")
        }
        let status = Self.int(object["status"]) ?? 200
        let code = Self.int(object["code"]) ?? 0
        guard status == 200 && code == 0 else {
            throw ShareError.api((object["message"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "code \(code)")
        }
        return (object["data"], object["metadata"] as? [String: Any])
    }

    static func item(_ entry: [String: Any]) -> Item? {
        guard let fid = entry["fid"] as? String, let name = entry["file_name"] as? String else { return nil }
        let isDirectory = (entry["dir"] as? Bool) ?? (entry["is_dir"] as? Bool) ?? (int(entry["file_type"]) == 0)
        let token = (entry["share_fid_token"] as? String) ?? (entry["fid_token"] as? String) ?? ""
        return Item(fid: fid, name: name, size: Int64(int(entry["size"]) ?? 0), isDirectory: isDirectory, token: token)
    }

    static func int(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? Double { return Int(value) }
        if let value = value as? String { return Int(value) }
        return nil
    }

    static func cookieValue(_ name: String, in header: String) -> String? {
        for part in header.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if pair.count == 2, pair[0] == name { return pair[1] }
        }
        return nil
    }
}
#endif
