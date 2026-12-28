import AppKit
import SwiftUI
import MediaFetchCore

/// Hands pasted/dropped/hotkey input from anywhere to the page that owns it.
/// Pages consume their pending input once and clear it.
@MainActor
final class IntakeCoordinator: ObservableObject {
    @Published var pendingVideoInput: String?
    @Published var pendingTorrentInputs: [RoutedInput] = []
    @Published var pendingToolInputs: [URL] = []
    @Published var pendingMusicInput: String?
    /// Cloud share links and plain file URLs for the download manager.
    @Published var pendingCloudInputs: [RoutedInput] = []
    @Published var notice: String?
    @Published var offer: IntakeOffer?
    /// Referer / file name the browser sent with a link, keyed by URL.
    var hints: [String: IntakeHint] = [:]

    /// Routes a batch and returns the page to open.
    func route(_ items: [RoutedInput]) -> AppRoute? {
        notice = nil
        let web = items.compactMap { item -> String? in
            if case .webMedia(let url) = item, item.destination == .video { return url.absoluteString }
            return nil
        }
        let music = items.compactMap { item -> String? in
            if case .webMedia(let url) = item, item.destination == .music { return url.absoluteString }
            return nil
        }
        if !music.isEmpty { pendingMusicInput = music.joined(separator: "\n") }
        let torrents = items.filter { $0.destination == .torrent }
        let unsupported = items.compactMap { item -> String? in
            if case .unsupported(let text) = item { return text }
            return nil
        }
        if !web.isEmpty { pendingVideoInput = web.joined(separator: "\n") }
        if !torrents.isEmpty { pendingTorrentInputs += torrents }
        let cloud = items.filter { $0.destination == .cloud }
        if !cloud.isEmpty { pendingCloudInputs += cloud }
        pendingToolInputs += items.compactMap { item -> URL? in
            if case .localMedia(let url) = item { return url }
            return nil
        }
        if !unsupported.isEmpty {
            notice = String(localized: "无法识别：") + unsupported.prefix(3).joined(separator: "、") + (unsupported.count > 3 ? String(localized: " 等") : "")
        }
        switch InputClassifier.primaryDestination(of: items) {
        case .video: return .video
        case .music: return .musicDownload
        case .torrent: return .torrent
        case .tools: return .tools
        case .cloud: return .cloud
        case .none: return nil
        }
    }
}

/// Home-screen box that accepts links, magnets, .torrent files and media files.
struct QuickIntakeBar: View {
    @ObservedObject var intake: IntakeCoordinator
    let open: (AppRoute) -> Void
    @State private var text = ""
    @State private var isTargeted = false

    var body: some View {
        MediaFetchPanel {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.down.to.line")
                        .foregroundStyle(MediaFetchTheme.videoAccent)
                    TextField("粘贴视频、网盘分享、文件直链或磁力链接，或把 .torrent / 媒体文件拖到这里", text: $text)
                        .textFieldStyle(.plain)
                        .font(.body)
                        .onSubmit(submit)
                    Button("开始", action: submit)
                        .buttonStyle(.borderedProminent)
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if let notice = intake.notice {
                    Text(notice).font(.caption).foregroundStyle(MediaFetchTheme.warning)
                }
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(MediaFetchTheme.videoAccent, lineWidth: isTargeted ? 2 : 0))
        .onDrop(of: [.fileURL, .url, .plainText], isTargeted: $isTargeted, perform: handleDrop)
    }

    private func submit() {
        let items = InputClassifier.classify(text)
        if let route = intake.route(items) {
            text = ""
            open(route)
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        var handled = false
        for provider in providers where provider.canLoadObject(ofClass: URL.self) {
            handled = true
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in
                    let items = url.isFileURL ? InputClassifier.classify(fileURLs: [url]) : InputClassifier.classify(url.absoluteString)
                    if let route = intake.route(items) { open(route) }
                }
            }
        }
        return handled
    }
}

/// Links offered for adding, from the clipboard watcher or the browser
/// extension. Nothing is added until the user accepts.
struct IntakeOffer: Identifiable, Equatable {
    enum Origin: Equatable { case clipboard, browser }
    let id = UUID()
    let origin: Origin
    let items: [RoutedInput]

