#if !MEDIAFETCH_STORE_PROFILE
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit
import MediaFetchCloud
import MediaFetchCore

/// Cloud drives and plain file links: a multi-connection download queue,
/// drive accounts (via the private OpenList engine) and a file browser.
struct CloudView: View {
    @ObservedObject var service: CloudService
    let onBack: () -> Void
    var intake: IntakeCoordinator? = nil

    enum Tab: String, CaseIterable, Identifiable {
        case tasks, browse, accounts
        var id: String { rawValue }
        var title: LocalizedStringKey {
            switch self {
            case .tasks: return "下载队列"
            case .browse: return "浏览网盘"
            case .accounts: return "网盘账号"
            }
        }
    }

    @State private var tab: Tab = .tasks
    @State private var input = ""
    @State private var accessCode = ""
    @State private var busy = false
    @State private var browsePath = "/"
    @State private var notice: String?

    var body: some View {
        ZStack {
            CinematicBackground(accent: MediaFetchTheme.cloudAccent)
            VStack(alignment: .leading, spacing: 18) {
                header
                addPanel
                Picker("", selection: $tab) {
                    ForEach(Tab.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 420)
                switch tab {
                case .tasks: CloudTaskList(service: service)
                case .browse: CloudBrowser(service: service, path: $browsePath)
                case .accounts: CloudAccounts(service: service)
                }
            }
            .frame(maxWidth: 1180)
            .padding(.horizontal, 36)
            .padding(.vertical, 30)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .onAppear(perform: consumePendingInputs)
        .onChange(of: intake?.pendingCloudInputs.count) { _, _ in consumePendingInputs() }
    }

    private var header: some View {
        HStack(spacing: 16) {
            PageBackButton(action: onBack)
            VStack(alignment: .leading, spacing: 3) {
                Text("网盘与直链")
                    .font(.system(size: 28, weight: .bold, design: .rounded))
                    .foregroundStyle(MediaFetchTheme.primaryText)
                Text("百度、夸克、阿里、115、Dropbox… 分享链接与文件直链 · 多线程断点续传 · SHA-256 清单")
                    .font(.caption)
                    .foregroundStyle(MediaFetchTheme.secondaryText)
            }
            Spacer()
            StatusPill(text: engineText, systemImage: engineSymbol, color: engineColor)
        }
    }

    private var addPanel: some View {
        MediaFetchPanel {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    TextField("粘贴网盘分享（可连同提取码整段粘贴）或文件直链，一行一个", text: $input, axis: .vertical)
                        .lineLimit(1...4)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(addFromInput)
                    TextField("提取码", text: $accessCode)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 120)
                    Button(action: scanQRCode) { Image(systemName: "qrcode.viewfinder") }
                        .accessibilityLabel("识别二维码")
                        .help("识别二维码：读取剪贴板里的图片，或选一张截图（也可以把图片拖到这里）")
                    Button("添加", action: addFromInput)
                        .buttonStyle(.borderedProminent)
                        .tint(MediaFetchTheme.cloudAccent)
                        .disabled(busy || input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                HStack {
                    Label(service.defaultDirectory.path, systemImage: "folder")
                        .lineLimit(1).truncationMode(.middle)
                    Button("更改…", action: chooseDirectory).buttonStyle(.link)
                    Spacer()
                    if busy { ProgressView().controlSize(.small) }
                }
                .font(.caption)
                .foregroundStyle(MediaFetchTheme.secondaryText)
                if let notice {
                    Label(notice, systemImage: "info.circle").font(.caption).foregroundStyle(MediaFetchTheme.secondaryText)
                }
                if let error = service.errorMessage {
                    Label(error, systemImage: "exclamationmark.circle.fill").font(.caption).foregroundStyle(MediaFetchTheme.danger)
                }
            }
        }
        .onDrop(of: [.image, .fileURL], isTargeted: nil) { providers in
            readQRCode(from: providers)
            return true
        }
    }

    // MARK: QR codes

    /// A share page that only shows a QR code: read it from the clipboard
    /// image, or from a picture the user picks.
    private func scanQRCode() {
        let pasteboard = NSPasteboard.general
        if let image = NSImage(pasteboard: pasteboard), let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            addScanned(QRCodeReader.payloads(in: cgImage))
            return
        }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        panel.message = String(localized: "选择带二维码的截图或图片")
        guard panel.runModal() == .OK else { return }
        addScanned(panel.urls.flatMap(QRCodeReader.payloads(inFile:)))
    }

