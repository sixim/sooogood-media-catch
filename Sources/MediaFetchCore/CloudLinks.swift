import Foundation

/// Cloud drives Sooogood recognises in pasted text. Raw values are stable
/// (persisted in history and manifests).
public enum CloudProvider: String, Codable, CaseIterable, Sendable {
    case baidu, quark, uc, aliyun, thunder, pan115, pan123, tianyi, lanzou, pikpak
    case dropbox, googleDrive, oneDrive, mega, terabox

    public var displayName: String {
        switch self {
        case .baidu: return String(localized: "百度网盘")
        case .quark: return String(localized: "夸克网盘")
        case .uc: return String(localized: "UC 网盘")
        case .aliyun: return String(localized: "阿里云盘")
        case .thunder: return String(localized: "迅雷云盘")
        case .pan115: return "115"
        case .pan123: return String(localized: "123 云盘")
        case .tianyi: return String(localized: "天翼云盘")
        case .lanzou: return String(localized: "蓝奏云")
        case .pikpak: return "PikPak"
        case .dropbox: return "Dropbox"
        case .googleDrive: return "Google Drive"
        case .oneDrive: return "OneDrive"
        case .mega: return "MEGA"
        case .terabox: return "TeraBox"
        }
    }

    /// OpenList driver names for the account (own drive) and, where one
    /// exists, for mounting someone else's share. Checked against the running
    /// engine's driver list before use, so a renamed driver degrades to "not
    /// supported" instead of a broken mount.
    public var accountDrivers: [String] {
        switch self {
        case .baidu: return ["BaiduNetdisk"]
        case .quark: return ["Quark", "QuarkTV"]
        case .uc: return ["UC", "UCTV"]
        case .aliyun: return ["AliyundriveOpen"]
        case .thunder: return ["Thunder", "ThunderX", "ThunderExpert"]
        case .pan115: return ["115 Cloud", "115 Open"]
        case .pan123: return ["123Pan", "123 Open"]
        case .tianyi: return ["189CloudPC", "189Cloud"]
        case .lanzou: return ["Lanzou"]
        case .pikpak: return ["PikPak"]
        case .dropbox: return ["Dropbox"]
        case .googleDrive: return ["GoogleDrive"]
        case .oneDrive: return ["Onedrive", "OnedriveAPP"]
        case .mega: return ["Mega_nz"]
        case .terabox: return ["Terabox"]
        }
    }

    /// Checked against OpenList 4.2.10's driver list: Baidu, Quark, UC,
    /// Thunder, Tianyi and TeraBox have no share driver there, so their share
    /// links are saved to the user's own drive first (see `savesShareToOwnDrive`).
    public var shareDrivers: [String] {
        switch self {
        case .aliyun: return ["AliyundriveShare"]
        case .pan115: return ["115 Share"]
        case .pan123: return ["123PanShare"]
        case .lanzou: return ["Lanzou"]
        case .pikpak: return ["PikPakShare"]
        case .oneDrive: return ["Onedrive Sharelink"]
        case .baidu, .quark, .uc, .thunder, .tianyi, .terabox, .dropbox, .googleDrive, .mega: return []
        }
    }

    /// OpenList's own page on how to get this drive's sign-in credential.
    public var signInGuide: URL {
        let slug: String
        switch self {
        case .baidu: slug = "baidu"
        case .quark: slug = "quark"
        case .uc: slug = "uc"
        case .aliyun: slug = "aliyundrive_open"
        case .thunder: slug = "thunder"
        case .pan115: slug = "115"
        case .pan123: slug = "123_open"
        case .tianyi: slug = "189"
        case .lanzou: slug = "lanzou"
        case .pikpak: slug = "pikpak"
        case .dropbox: slug = "dropbox"
        case .googleDrive: slug = "google_drive"
        case .oneDrive: slug = "onedrive"
        case .mega: slug = "mega"
        case .terabox: slug = "terabox"
        }
        return URL(string: "https://doc.oplist.org/guide/drivers/\(slug)")!
    }