    var summary: String {
        let counts = Dictionary(grouping: items, by: \.destination).mapValues(\.count)
        let parts: [String] = [
            counts[.cloud].map { String(localized: "\($0) 个网盘/文件链接") },
            counts[.torrent].map { String(localized: "\($0) 个磁力/种子") },
            counts[.video].map { String(localized: "\($0) 个视频链接") },
            counts[.music].map { String(localized: "\($0) 个音乐链接") }
        ].compactMap { $0 }
        return parts.joined(separator: " · ")
    }
}

/// Opt-in clipboard capture: notices links copied anywhere on the Mac and
/// offers to add them. Ignores password-manager and transient clipboard
/// contents, and never sends the clipboard anywhere.
@MainActor
final class ClipboardWatcher {
    static let enabledKey = "MediaFetch.clipboard.watch"
    static let autoAddKey = "MediaFetch.clipboard.autoAdd"

    private var timer: Timer?
    private var lastChange = NSPasteboard.general.changeCount
    private var lastText = ""
    var onLinks: (([RoutedInput]) -> Void)?

    private static let ignoredTypes: [NSPasteboard.PasteboardType] = [
        .init("org.nspasteboard.ConcealedType"), .init("org.nspasteboard.TransientType"),
        .init("org.nspasteboard.AutoGeneratedType"), .init("com.agilebits.onepassword"), .init("de.petermaurer.TransientPasteboardType")
    ]

    func setEnabled(_ enabled: Bool) {
        timer?.invalidate()
        timer = nil
        guard enabled else { return }
        // Only what is copied from now on.
        lastChange = NSPasteboard.general.changeCount
        timer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
    }

    private func poll() {
        let pasteboard = NSPasteboard.general
        guard pasteboard.changeCount != lastChange else { return }
        lastChange = pasteboard.changeCount
        let types = pasteboard.types ?? []
        guard !types.contains(where: Self.ignoredTypes.contains),
              let text = pasteboard.string(forType: .string), text.count < 20_000, text != lastText else { return }
        lastText = text
        let items = Self.links(in: text)
        if !items.isEmpty { onLinks?(items) }
    }

    /// Links worth offering: share links, files, magnets and media pages.
    /// Copied words, file paths and app pages without media are skipped.
    static func links(in text: String) -> [RoutedInput] {
        InputClassifier.classify(text).filter { item in
            switch item {
            case .cloudShare, .directFile, .magnet: return true
            case .torrentFile(let url): return !url.isFileURL
            case .webMedia(let url):
                // Only recognised media sites: an arbitrary copied web address is not an offer.
                let platform = StreamingPlatform.detect(url)
                return platform != .generic && platform.downloadAllowed
            case .localMedia, .unsupported: return false
            }
        }
    }
}

struct IntakeHint: Equatable {
    var referer: String?
    var fileName: String?
}

/// `sooogood://add?url=…&referer=…&filename=…&kind=download|link` from the
/// browser extension. `kind=download` is a file the browser was about to
/// save, so it goes to the download manager even without a file extension.
/// Cookies are never accepted through the URL.
struct BrowserRequest {
    static let scheme = "sooogood"
    let items: [RoutedInput]
    let hints: [String: IntakeHint]

    init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme, url.host?.lowercased() == "add",
              let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        func value(_ name: String) -> String? { query.first { $0.name == name }?.value.flatMap { $0.isEmpty ? nil : $0 } }
        let links = query.filter { $0.name == "url" }.compactMap(\.value).prefix(200)
        let isDownload = value("kind") == "download"
        let referer = value("referer").flatMap { URL(string: $0) }.flatMap { ["http", "https"].contains($0.scheme ?? "") ? $0.absoluteString : nil }
        var items: [RoutedInput] = []
        var hints: [String: IntakeHint] = [:]
        for link in links {
            if link.lowercased().hasPrefix("magnet:") {
                items += InputClassifier.classify(link)
                continue
            }
            guard let target = URL(string: link), ["http", "https"].contains(target.scheme?.lowercased() ?? "") else { continue }
            if isDownload, CloudShareLink.parse(target) == nil, target.pathExtension.lowercased() != "torrent" {
                items.append(.directFile(target))
            } else {
                items += InputClassifier.classify(target.absoluteString)
            }
            hints[target.absoluteString] = IntakeHint(referer: referer, fileName: links.count == 1 ? value("filename") : nil)
        }
        let unique = items.reduce(into: [RoutedInput]()) { if !$0.contains($1) { $0.append($1) } }
        guard !unique.isEmpty else { return nil }
        self.items = unique
        self.hints = hints
    }
}