    private func readQRCode(from providers: [NSItemProvider]) {
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    let payloads = QRCodeReader.payloads(inFile: url)
                    Task { @MainActor in addScanned(payloads) }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    let payloads = data.map(QRCodeReader.payloads(in:)) ?? []
                    Task { @MainActor in addScanned(payloads) }
                }
            }
        }
    }

    private func addScanned(_ payloads: [String]) {
        guard !payloads.isEmpty else {
            service.errorMessage = String(localized: "图片里没有找到二维码")
            return
        }
        input = (input.isEmpty ? "" : input + "\n") + payloads.joined(separator: "\n")
        addFromInput()
    }

    private var engineText: String {
        switch service.engineStatus {
        case .idle: return service.engineInstalled ? String(localized: "网盘引擎待命") : String(localized: "直链可用 · 网盘引擎未安装")
        case .starting: return String(localized: "正在启动")
        case .running: return String(localized: "网盘引擎运行中")
        case .unavailable: return String(localized: "网盘引擎不可用")
        }
    }

    private var engineSymbol: String {
        switch service.engineStatus {
        case .running: return "checkmark.circle.fill"
        case .unavailable: return "exclamationmark.triangle.fill"
        default: return "externaldrive.connected.to.line.below"
        }
    }

    private var engineColor: Color {
        switch service.engineStatus {
        case .running: return MediaFetchTheme.success
        case .unavailable: return MediaFetchTheme.warning
        default: return MediaFetchTheme.secondaryText
        }
    }

    // MARK: Actions

    private func consumePendingInputs() {
        guard let intake, !intake.pendingCloudInputs.isEmpty else { return }
        let items = intake.pendingCloudInputs
        intake.pendingCloudInputs = []
        handle(items)
    }

    private func addFromInput() {
        var text = input
        if !accessCode.isEmpty { text += " 提取码: \(accessCode)" }
        let items = InputClassifier.classify(text).filter { $0.destination == .cloud || { if case .webMedia = $0 { return true }; return false }($0) }
        guard !items.isEmpty else {
            service.errorMessage = String(localized: "没有识别到网盘分享或文件链接")
            return
        }
        input = ""
        accessCode = ""
        handle(items)
    }

    private func handle(_ items: [RoutedInput]) {
        service.errorMessage = nil
        notice = nil
        busy = true
        Task {
            defer { busy = false }
            for item in items {
                do {
                    switch item {
                    case .cloudShare(let share):
                        switch try await service.addShare(share) {
                        case .queued:
                            tab = .tasks
                        case .mounted(let path):
                            browsePath = path
                            tab = .browse
                            notice = String(localized: "已打开分享，选择要下载的文件")
                        case .saveToOwnDrive(let provider, let url, let code, let accountPath):
                            // No engine driver opens these shares: hand the user the
                            // provider's own page, with the code on the clipboard.
                            if let code {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(code, forType: .string)
                            }
                            NSWorkspace.shared.open(url)
                            if let accountPath {
                                browsePath = accountPath
                                tab = .browse
                                notice = code == nil
                                    ? String(localized: "已在浏览器打开\(provider.displayName)分享：点「保存到网盘」，保存后在这里刷新并下载")
                                    : String(localized: "已在浏览器打开\(provider.displayName)分享（提取码已复制）：点「保存到网盘」，保存后在这里刷新并下载")
                            } else {
                                tab = .accounts
                                notice = String(localized: "\(provider.displayName)分享需要先保存到你自己的网盘：已在浏览器打开分享页；再在这里添加\(provider.displayName)账号后即可浏览下载")
                            }
                        }
                    case .directFile(let url), .webMedia(let url):
                        let hint = intake?.hints.removeValue(forKey: url.absoluteString)
                        service.addDirect(url, referer: hint?.referer, fileName: hint?.fileName)
                        tab = .tasks
                    default:
                        break
                    }
                } catch {
                    service.errorMessage = error.localizedDescription
                    if case OpenListError.missingFields = error { tab = .accounts }
                }
            }
        }
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = service.defaultDirectory
        guard panel.runModal() == .OK, let url = panel.url else { return }
        service.defaultDirectory = url
        UserDefaults.standard.set(url.path, forKey: CloudPreferences.directoryKey)
    }
}

