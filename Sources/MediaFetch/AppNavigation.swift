import AppKit
import SwiftUI
import MediaFetchCore
import MediaFetchMusic
import MediaFetchVideo
#if !MEDIAFETCH_STORE_PROFILE
import MediaFetchTorrent
import MediaFetchResolve
import MediaFetchTools
import MediaFetchCloud
#endif

enum AppRoute: String, Hashable {
    case home
    case video
    case music
    case tasks
    case settings
    case torrent
    case tools
    case musicDownload
    case musicBrowser
    case cloud
}

struct ContentView: View {
    @StateObject private var downloader = DownloaderService()
    @StateObject private var spotify = SpotifyBridgeViewModel()
    @StateObject private var streamingLogins = StreamingSiteLoginStore()
#if !MEDIAFETCH_STORE_PROFILE
    @StateObject private var torrents = TorrentService(defaultDownloadDirectory: TorrentDefaults.downloadDirectory)
    @StateObject private var resolve = ResolveService()
    @StateObject private var tools = ToolService()
    @StateObject private var agentHost = AgentControlHost()
    @StateObject private var cloud = CloudService(defaultDirectory: CloudPreferences.directory)
    @StateObject private var rss = RSSService()
    @State private var clipboard = ClipboardWatcher()
    @AppStorage(ClipboardWatcher.enabledKey) private var watchClipboard = false
    @State private var autoSentJobs: Set<UUID> = []
    /// Only jobs finishing after launch are auto-sent; history is never replayed.
    @State private var appLaunchDate = Date()
#endif
    @State private var path: [AppRoute] = []
    @StateObject private var intake = IntakeCoordinator()

    var body: some View {
        NavigationStack(path: $path) {
            HomeView(
                downloader: downloader,
                spotify: spotify,
                navigate: navigate,
                intake: intake
            )
            .navigationDestination(for: AppRoute.self) { route in
                destination(for: route)
            }
        }
        .environment(\.colorScheme, .dark)
        .tint(MediaFetchTheme.videoAccent)
#if !MEDIAFETCH_STORE_PROFILE
        .onAppear {
            if DependencyRegistry.providers.isEmpty {
                DependencyRegistry.providers.append(TorrentDefaults.dependencyItem)
                DependencyRegistry.providers.append(TorrentDefaults.whisperItem)
                DependencyRegistry.providers.append(TorrentDefaults.openListItem)
            }
            agentHost.configure(bridge: AgentControlBridge(
                downloader: downloader, torrents: torrents, tools: tools, resolve: resolve, logins: streamingLogins,
                cloud: cloud, rss: rss))
            rss.sink = { [torrents] source, rule in
                _ = try await torrents.add(source, downloadDirectory: rule.downloadDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) },
                                           sequential: rule.sequential, selectFiles: false)
            }
            rss.startPolling()
            clipboard.onLinks = { items in offer(items, origin: .clipboard) }
            clipboard.setEnabled(watchClipboard)
            torrents.sessionSettings = TorrentPreferences.sessionSettings
            GlobalHotKey.shared.onTrigger = handleHotKey
            GlobalHotKey.shared.setEnabled(UserDefaults.standard.bool(forKey: GlobalHotKey.preferenceKey))
            downloader.inAppCookieProvider = { url in
                try await streamingLogins.exportSession(for: url)
            }
        }
        .sheet(item: $streamingLogins.requestedLogin) { platform in
            InAppSiteLoginView(session: streamingLogins.session(for: platform), store: streamingLogins)
        }
        .environmentObject(resolve)
        .environmentObject(torrents)
        .environmentObject(agentHost)
        .environmentObject(tools)
        .environmentObject(cloud)
        .environmentObject(rss)
        .onChange(of: watchClipboard) { _, enabled in clipboard.setEnabled(enabled) }
        .overlay(alignment: .top) {
            if let current = intake.offer {
                IntakeOfferBanner(offer: current) {
                    intake.offer = nil
                    open(intake.route(current.items))
                } onDismiss: {
                    intake.offer = nil
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: intake.offer)
        .onReceive(downloader.$jobs) { jobs in autoSendToResolve(jobs) }
        .onOpenURL(perform: handleOpenURL)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            torrents.shutdown(keepSeeding: UserDefaults.standard.bool(forKey: TorrentService.keepSeedingKey))
            cloud.stopEngine()
            rss.stopPolling()
            agentHost.stop()
        }
#endif
    }

    @ViewBuilder
    private func destination(for route: AppRoute) -> some View {
        switch route {
        case .home:
            HomeView(downloader: downloader, spotify: spotify, navigate: navigate, intake: intake)
        case .video:
            VideoDownloadView(
                downloader: downloader,
                loginStore: streamingLogins,
                onBack: goHome,
                intake: intake
            )
                .navigationBarBackButtonHidden()
        case .music:
            MusicBridgeView(viewModel: spotify, onBack: goHome, openSettings: {
                replaceTop(with: .settings)
            })
            .navigationBarBackButtonHidden()
        case .tasks:
            DownloadTasksView(
                downloader: downloader,
                onBack: goHome,
                openVideo: { replaceTop(with: .video) },
                openSettings: { replaceTop(with: .settings) },
                openTorrent: { replaceTop(with: .torrent) },
                openTools: { files in
                    intake.pendingToolInputs += files
                    replaceTop(with: .tools)
                }
            )
                .navigationBarBackButtonHidden()
        case .torrent:
#if !MEDIAFETCH_STORE_PROFILE
            TorrentView(service: torrents, onBack: goHome, intake: intake)
                .navigationBarBackButtonHidden()
#else
            EmptyView()
#endif
        case .tools:
#if !MEDIAFETCH_STORE_PROFILE
            ToolsView(service: tools, onBack: goHome, intake: intake)
                .navigationBarBackButtonHidden()
#else
            EmptyView()
#endif
        case .musicDownload:
#if !MEDIAFETCH_STORE_PROFILE
            MusicDownloadView(downloader: downloader, logins: streamingLogins, onBack: goHome, intake: intake,
                              openSettings: { replaceTop(with: .settings) },
                              openBrowser: { path.append(.musicBrowser) })
                .navigationBarBackButtonHidden()
#else
            EmptyView()
#endif
        case .musicBrowser:
#if !MEDIAFETCH_STORE_PROFILE
            MusicBrowserView(logins: streamingLogins, onBack: { if !path.isEmpty { path.removeLast() } }) { url in
                intake.pendingMusicInput = url.absoluteString
                if path.dropLast().last == .musicDownload { path.removeLast() } else { replaceTop(with: .musicDownload) }
            }
            .navigationBarBackButtonHidden()
#else
            EmptyView()
#endif
        case .cloud:
#if !MEDIAFETCH_STORE_PROFILE
            CloudView(service: cloud, onBack: goHome, intake: intake)
                .navigationBarBackButtonHidden()
#else
            EmptyView()
#endif
        case .settings:
            SettingsView(
                viewModel: spotify,
                loginStore: streamingLogins,
                onBack: goHome
            )
                .navigationBarBackButtonHidden()
        }
    }

