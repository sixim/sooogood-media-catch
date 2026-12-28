import Combine
import Foundation
import MediaFetchCore

// BitTorrent is Local-profile only; nothing here ships in the Store binary.
#if !MEDIAFETCH_STORE_PROFILE
public struct RSSFeed: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var url: String
    public var enabled: Bool
    public var intervalMinutes: Int
    public var lastChecked: Date?
    public var lastError: String?

    public init(id: UUID = UUID(), name: String, url: String, enabled: Bool = true, intervalMinutes: Int = 30) {
        self.id = id
        self.name = name
        self.url = url
        self.enabled = enabled
        self.intervalMinutes = max(5, intervalMinutes)
    }
}

/// An auto-download rule, in the spirit of qBittorrent's RSS rules.
public struct RSSRule: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var enabled: Bool
    /// Empty = every feed.
    public var feedIDs: [UUID]
    /// Words that must all appear (or one regex when `useRegex`). Empty = everything.
    public var mustContain: String
    /// Any of these words (or the regex) rejects an item.
    public var mustNotContain: String
    public var useRegex: Bool
    public var minSizeMB: Int?
    public var maxSizeMB: Int?
    /// Downloads each episode once, whichever group or resolution releases it first.
    public var smartEpisodeFilter: Bool
    public var downloadDirectory: String?
    public var sequential: Bool
    public var lastMatch: Date?

    public init(id: UUID = UUID(), name: String, enabled: Bool = true, feedIDs: [UUID] = [], mustContain: String = "",
                mustNotContain: String = "", useRegex: Bool = false, minSizeMB: Int? = nil, maxSizeMB: Int? = nil,
                smartEpisodeFilter: Bool = true, downloadDirectory: String? = nil, sequential: Bool = false) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.feedIDs = feedIDs
        self.mustContain = mustContain
        self.mustNotContain = mustNotContain
        self.useRegex = useRegex
        self.minSizeMB = minSizeMB
        self.maxSizeMB = maxSizeMB
        self.smartEpisodeFilter = smartEpisodeFilter
        self.downloadDirectory = downloadDirectory
        self.sequential = sequential
    }

    public func matches(_ item: RSSItem, feed: UUID) -> Bool {
        guard enabled, item.hasTorrent, feedIDs.isEmpty || feedIDs.contains(feed) else { return false }
        if let size = item.size {
            if let min = minSizeMB, size < Int64(min) * 1_000_000 { return false }
            if let max = maxSizeMB, size > Int64(max) * 1_000_000 { return false }
        }
        let title = item.title
        if useRegex {
            if !mustContain.isEmpty, title.range(of: mustContain, options: [.regularExpression, .caseInsensitive]) == nil { return false }
            if !mustNotContain.isEmpty, title.range(of: mustNotContain, options: [.regularExpression, .caseInsensitive]) != nil { return false }
            return true
        }
        let normalized = title.lowercased()
        // Words separated by spaces must all appear; `|` separates alternatives.
        let required = Self.terms(mustContain)
        if !required.isEmpty && !required.allSatisfy({ group in group.contains { normalized.contains($0) } }) { return false }
        if Self.terms(mustNotContain).flatMap({ $0 }).contains(where: { normalized.contains($0) }) { return false }
        return true
    }

    static func terms(_ text: String) -> [[String]] {
        text.lowercased().split(whereSeparator: \.isWhitespace).map { $0.split(separator: "|").map(String.init).filter { !$0.isEmpty } }
            .filter { !$0.isEmpty }
    }

    public var isValid: Bool {
        guard useRegex else { return true }
        return [mustContain, mustNotContain].allSatisfy { $0.isEmpty || (try? NSRegularExpression(pattern: $0)) != nil }
    }
}