enum CloudPreferences {
    static let directoryKey = "MediaFetch.cloud.directory"
    static var directory: URL {
        if let path = UserDefaults.standard.string(forKey: directoryKey) { return URL(fileURLWithPath: path, isDirectory: true) }
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
    }
}

// MARK: - Tasks

struct CloudTaskList: View {
    @ObservedObject var service: CloudService

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text("\(service.activeCount) 个进行中 · 共 \(service.jobs.count) 个")
                    .font(.caption).foregroundStyle(MediaFetchTheme.secondaryText)
                Spacer()
                Button("全部暂停", action: service.pauseAll).disabled(service.activeCount == 0)
                Button("全部继续", action: service.resumeAll).disabled(!service.jobs.contains { $0.state == .paused })
                Button("清除已完成", action: service.clearFinished)
                    .help("只从列表移除，不会删除文件")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            ScrollView {
                LazyVStack(spacing: 10) {
                    if service.jobs.isEmpty {
                        Text("还没有网盘或直链任务")
                            .foregroundStyle(MediaFetchTheme.secondaryText)
                            .frame(maxWidth: .infinity, minHeight: 160)
                    }
                    ForEach(service.jobs) { job in
                        CloudJobRow(job: job, service: service)
                    }
                }
            }
        }
    }
}

struct CloudJobRow: View {
    let job: CloudJob
    @ObservedObject var service: CloudService

    var body: some View {
        MediaFetchPanel {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Image(systemName: icon).foregroundStyle(color)
                    Text(job.title).font(.headline).foregroundStyle(MediaFetchTheme.primaryText).lineLimit(1).truncationMode(.middle)
                    if let provider = job.provider {
                        Text(provider.displayName).font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(MediaFetchTheme.cloudAccent.opacity(0.15), in: Capsule())
                            .foregroundStyle(MediaFetchTheme.cloudAccent)
                    }
                    Spacer()
                    controls
                }
                if job.state != .completed {
                    ProgressView(value: job.fraction).tint(color)
                }
                HStack(spacing: 14) {
                    Text(stateText)
                    Text(sizeText)
                    if job.state == .downloading, let until = job.waitingUntil, until > Date() {
                        Label(String(localized: "服务器限流，\(Int(until.timeIntervalSinceNow.rounded(.up))) 秒后重试"),
                              systemImage: "hourglass")
                            .foregroundStyle(MediaFetchTheme.warning)
                    } else if job.state == .downloading, job.bytesPerSecond > 0 {
                        Text(ByteCountFormatter.string(fromByteCount: Int64(job.bytesPerSecond), countStyle: .file) + "/s")
                        if job.connections > 0 { Text("\(job.connections) 线程") }
                        if let eta { Text(eta) }
                    }
                    if job.state == .failed, let at = job.autoRetryAt, at > Date() {
                        Label {
                            Text("自动重试（第 \((job.autoRetries ?? 0) + 1)/\(CloudService.maxAutoRetries) 次）：") + Text(at, style: .relative)
                        } icon: { Image(systemName: "arrow.clockwise") }
                    }
                    if let hash = job.sha256 { Text("SHA-256 \(hash.prefix(12))…").font(.caption.monospaced()) }
                    Spacer()
                }
                .font(.caption)
                .foregroundStyle(MediaFetchTheme.secondaryText)
                if let error = job.error {
                    Text(error).font(.caption).foregroundStyle(MediaFetchTheme.danger).lineLimit(2)
                }
            }
        }
    }

    @ViewBuilder private var controls: some View {
        HStack(spacing: 6) {
            switch job.state {
            case .queued, .downloading:
                if PlayWhileDownloading.canPlay(job) {
                    Button { PlayWhileDownloading.open(job) } label: { Image(systemName: "play.rectangle") }
                        .accessibilityLabel("边下边播")
                        .help("边下边播：用播放器打开已下载的开头部分（IINA 或 VLC 效果最好）")
                }
                Button { service.pause(job.id) } label: { Image(systemName: "pause.fill") }.help("暂停")
                Button { service.cancel(job.id) } label: { Image(systemName: "xmark") }.help("停止（保留已下载部分）")
            case .paused, .failed, .cancelled:
                Button { service.resume(job.id) } label: { Image(systemName: "play.fill") }.help("继续")
            case .completed:
                if let path = job.filePath {
                    Button { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) } label: {
                        Image(systemName: "folder")
                    }.help("在访达中显示")
                }
            }
        }
        .buttonStyle(.borderless)
    }

    private var icon: String {
        switch job.state {
        case .completed: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .paused, .cancelled: return "pause.circle"
        default: return "arrow.down.circle"
        }
    }

    private var color: Color {
        switch job.state {
        case .completed: return MediaFetchTheme.success
        case .failed: return MediaFetchTheme.danger
        case .paused, .cancelled: return MediaFetchTheme.warning
        default: return MediaFetchTheme.cloudAccent
        }
    }

    private var stateText: String {
        switch job.state {
        case .queued: return String(localized: "排队中")
        case .downloading: return String(localized: "下载中 \(Int(job.fraction * 100))%")
        case .paused: return String(localized: "已暂停")
        case .completed: return String(localized: "已完成")
        case .failed: return String(localized: "失败")
        case .cancelled: return String(localized: "已停止")
        }
    }

    private var sizeText: String {
        let received = ByteCountFormatter.string(fromByteCount: job.received, countStyle: .file)
        guard let total = job.total else { return received }
        return received + " / " + ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
    }

    private var eta: String? {
        guard let total = job.total, job.bytesPerSecond > 1 else { return nil }
        let seconds = Double(total - job.received) / job.bytesPerSecond
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = seconds > 3600 ? [.hour, .minute] : [.minute, .second]
        formatter.unitsStyle = .abbreviated
        return formatter.string(from: seconds).map { String(localized: "剩余 \($0)") }
    }
}