    /// How the credential is obtained, in one line for the account form.
    public var signInHint: String {
        switch self {
        case .baidu: return String(localized: "Refresh Token：在 OpenList 的授权页（api.oplist.org）登录百度后取得。")
        case .aliyun: return String(localized: "Refresh Token：在 OpenList 的授权页（api.oplist.org）扫码登录阿里云盘后取得。")
        case .googleDrive, .oneDrive, .dropbox: return String(localized: "Refresh Token：在 OpenList 的授权页（api.oplist.org）登录后取得。")
        case .quark, .uc, .pan115, .terabox, .tianyi: return String(localized: "Cookie：在浏览器登录网盘网页版，打开开发者工具 › 网络，复制请求里的 Cookie。")
        case .pan123: return String(localized: "client_id / client_secret：在 123 云盘开放平台申请。")
        case .pikpak, .mega, .lanzou, .thunder: return String(localized: "账号和密码（迅雷还需要按说明取得 creditkey）。")
        }
    }

    /// Share links that can only be opened by saving them into the user's
    /// own drive on the provider's page (保存到网盘), then browsing the account.
    public var savesShareToOwnDrive: Bool { shareDrivers.isEmpty && !downloadsShareLinksDirectly }

    /// Dropbox share links are served by Dropbox itself as a plain download
    /// (`dl=1`), so they need no account and no engine.
    public var downloadsShareLinksDirectly: Bool { self == .dropbox }
}

/// A share link (分享链接) of a cloud drive, with its access code (提取码) if
/// the pasted text carried one.
public struct CloudShareLink: Codable, Equatable, Hashable, Sendable {
    public let provider: CloudProvider
    public let url: URL
    /// The provider's share identifier (Baidu `surl`, Quark `pwd_id`, …).
    public let shareID: String
    public var accessCode: String?

    public init(provider: CloudProvider, url: URL, shareID: String, accessCode: String? = nil) {
        self.provider = provider
        self.url = url
        self.shareID = shareID
        self.accessCode = accessCode
    }

    /// Recognises a share link; nil for anything else (including a drive's
    /// own home page).
    public static func parse(_ url: URL) -> CloudShareLink? {
        guard let host = url.host?.lowercased() else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func item(_ names: String...) -> String? {
            query.first { names.contains($0.name.lowercased()) }?.value.flatMap { $0.isEmpty ? nil : $0 }
        }
        func after(_ marker: String) -> String? {
            guard let index = parts.firstIndex(of: marker), index + 1 < parts.count else { return nil }
            return parts[index + 1]
        }
        func matches(_ domain: String) -> Bool { host == domain || host.hasSuffix("." + domain) }
        let code = item("pwd", "password", "code", "passcode")
        let link: (CloudProvider, String)?
        if matches("pan.baidu.com") || matches("yun.baidu.com") {
            if let id = after("s") {
                link = (.baidu, id)
            } else if let surl = item("surl") {
                link = (.baidu, "1" + surl)
            } else { link = nil }
        } else if matches("pan.quark.cn") {
            link = after("s").map { (.quark, $0) }
        } else if matches("drive.uc.cn") || matches("fast.uc.cn") {
            link = after("s").map { (.uc, $0) }
        } else if matches("aliyundrive.com") || matches("alipan.com") {
            link = after("s").map { (.aliyun, $0) }
        } else if matches("pan.xunlei.com") {
            link = after("s").map { (.thunder, $0) }
        } else if matches("115.com") || matches("115cdn.com") || matches("anxia.com") {
            link = after("s").map { (.pan115, $0) }
        } else if matches("123pan.com") || matches("123pan.cn") || matches("123684.com") || matches("123865.com") || matches("123912.com") {
            link = after("s").map { (.pan123, $0) }
        } else if matches("cloud.189.cn") {
            if let id = after("t") { link = (.tianyi, id) }
            else if let id = item("code") { link = (.tianyi, id) }
            else { link = nil }
        } else if host.contains("lanzou") || matches("ilanzou.com") {
            link = parts.first.map { (.lanzou, $0) }
        } else if matches("mypikpak.com") {
            link = after("s").map { (.pikpak, $0) }
        } else if matches("dropbox.com") {
            let shared = parts.first.map { ["s", "sh", "scl"].contains($0) } ?? false
            link = shared ? (.dropbox, parts.dropFirst().joined(separator: "/")) : nil
        } else if matches("drive.google.com") {
            if let id = after("d") ?? after("folders") ?? item("id") { link = (.googleDrive, id) } else { link = nil }
        } else if host == "1drv.ms" || (matches("onedrive.live.com") && (item("resid", "id") != nil || parts.contains("redir"))) {
            link = (.oneDrive, url.absoluteString)
        } else if matches("mega.nz") || matches("mega.io") {
            let shared = parts.first.map { ["file", "folder"].contains($0) } ?? false
            link = shared ? (.mega, parts.dropFirst().joined(separator: "/")) : nil
        } else if matches("terabox.com") || matches("1024terabox.com") || matches("teraboxapp.com") {
            link = after("s").map { (.terabox, $0) }
        } else {
            link = nil
        }
        guard let (provider, id) = link, !id.isEmpty else { return nil }
        return CloudShareLink(provider: provider, url: url, shareID: id, accessCode: code)
    }