public enum EpisodeKey {
    /// "Show S01E05", "Show 第05集", "[Group] Show - 05 [1080p]" → a stable key
    /// such as "show|s1e5", or nil when no episode number is recognisable.
    public static func key(for title: String) -> String? {
        let cleaned = title.replacingOccurrences(of: #"\[[^\]]*\]|【[^】]*】|\([^)]*\)"#, with: " ", options: .regularExpression)
        let patterns: [(String, (NSTextCheckingResult, String) -> String?)] = [
            (#"(?i)^(.*?)[\s._-]*s(\d{1,2})[\s._-]*e(\d{1,4})"#, { m, s in Self.join(s, m, show: 1, season: 2, episode: 3) }),
            (#"(?i)^(.*?)[\s._-]*(\d{1,2})x(\d{2,3})\b"#, { m, s in Self.join(s, m, show: 1, season: 2, episode: 3) }),
            (#"^(.*?)\s*第\s*(\d{1,4})\s*[集话話]"#, { m, s in Self.join(s, m, show: 1, season: nil, episode: 2) }),
            (#"^(.*?)\s+-\s+(\d{1,4})(?:v\d)?\s"#, { m, s in Self.join(s, m, show: 1, season: nil, episode: 2) }),
            (#"(?i)^(.*?)[\s._-]+(?:ep?|episode)[\s._-]*(\d{1,4})\b"#, { m, s in Self.join(s, m, show: 1, season: nil, episode: 2) })
        ]
        let text = cleaned + " "
        for (pattern, build) in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { continue }
            if let key = build(match, text) { return key }
        }
        return nil
    }

    private static func join(_ text: String, _ match: NSTextCheckingResult, show: Int, season: Int?, episode: Int) -> String? {
        func group(_ index: Int) -> String? { Range(match.range(at: index), in: text).map { String(text[$0]) } }
        let name = (group(show) ?? "").lowercased().replacingOccurrences(of: #"[\s._\-]+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, let ep = group(episode).flatMap({ Int($0) }) else { return nil }
        let seasonNumber = season.flatMap(group).flatMap { Int($0) } ?? 1
        return "\(name)|s\(seasonNumber)e\(ep)"
    }
}

/// Polls subscriptions, applies rules and hands matches to the torrent
/// engine. The first fetch of a new feed only records what is already there,
/// so subscribing never floods the queue with a backlog.
@MainActor
public final class RSSService: ObservableObject {
    public typealias Sink = @MainActor (TorrentSource, RSSRule) async throws -> Void

    @Published public private(set) var feeds: [RSSFeed]
    @Published public private(set) var rules: [RSSRule]
    @Published public private(set) var items: [UUID: [RSSItem]] = [:]
    @Published public private(set) var downloadedLog: [DownloadedEntry]
    @Published public private(set) var refreshing: Set<UUID> = []
    @Published public var errorMessage: String?

    public struct DownloadedEntry: Codable, Equatable, Identifiable, Sendable {
        public var id: String { guid }
        public let guid: String
        public let title: String
        public let rule: String
        public let date: Date
    }

    struct State: Codable {
        var seen: [String: [String]] = [:]
        var episodes: [String: [String]] = [:]
        var log: [DownloadedEntry] = []
    }

    public var sink: Sink?
    private let directory: URL
    private let session: URLSession
    /// GUIDs per feed, oldest first, so trimming keeps the most recent.
    private var seen: [UUID: [String]]
    private var episodes: [UUID: Set<String>]
    private var timer: Task<Void, Never>?

    public nonisolated static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MediaFetch", isDirectory: true).appendingPathComponent("rss", isDirectory: true)
    }

    public init(directory: URL = RSSService.defaultDirectory, session: URLSession = .shared) {
        self.directory = directory
        self.session = session
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        feeds = TolerantJSONList.load(RSSFeed.self, from: directory.appendingPathComponent("feeds.json"), decoder: decoder)
        rules = TolerantJSONList.load(RSSRule.self, from: directory.appendingPathComponent("rules.json"), decoder: decoder)
        let state = (try? Data(contentsOf: directory.appendingPathComponent("state.json"))).flatMap { try? decoder.decode(State.self, from: $0) } ?? State()
        seen = Dictionary(uniqueKeysWithValues: state.seen.compactMap { key, value in UUID(uuidString: key).map { ($0, value) } })
        episodes = Dictionary(uniqueKeysWithValues: state.episodes.compactMap { key, value in UUID(uuidString: key).map { ($0, Set(value)) } })
        downloadedLog = state.log
    }

    // MARK: Editing

    public func addFeed(name: String, url: String, intervalMinutes: Int = 30) throws -> RSSFeed {
        guard let parsed = URL(string: url.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(parsed.scheme?.lowercased() ?? "") else {
            throw RSSFeedParser.ParseError.notAFeed(String(localized: "需要 http(s) 链接"))
        }
        let feed = RSSFeed(name: name.isEmpty ? (parsed.host ?? url) : name, url: parsed.absoluteString, intervalMinutes: intervalMinutes)
        feeds.append(feed)
        save()
        return feed
    }

    public func updateFeed(_ feed: RSSFeed) {
        guard let index = feeds.firstIndex(where: { $0.id == feed.id }) else { return }
        feeds[index] = feed
        save()
    }

    public func removeFeed(_ id: UUID) {
        feeds.removeAll { $0.id == id }
        items[id] = nil
        seen[id] = nil
        for index in rules.indices { rules[index].feedIDs.removeAll { $0 == id } }
        save()
    }

    public func saveRule(_ rule: RSSRule) {
        if let index = rules.firstIndex(where: { $0.id == rule.id }) { rules[index] = rule } else { rules.append(rule) }
        save()
    }

    public func removeRule(_ id: UUID) {
        rules.removeAll { $0.id == id }
        episodes[id] = nil
        save()
    }

    // MARK: Polling

    public func startPolling() {
        guard timer == nil else { return }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshDue()
                try? await Task.sleep(nanoseconds: 60 * 1_000_000_000)
            }
        }
    }

    public func stopPolling() {
        timer?.cancel()
        timer = nil
    }

    public func refreshDue(now: Date = Date()) async {
        for feed in feeds where feed.enabled {
            let due = feed.lastChecked.map { now.timeIntervalSince($0) >= Double(feed.intervalMinutes * 60) } ?? true
            if due { await refresh(feed.id) }
        }
    }

    public func refreshAll() async {
        for feed in feeds where feed.enabled { await refresh(feed.id) }
    }

    /// Fetches one feed and downloads new items that match a rule.
    @discardableResult
    public func refresh(_ id: UUID) async -> [RSSItem] {
        guard let feed = feeds.first(where: { $0.id == id }), !refreshing.contains(id) else { return [] }
        refreshing.insert(id)
        defer { refreshing.remove(id) }
        do {
            guard let url = URL(string: feed.url) else { throw URLError(.badURL) }
            var request = URLRequest(url: url, timeoutInterval: 30)
            request.setValue("Sooogood-Media-Catch/\(MediaFetchRelease.version)", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { throw URLError(.badServerResponse) }
            let parsed = try RSSFeedParser.parse(data)
            items[id] = parsed.items
            let firstFetch = seen[id] == nil
            var order = seen[id] ?? []
            var known = Set(order)
            var downloaded: [RSSItem] = []
            // Feeds list newest first; handle oldest first so episodes land in order.
            for item in parsed.items.reversed() where !known.contains(item.guid) {
                known.insert(item.guid)
                order.append(item.guid)
                if firstFetch { continue }
                if await apply(item, feed: id) { downloaded.append(item) }
            }
            seen[id] = Array(order.suffix(5000))
            mutateFeed(id) {
                $0.lastChecked = Date()
                $0.lastError = nil
                if $0.name == $0.url || $0.name == URL(string: $0.url)?.host, !parsed.title.isEmpty { $0.name = parsed.title }
            }
            save()
            return downloaded
        } catch {
            mutateFeed(id) {
                $0.lastChecked = Date()
                $0.lastError = error.localizedDescription
            }
            save()
            return []
        }
    }

    /// Runs every rule over the items of a feed now, including the backlog.
    @discardableResult
    public func applyRulesToCurrentItems(_ id: UUID) async -> [RSSItem] {
        var downloaded: [RSSItem] = []
        for item in items[id] ?? [] where !downloadedLog.contains(where: { $0.guid == item.guid }) {
            if await apply(item, feed: id) { downloaded.append(item) }
        }
        save()
        return downloaded
    }

    /// Downloads one item by hand, outside any rule.
    public func download(_ item: RSSItem) async throws {
        let rule = RSSRule(name: String(localized: "手动"), smartEpisodeFilter: false)
        try await send(item, rule: rule)
        log(item, rule: rule)
        save()
    }

    private func apply(_ item: RSSItem, feed: UUID) async -> Bool {
        for rule in rules where rule.matches(item, feed: feed) {
            let episode = rule.smartEpisodeFilter ? EpisodeKey.key(for: item.title) : nil
            if let episode, episodes[rule.id]?.contains(episode) == true { continue }
            do {
                try await send(item, rule: rule)
                if let episode { episodes[rule.id, default: []].insert(episode) }
                if let index = rules.firstIndex(where: { $0.id == rule.id }) { rules[index].lastMatch = Date() }
                log(item, rule: rule)
                return true
            } catch {
                errorMessage = String(localized: "RSS 自动下载失败：\(item.title) — \(error.localizedDescription)")
            }
        }
        return false
    }

    private func send(_ item: RSSItem, rule: RSSRule) async throws {
        guard let sink else { throw TorrentError.engineMissing }
        if let magnet = item.magnet, let source = TorrentSource.magnet(from: magnet) {
            try await sink(source, rule)
        } else if let link = item.torrentURL, let url = URL(string: link) {
            let (data, _) = try await session.data(from: url)
            guard data.first == UInt8(ascii: "d"), data.count < 50 * 1024 * 1024 else { throw TorrentError.invalidTorrentFile }
            let name = url.pathExtension.lowercased() == "torrent" ? url.lastPathComponent : item.title + ".torrent"
            try await sink(.metainfo(fileName: name, data: data), rule)
        } else {
            throw TorrentError.invalidTorrentFile
        }
    }

    private func log(_ item: RSSItem, rule: RSSRule) {
        downloadedLog.insert(DownloadedEntry(guid: item.guid, title: item.title, rule: rule.name, date: Date()), at: 0)
        if downloadedLog.count > 500 { downloadedLog.removeLast(downloadedLog.count - 500) }
    }

    private func mutateFeed(_ id: UUID, _ change: (inout RSSFeed) -> Void) {
        guard let index = feeds.firstIndex(where: { $0.id == id }) else { return }
        change(&feeds[index])
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        // Keep the most recent GUIDs only: feeds rotate, and the file stays small.
        let state = State(seen: Dictionary(uniqueKeysWithValues: seen.map { ($0.key.uuidString, $0.value) }),
                          episodes: Dictionary(uniqueKeysWithValues: episodes.map { ($0.key.uuidString, Array($0.value.sorted())) }),
                          log: downloadedLog)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? encoder.encode(feeds).write(to: directory.appendingPathComponent("feeds.json"), options: .atomic)
        try? encoder.encode(rules).write(to: directory.appendingPathComponent("rules.json"), options: .atomic)
        try? encoder.encode(state).write(to: directory.appendingPathComponent("state.json"), options: .atomic)
    }
}
#endif