// MARK: - Engine missing

struct OpenListMissingPanel: View {
    var body: some View {
        MediaFetchPanel {
            VStack(alignment: .leading, spacing: 12) {
                Label("需要安装网盘引擎 OpenList", systemImage: "shippingbox")
                    .font(.headline).foregroundStyle(MediaFetchTheme.primaryText)
                Text("登录百度、夸克、阿里、115 等网盘和打开它们的分享链接，需要开源的 OpenList（AList 的社区版本，AGPL-3.0）。它作为独立进程只在本机 127.0.0.1 运行，账号信息只保存在本机。文件直链和 Dropbox 分享不需要它。在终端执行：")
                    .font(.subheadline).foregroundStyle(MediaFetchTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                CopyableCommand(command: "brew install openlist")
            }
        }
    }
}

// MARK: - Browser

struct CloudBrowser: View {
    @ObservedObject var service: CloudService
    @Binding var path: String
    @State private var entries: [OpenListEntry] = []
    @State private var selection: Set<String> = []
    @State private var loading = false
    @State private var error: String?
    @State private var exporting = false

    var body: some View {
        if !service.engineInstalled {
            OpenListMissingPanel()
        } else {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Button { go(parent) } label: { Image(systemName: "chevron.up") }.disabled(path == "/")
                    Button { load(refresh: true) } label: { Image(systemName: "arrow.clockwise") }
                    breadcrumbs
                    Spacer()
                    Menu("导出直链") {
                        ForEach(CloudLinkExport.allCases, id: \.self) { format in
                            Button(format.title) { export(entries.filter { selection.contains($0.path) }, as: format) }
                        }
                    }
                    .fixedSize()
                    .disabled(selection.isEmpty || exporting)
                    .help("把选中文件的下载直链导出给 curl、aria2c 等工具。链接有时效，导出后请尽快使用；文件里可能含登录 Cookie，不要分享。")
                    Button("下载选中（\(selection.count)）") { download(entries.filter { selection.contains($0.path) }) }
                        .buttonStyle(.borderedProminent).tint(MediaFetchTheme.cloudAccent)
                        .disabled(selection.isEmpty)
                }
                .buttonStyle(.bordered)
                if let error { Text(error).font(.caption).foregroundStyle(MediaFetchTheme.danger) }
                MediaFetchPanel {
                    if loading {
                        ProgressView().frame(maxWidth: .infinity, minHeight: 120)
                    } else if entries.isEmpty {
                        Text(path == "/" ? "还没有网盘。到「网盘账号」添加，或粘贴一个分享链接。" : "空文件夹")
                            .foregroundStyle(MediaFetchTheme.secondaryText).frame(maxWidth: .infinity, minHeight: 120)
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 2) {
                                ForEach(entries) { entry in row(entry) }
                            }
                        }
                        .frame(minHeight: 240)
                    }
                }
            }
            .onAppear { load() }
            .onChange(of: path) { _, _ in load() }
        }
    }

    private var parent: String {
        let trimmed = (path as NSString).deletingLastPathComponent
        return trimmed.isEmpty ? "/" : trimmed
    }

    private var breadcrumbs: some View {
        let parts = path.split(separator: "/").map(String.init)
        return HStack(spacing: 4) {
            Button("全部") { go("/") }.buttonStyle(.link)
            ForEach(parts.indices, id: \.self) { index in
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(MediaFetchTheme.secondaryText)
                Button(parts[index]) { go("/" + parts[...index].joined(separator: "/")) }.buttonStyle(.link).lineLimit(1)
            }
        }
        .font(.caption)
    }

    private func row(_ entry: OpenListEntry) -> some View {
        HStack(spacing: 10) {
            Toggle("", isOn: Binding(get: { selection.contains(entry.path) }, set: { on in
                if on { selection.insert(entry.path) } else { selection.remove(entry.path) }
            }))
            .labelsHidden()
            .toggleStyle(.checkbox)
            Image(systemName: entry.isDirectory ? "folder.fill" : "doc").foregroundStyle(entry.isDirectory ? MediaFetchTheme.cloudAccent : MediaFetchTheme.secondaryText)
            Text(entry.name).foregroundStyle(MediaFetchTheme.primaryText).lineLimit(1).truncationMode(.middle)
            Spacer()
            if !entry.isDirectory {
                Text(ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file)).font(.caption).foregroundStyle(MediaFetchTheme.secondaryText)
                Button { download([entry]) } label: { Image(systemName: "arrow.down.circle") }.buttonStyle(.borderless).help("下载")
            } else {
                Button { download([entry]) } label: { Image(systemName: "arrow.down.circle") }.buttonStyle(.borderless).help("下载整个文件夹")
            }
        }
        .padding(.vertical, 5)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if entry.isDirectory { go(entry.path) } }
    }

    private func go(_ newPath: String) {
        selection = []
        path = newPath
    }

    private func load(refresh: Bool = false) {
        loading = true
        error = nil
        Task {
            defer { loading = false }
            do { entries = try await service.list(path, refresh: refresh).sorted { ($0.isDirectory ? 0 : 1, $0.name) < ($1.isDirectory ? 0 : 1, $1.name) } }
            catch { self.error = error.localizedDescription; entries = [] }
        }
    }

    private func export(_ items: [OpenListEntry], as format: CloudLinkExport) {
        exporting = true
        Task {
            defer { exporting = false }
            do {
                let links = try await service.exportLinks(items)
                guard !links.isEmpty else { error = String(localized: "所选文件夹里没有文件"); return }
                let panel = NSSavePanel()
                panel.nameFieldStringValue = "sooogood-links.\(format.fileExtension)"
                panel.message = String(localized: "链接有时效，导出后请尽快使用；文件里可能含登录 Cookie，不要分享。")
                guard panel.runModal() == .OK, let url = panel.url else { return }
                try format.render(links).write(to: url, atomically: true, encoding: .utf8)
                if format == .curl {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
                } else {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                }
                error = nil
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch { self.error = error.localizedDescription }
        }
    }

    private func download(_ items: [OpenListEntry]) {
        Task {
            do {
                let jobs = try await service.download(items)
                error = nil
                selection = []
                if jobs.isEmpty { error = String(localized: "所选文件夹里没有文件") }
            } catch { self.error = error.localizedDescription }
        }
    }
}