    /// The URL Dropbox serves as a file (or a zip, for a shared folder).
    public var directDownloadURL: URL? {
        guard provider == .dropbox, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        var items = (components.queryItems ?? []).filter { $0.name != "dl" && $0.name != "raw" }
        items.append(URLQueryItem(name: "dl", value: "1"))
        components.queryItems = items
        return components.url
    }
}

public enum CloudShareText {
    /// The access code written next to a share link in share text, e.g.
    /// `链接: https://pan.baidu.com/s/1abc 提取码: x1y2` or `密码：abcd`.
    public static func accessCode(in text: String) -> String? {
        let pattern = #"(?:提取码|提取碼|访问码|訪問碼|密码|密碼|pwd|code|password|passcode)\s*[:：=]?\s*([A-Za-z0-9]{4,8})\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        for match in regex.matches(in: text, range: range) {
            guard let codeRange = Range(match.range(at: 1), in: text) else { continue }
            // Skip codes inside a URL (…?pwd=abcd is read from the URL itself):
            // the text between the last whitespace and the match is part of a link.
            let start = Range(match.range, in: text)!.lowerBound
            let tokenStart = text[..<start].lastIndex(where: \.isWhitespace).map { text.index(after: $0) } ?? text.startIndex
            if text[tokenStart..<start].contains("://") { continue }
            return String(text[codeRange])
        }
        return nil
    }
}

/// Plain file URLs a download manager should take instead of the media
/// engine: archives, installers, disk images, documents and raw media files.
public enum DirectFileLink {
    public static let extensions: Set<String> = [
        "zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz", "zst", "dmg", "pkg", "iso", "img", "exe", "msi", "apk", "ipa", "deb", "rpm", "appimage",
        "pdf", "epub", "mobi", "azw3", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "psd", "ai", "sketch", "fig",
        "c4d", "blend", "fbx", "obj", "abc", "usdz", "exr", "dpx", "braw", "r3d", "ari", "mxf", "cube", "drp", "drfx", "logicx",
        "wav", "aif", "aiff", "flac", "ape", "dsf", "dff", "bin", "safetensors", "ckpt", "gguf", "pth", "onnx"
    ]

    public static func isDirectFile(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else { return false }
        let ext = url.pathExtension.lowercased()
        if extensions.contains(ext) { return true }
        if ext == "gz" || url.lastPathComponent.lowercased().hasSuffix(".tar.gz") { return true }
        return false
    }
}
