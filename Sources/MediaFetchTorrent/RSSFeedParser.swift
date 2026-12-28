import Foundation

// BitTorrent is Local-profile only; nothing here ships in the Store binary.
#if !MEDIAFETCH_STORE_PROFILE
public struct RSSItem: Codable, Equatable, Hashable, Sendable, Identifiable {
    /// guid, else the torrent link, else the title.
    public var guid: String
    public var title: String
    public var magnet: String?
    /// A `.torrent` file URL (enclosure or link).
    public var torrentURL: String?
    public var pageURL: String?
    public var published: Date?
    public var size: Int64?
    public var id: String { guid }

    public var hasTorrent: Bool { magnet != nil || torrentURL != nil }

    public init(guid: String, title: String, magnet: String? = nil, torrentURL: String? = nil, pageURL: String? = nil,
                published: Date? = nil, size: Int64? = nil) {
        self.guid = guid
        self.title = title
        self.magnet = magnet
        self.torrentURL = torrentURL
        self.pageURL = pageURL
        self.published = published
        self.size = size
    }
}

/// RSS 2.0 and Atom, with the torrent extensions trackers use (enclosure,
/// `torrent:magnetURI`, `nyaa:infoHash`, `contentLength`, …).
public final class RSSFeedParser: NSObject, XMLParserDelegate {
    public struct Feed: Equatable, Sendable {
        public var title: String
        public var items: [RSSItem]
    }

    public enum ParseError: LocalizedError {
        case notAFeed(String)
        public var errorDescription: String? {
            switch self {
            case .notAFeed(let detail): return String(localized: "不是有效的 RSS/Atom 订阅：\(detail)")
            }
        }
    }

    public static func parse(_ data: Data) throws -> Feed {
        let delegate = RSSFeedParser()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.delegate = delegate
        guard parser.parse() || !delegate.items.isEmpty else {
            throw ParseError.notAFeed(parser.parserError?.localizedDescription ?? "")
        }
        guard delegate.sawFeed else { throw ParseError.notAFeed(String(localized: "缺少 rss/feed 根元素")) }
        return Feed(title: delegate.feedTitle.trimmingCharacters(in: .whitespacesAndNewlines), items: delegate.items)
    }

    private var items: [RSSItem] = []
    private var feedTitle = ""
    private var sawFeed = false
    private var current: [String: String]?
    private var currentLinks: [String] = []
    private var enclosure: (url: String, type: String, length: Int64?)?
    private var text = ""

    public func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                       qualifiedName qName: String?, attributes: [String: String] = [:]) {
        let name = elementName.lowercased()
        text = ""
        switch name {
        case "rss", "feed", "rdf:rdf": sawFeed = true
        case "item", "entry":
            current = [:]
            currentLinks = []
            enclosure = nil
        case "enclosure":
            if let url = attributes["url"] {
                let type = attributes["type"] ?? ""
                // Prefer the torrent enclosure when an item has several.
                if enclosure == nil || type.contains("bittorrent") {
                    enclosure = (url, type, attributes["length"].flatMap { Int64($0) })
                }
            }
        case "link":
            // Atom: <link href="…" rel="enclosure" type="application/x-bittorrent"/>
            if current != nil, let href = attributes["href"] {
                if attributes["rel"] == "enclosure" || (attributes["type"] ?? "").contains("bittorrent") {
                    enclosure = (href, attributes["type"] ?? "", attributes["length"].flatMap { Int64($0) })
                } else {
                    currentLinks.append(href)
                }
            }
        default: break
        }
    }

    public func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    public func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        text += String(decoding: CDATABlock, as: UTF8.self)
    }

    public func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = elementName.lowercased()
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        defer { text = "" }
        guard current != nil else {
            if name == "title" && feedTitle.isEmpty { feedTitle = value }
            return
        }
        switch name {
        case "item", "entry":
            if let item = makeItem() { items.append(item) }
            current = nil
        case "link":
            if !value.isEmpty { currentLinks.append(value) }
        default:
            if !value.isEmpty && current?[name] == nil { current?[name] = value }
        }
    }

    private func makeItem() -> RSSItem? {
        guard let fields = current else { return nil }
        let title = fields["title"] ?? ""
        let candidates = currentLinks + [enclosure?.url, fields["torrent:magneturi"], fields["magneturi"], fields["guid"], fields["id"]].compactMap { $0 }
        var magnet = candidates.first { $0.lowercased().hasPrefix("magnet:") }
        if magnet == nil, let hash = fields["nyaa:infohash"] ?? fields["torrent:infohash"] ?? fields["infohash"],
           hash.range(of: "^[0-9a-fA-F]{40}$", options: .regularExpression) != nil {
            magnet = "magnet:?xt=urn:btih:\(hash.lowercased())&dn=\(title.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")"
        }
        let torrentURL = (enclosure.map { [$0.url] } ?? []).first { url in
            url.lowercased().hasPrefix("http") && !(enclosure?.type ?? "").hasPrefix("video") && !(enclosure?.type ?? "").hasPrefix("audio")
        } ?? currentLinks.first { $0.lowercased().hasPrefix("http") && URL(string: $0)?.pathExtension.lowercased() == "torrent" }
        let page = currentLinks.first { $0.lowercased().hasPrefix("http") && $0 != torrentURL } ?? fields["comments"]
        var size: Int64?
        if let length = enclosure?.length, length > 0 { size = length }
        for key in ["contentlength", "torrent:contentlength", "nyaa:size", "size"] where size == nil {
            if let value = fields[key] { size = Int64(value) ?? Self.parseSize(value) }
        }
        let date = (fields["pubdate"] ?? fields["published"] ?? fields["updated"] ?? fields["dc:date"]).flatMap(Self.parseDate)
        let guid = fields["guid"] ?? fields["id"] ?? magnet ?? torrentURL ?? title
        guard !guid.isEmpty, !title.isEmpty || magnet != nil || torrentURL != nil else { return nil }
        return RSSItem(guid: guid, title: title, magnet: magnet, torrentURL: torrentURL, pageURL: page, published: date, size: size)
    }

    /// "1.4 GiB", "700 MB", "3.2GB".
    static func parseSize(_ text: String) -> Int64? {
        let pattern = #"([\d.]+)\s*([KMGT]i?B|B)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let numberRange = Range(match.range(at: 1), in: text), let unitRange = Range(match.range(at: 2), in: text),
              let number = Double(text[numberRange]) else { return nil }
        let unit = text[unitRange].uppercased()
        let base: Double = unit.contains("I") ? 1024 : 1000
        let power: Double = unit.hasPrefix("K") ? 1 : unit.hasPrefix("M") ? 2 : unit.hasPrefix("G") ? 3 : unit.hasPrefix("T") ? 4 : 0
        return Int64(number * pow(base, power))
    }

    static func parseDate(_ text: String) -> Date? {
        let iso = ISO8601DateFormatter()
        if let date = iso.date(from: text) { return date }
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: text) { return date }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for format in ["EEE, dd MMM yyyy HH:mm:ss Z", "EEE, dd MMM yyyy HH:mm:ss zzz", "dd MMM yyyy HH:mm:ss Z", "EEE, dd MMM yyyy HH:mm Z"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return date }
        }
        return nil
    }
}
#endif