// MARK: - Accounts

struct CloudAccounts: View {
    @ObservedObject var service: CloudService
    @State private var provider: CloudProvider = .baidu
    @State private var driverName = ""
    @State private var values: [String: String] = [:]
    @State private var saving = false
    @State private var error: String?
    @State private var pendingRemoval: OpenListStorage?
    @State private var webLogin: CloudProvider?

    private let accountProviders: [CloudProvider] = [.baidu, .quark, .aliyun, .pan115, .pan123, .tianyi, .thunder, .uc, .pikpak,
                                                      .dropbox, .googleDrive, .oneDrive, .mega, .terabox, .lanzou]

    var body: some View {
        if !service.engineInstalled {
            OpenListMissingPanel()
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    MediaFetchPanel {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("已添加").font(.headline).foregroundStyle(MediaFetchTheme.primaryText)
                            let accounts = service.storages.filter { !$0.isShareMount }
                            if accounts.isEmpty {
                                Text("还没有网盘账号").font(.subheadline).foregroundStyle(MediaFetchTheme.secondaryText)
                            }
                            ForEach(accounts) { storage in
                                HStack {
                                    Image(systemName: storage.isWorking ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                        .foregroundStyle(storage.isWorking ? MediaFetchTheme.success : MediaFetchTheme.warning)
                                    Text(storage.mountPath).foregroundStyle(MediaFetchTheme.primaryText)
                                    Text(storage.driver).font(.caption).foregroundStyle(MediaFetchTheme.secondaryText)
                                    if !storage.isWorking { Text(storage.status).font(.caption).foregroundStyle(MediaFetchTheme.warning).lineLimit(1) }
                                    Spacer()
                                    Button("移除") { pendingRemoval = storage }.buttonStyle(.link)
                                }
                            }
                            let shares = service.storages.filter(\.isShareMount)
                            if !shares.isEmpty {
                                Text("已打开的分享：\(shares.count) 个").font(.caption).foregroundStyle(MediaFetchTheme.secondaryText)
                            }
                        }
                    }
                    addForm
                    Text("账号凭据（Cookie、Refresh Token 等）由你从网盘官网或官方授权页取得，只写入本机 OpenList 的数据库，Sooogood 不上传也不记录到日志。下载速度受网盘会员等级限制，Sooogood 不绕过任何网盘的限速或付费机制。")
                        .font(.caption).foregroundStyle(MediaFetchTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .task { _ = try? await service.ensureEngine(); pickDriver() }
            .onChange(of: provider) { _, _ in pickDriver() }
            .sheet(item: $webLogin) { provider in
                CloudWebLoginSheet(provider: provider) { cookie in
                    webLogin = nil
                    guard let cookie, let driver = service.driver(named: driverName) else { return }
                    values["cookie"] = cookie
                    save(driver)
                }
            }
            .onChange(of: service.drivers.count) { _, _ in pickDriver() }
            .confirmationDialog("移除这个网盘账号？", isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })) {
                Button("移除", role: .destructive) {
                    guard let storage = pendingRemoval else { return }
                    Task { do { try await service.removeAccount(storage) } catch { self.error = error.localizedDescription } }
                }
            } message: {
                Text("只移除 Sooogood 里的登录，不影响网盘里的文件和已下载的文件。")
            }
        }
    }

    private var addForm: some View {
        MediaFetchPanel {
            VStack(alignment: .leading, spacing: 10) {
                Text("添加网盘账号").font(.headline).foregroundStyle(MediaFetchTheme.primaryText)
                HStack(spacing: 6) {
                    Image(systemName: "key").foregroundStyle(MediaFetchTheme.cloudAccent)
                    Text(provider.signInHint).font(.caption).foregroundStyle(MediaFetchTheme.secondaryText)
                    Link(String(localized: "查看图文说明"), destination: provider.signInGuide).font(.caption)
                }
                HStack {
                    Picker("网盘", selection: $provider) {
                        ForEach(accountProviders, id: \.self) { Text($0.displayName).tag($0) }
                    }
                    .frame(maxWidth: 240)
                    let available = provider.accountDrivers.filter { service.driver(named: $0) != nil }
                    if available.count > 1 {
                        Picker("方式", selection: $driverName) {
                            ForEach(available, id: \.self) { Text($0).tag($0) }
                        }
                        .frame(maxWidth: 240)
                    }
                }
                if let driver = service.driver(named: driverName), CloudWebLogin.site(for: provider) != nil,
                   driver.fields.contains(where: { $0.name == "cookie" }) {
                    HStack(spacing: 8) {
                        Button("在应用内登录\(provider.displayName)…") { webLogin = provider }
                            .buttonStyle(.borderedProminent).tint(MediaFetchTheme.cloudAccent).disabled(saving)
                        Text("用官网页面登录（账号密码或手机 App 扫码），登录后自动取得 Cookie，不用手动复制。")
                            .font(.caption).foregroundStyle(MediaFetchTheme.secondaryText)
                    }
                }
                if let driver = service.driver(named: driverName) {
                    ForEach((driver.fields.filter(\.required) + driver.fields.filter { !$0.required && Self.usefulOptional.contains($0.name) })
                        .filter { !OpenListClient.isHiddenAccountField($0, driver: driver.name) }) { field in
                        fieldRow(field)
                    }
                    HStack {
                        Button("保存并连接") { save(driver) }
                            .buttonStyle(.borderedProminent).tint(MediaFetchTheme.cloudAccent).disabled(saving)
                        if saving { ProgressView().controlSize(.small) }
                    }
                } else if service.engineStatus == .running && !service.drivers.isEmpty {
                    Text("当前网盘引擎版本不支持 \(provider.displayName)").font(.caption).foregroundStyle(MediaFetchTheme.warning)
                } else {
                    ProgressView().controlSize(.small)
                }
                if let error { Text(error).font(.caption).foregroundStyle(MediaFetchTheme.danger) }
            }
        }
    }

    static let usefulOptional: Set<String> = ["root_folder_path", "root_folder_id", "use_online_api", "order_by"]

    @ViewBuilder
    private func fieldRow(_ field: OpenListDriverField) -> some View {
        let binding = Binding(get: { values[field.name] ?? field.defaultValue }, set: { values[field.name] = $0 })
        HStack(alignment: .firstTextBaseline) {
            Text(field.name).font(.caption.monospaced()).frame(width: 160, alignment: .leading).foregroundStyle(MediaFetchTheme.secondaryText)
            if !field.options.isEmpty {
                Picker("", selection: binding) { ForEach(field.options, id: \.self) { Text($0).tag($0) } }.labelsHidden()
            } else if field.type == "bool" {
                Toggle("", isOn: Binding(get: { binding.wrappedValue == "true" }, set: { binding.wrappedValue = $0 ? "true" : "false" })).labelsHidden()
            } else if field.isSecret {
                SecureField(field.help.isEmpty ? field.name : field.help, text: binding).textFieldStyle(.roundedBorder)
            } else {
                TextField(field.help.isEmpty ? field.name : field.help, text: binding).textFieldStyle(.roundedBorder)
            }
        }
    }

    private func pickDriver() {
        let available = provider.accountDrivers.filter { service.driver(named: $0) != nil }
        if !available.contains(driverName) { driverName = available.first ?? "" }
        values = [:]
    }

    private func save(_ driver: OpenListDriver) {
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                try await service.addAccount(provider: provider, driver: driver.name, values: values)
                values = [:]
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

// MARK: - In-app drive login

extension CloudProvider: @retroactive Identifiable {
    public var id: String { rawValue }
}

/// The drive's own login page in a throwaway WebKit session: nothing is kept
/// in the app's web storage, and no form field is read. When the session
/// cookie appears, the drive's cookies are handed to OpenList as the account.
@MainActor
final class CloudWebLoginModel: NSObject, ObservableObject, WKNavigationDelegate, WKHTTPCookieStoreObserver {
    let provider: CloudProvider
    @Published var cookie: String?
    @Published var host = ""
    @Published var loading = false
    let webView: WKWebView

    init(provider: CloudProvider) {
        self.provider = provider
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: .zero, configuration: configuration)
        // Drive sites offer their full login (QR code included) to desktop Chrome.
        webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
        super.init()
        webView.navigationDelegate = self
        configuration.websiteDataStore.httpCookieStore.add(self)
    }

    func load() {
        guard let site = CloudWebLogin.site(for: provider) else { return }
        loading = true
        webView.load(URLRequest(url: site.page))
    }

    nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        Task { @MainActor in await self.check() }
    }

    func check() async {
        let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        cookie = CloudWebLogin.cookieHeader(cookies, for: provider)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { host = webView.url?.host ?? "" }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loading = false
        Task { await check() }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { loading = false }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { loading = false }
}