#if !MEDIAFETCH_STORE_PROFILE
    /// Sends each newly completed package once, when the user enabled it.
    private func autoSendToResolve(_ jobs: [DownloadJob]) {
        guard UserDefaults.standard.bool(forKey: ResolvePreferences.autoSendKey) else { return }
        let createTimeline = UserDefaults.standard.bool(forKey: ResolvePreferences.createTimelineKey)
        for job in jobs where job.status == .completed && !autoSentJobs.contains(job.id) {
            guard let manifest = job.manifestPath, job.updatedAt > appLaunchDate else { continue }
            autoSentJobs.insert(job.id)
            let package = URL(fileURLWithPath: manifest).deletingLastPathComponent()
            Task { await resolve.send(packageDirectory: package, timelineName: createTimeline ? package.lastPathComponent : nil) }
        }
    }

    /// `magnet:` links and `.torrent` files opened from Finder or a browser;
    /// `sooogood://add?…` from the browser extension (always asks first).
    private func handleOpenURL(_ url: URL) {
        if url.scheme?.lowercased() == BrowserRequest.scheme {
            NSApp.activate(ignoringOtherApps: true)
            guard let request = BrowserRequest(url: url) else { return }
            for (link, hint) in request.hints { intake.hints[link] = hint }
            offer(request.items, origin: .browser)
            return
        }
        let items = url.isFileURL ? InputClassifier.classify(fileURLs: [url]) : InputClassifier.classify(url.absoluteString)
        open(intake.route(items))
    }

    private func offer(_ items: [RoutedInput], origin: IntakeOffer.Origin) {
        guard !items.isEmpty else { return }
        var remaining = items
        if origin == .clipboard && UserDefaults.standard.bool(forKey: ClipboardWatcher.autoAddKey) {
            // Plain files and Dropbox shares need no choices: add them in the
            // background. Everything else still asks.
            remaining = items.filter { item in
                switch item {
                case .directFile(let url):
                    cloud.addDirect(url)
                    return false
                case .cloudShare(let share) where share.provider.downloadsShareLinksDirectly:
                    Task { _ = try? await cloud.addShare(share) }
                    return false
                default:
                    return true
                }
            }
            if remaining.count < items.count {
                intake.notice = String(localized: "已从剪贴板添加 \(items.count - remaining.count) 个下载")
            }
        }
        guard !remaining.isEmpty else { return }
        // Requests that arrive while a banner is up join it instead of replacing it.
        let pending = intake.offer?.items ?? []
        let merged = pending + remaining.filter { !pending.contains($0) }
        intake.offer = IntakeOffer(origin: intake.offer?.origin ?? origin, items: merged)
    }

    /// ⌘⇧D: whatever links are on the clipboard go to the right page.
    private func handleHotKey() {
        NSApp.activate(ignoringOtherApps: true)
        guard let text = NSPasteboard.general.string(forType: .string) else { return }
        open(intake.route(InputClassifier.classify(text)))
    }

    private func open(_ route: AppRoute?) {
        guard let route else { return }
        if path.last != route { path.append(route) }
    }
#endif

    private func navigate(_ route: AppRoute) {
        guard route != .home else {
            goHome()
            return
        }
        path.append(route)
    }

    private func goHome() {
        path.removeAll()
    }

    private func replaceTop(with route: AppRoute) {
        if path.isEmpty {
            path = [route]
        } else {
            path[path.count - 1] = route
        }
    }
}