private struct CloudLoginWebView: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

struct CloudWebLoginSheet: View {
    @StateObject private var model: CloudWebLoginModel
    let done: (String?) -> Void

    init(provider: CloudProvider, done: @escaping (String?) -> Void) {
        _model = StateObject(wrappedValue: CloudWebLoginModel(provider: provider))
        self.done = done
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "person.crop.circle.badge.checkmark").font(.title2).foregroundStyle(MediaFetchTheme.cloudAccent)
                VStack(alignment: .leading, spacing: 3) {
                    Text("登录\(model.provider.displayName)").font(.title3.bold())
                    Label(model.host.isEmpty ? String(localized: "官网页面") : model.host, systemImage: "lock").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if model.loading { ProgressView().controlSize(.small) }
                Button("重新载入", systemImage: "arrow.clockwise") { model.load() }
                Button("取消") { done(nil) }
            }
            .padding(16)
            Divider()
            CloudLoginWebView(webView: model.webView).frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack(spacing: 12) {
                Image(systemName: model.cookie == nil ? "hourglass" : "checkmark.circle.fill")
                    .foregroundStyle(model.cookie == nil ? MediaFetchTheme.secondaryText : MediaFetchTheme.success)
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.cookie == nil ? String(localized: "在上方登录（账号密码，或用手机 App 扫页面上的二维码）")
                                             : String(localized: "已登录，可以保存"))
                        .font(.callout)
                    Text("这个窗口不保存任何网页数据。登录信息只写入本机 OpenList，Sooogood 不读取你输入的账号密码。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("保存并连接") { done(model.cookie) }
                    .buttonStyle(.borderedProminent).tint(MediaFetchTheme.cloudAccent)
                    .disabled(model.cookie == nil)
            }
            .padding(16)
        }
        .frame(minWidth: 820, idealWidth: 900, minHeight: 620, idealHeight: 720)
        .onAppear { model.load() }
    }
}

// MARK: - Play while downloading

/// Opens the front of a file that is still downloading in a player. Chunks
/// arrive front to back, so once a few megabytes sit at the start without a
/// gap, a player can begin while the rest comes in.
enum PlayWhileDownloading {
    static let mediaExtensions: Set<String> = ["mp4", "m4v", "mov", "mkv", "webm", "avi", "ts", "m2ts", "flv", "wmv", "mpg", "mpeg",
                                               "mp3", "m4a", "aac", "flac", "wav", "aif", "aiff", "ogg", "opus"]
    static let minimumBytes: Int64 = 16 << 20
    private static let players = ["com.colliderli.iina", "org.videolan.vlc", "io.mpv"]

    static func canPlay(_ job: CloudJob) -> Bool {
        guard job.state == .downloading, job.partFilePath != nil else { return false }
        guard mediaExtensions.contains((job.title as NSString).pathExtension.lowercased()) else { return false }
        return (job.contiguous ?? 0) >= min(minimumBytes, job.total ?? minimumBytes)
    }

    static func open(_ job: CloudJob) {
        guard let part = job.partFilePath else { return }
        // Players pick their demuxer by extension, so a link with the real one
        // points at the growing part file.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SooogoodPlay", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let link = folder.appendingPathComponent(job.id.uuidString.prefix(8) + "-" + job.title)
        try? FileManager.default.removeItem(at: link)
        do { try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: part)) }
        catch { return }
        let workspace = NSWorkspace.shared
        if let player = players.lazy.compactMap({ workspace.urlForApplication(withBundleIdentifier: $0) }).first {
            workspace.open([link], withApplicationAt: player, configuration: NSWorkspace.OpenConfiguration())
        } else {
            workspace.open(link)
        }
    }
}
#endif
