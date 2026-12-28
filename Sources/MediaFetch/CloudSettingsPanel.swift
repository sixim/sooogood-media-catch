#if !MEDIAFETCH_STORE_PROFILE
import SwiftUI
import MediaFetchCloud

/// Settings card for the download manager, cloud engine and automatic capture.
struct CloudSettingsPanel: View {
    @EnvironmentObject private var service: CloudService
    @AppStorage(CloudService.maxConcurrentKey) private var maxConcurrent = 3
    @AppStorage(CloudService.connectionsKey) private var connections = 8
    @AppStorage(CloudService.speedLimitKey) private var speedLimit = 0
    @AppStorage(ClipboardWatcher.enabledKey) private var watchClipboard = false
    @AppStorage(ClipboardWatcher.autoAddKey) private var autoAdd = false

    var body: some View {
        MediaFetchPanel {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Image(systemName: "externaldrive.connected.to.line.below")
                        .font(.system(size: 20, weight: .semibold)).foregroundStyle(.white)
                        .frame(width: 42, height: 42)
                        .background(MediaFetchTheme.cloudAccent, in: RoundedRectangle(cornerRadius: 12))
                    VStack(alignment: .leading, spacing: 3) {
                        Text("网盘与直链").font(.title3.bold()).foregroundStyle(MediaFetchTheme.primaryText)
                        Text(service.engineInstalled ? String(localized: "OpenList 引擎 · 只监听本机，管理员密码保存在钥匙串") : String(localized: "直链可用；网盘需要：brew install openlist"))
                            .font(.caption).foregroundStyle(MediaFetchTheme.secondaryText)
                    }
                }
                HStack(spacing: 18) {
                    Stepper("同时下载 \(maxConcurrent) 个", value: $maxConcurrent, in: 1...10)
                        .onChange(of: maxConcurrent) { _, value in service.maxConcurrentJobs = value }
                    Stepper("每个文件 \(connections) 线程", value: $connections, in: 1...32)
                        .onChange(of: connections) { _, value in service.connectionsPerJob = value }
                    HStack {
                        Text("限速 KB/s")
                        TextField(String(localized: "不限"), value: Binding(get: { speedLimit > 0 ? speedLimit : nil },
                                                                           set: { speedLimit = max(0, $0 ?? 0); service.maxBytesPerSecond = Int64(speedLimit) * 1024 }),
                                  format: .number.grouping(.never))
                            .textFieldStyle(.roundedBorder).frame(width: 90)
                    }
                }
                Text("百度、TeraBox 最多 2 线程，夸克、UC、阿里、蓝奏最多 4 线程，避免账号被风控。")
                    .font(.caption).foregroundStyle(MediaFetchTheme.secondaryText)
                Divider()
                Toggle("自动抓取：复制链接后提示添加", isOn: $watchClipboard)
                Toggle("不提示，直接添加", isOn: $autoAdd).disabled(!watchClipboard).padding(.leading, 20)
                Text("识别网盘分享、文件直链、磁力链接和受支持的视频网站。只在本机读取剪贴板；密码管理器复制的内容会被忽略。浏览器扩展发来的链接总是先询问。")
                    .font(.caption).foregroundStyle(MediaFetchTheme.secondaryText).fixedSize(horizontal: false, vertical: true)
            }
            .font(.subheadline)
            .foregroundStyle(MediaFetchTheme.primaryText)
        }
    }
}

/// Banner for links captured from the clipboard or sent by the browser extension.
struct IntakeOfferBanner: View {
    let offer: IntakeOffer
    let onAccept: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: offer.origin == .clipboard ? "doc.on.clipboard.fill" : "puzzlepiece.extension.fill")
                .foregroundStyle(MediaFetchTheme.cloudAccent)
            VStack(alignment: .leading, spacing: 2) {
                Text(offer.origin == .clipboard ? "剪贴板里有可下载的链接" : "浏览器发来下载请求")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(MediaFetchTheme.primaryText)
                Text(offer.summary).font(.caption).foregroundStyle(MediaFetchTheme.secondaryText)
                if case .directFile(let url) = offer.items.first ?? .unsupported("") {
                    Text(url.host ?? "").font(.caption2).foregroundStyle(MediaFetchTheme.secondaryText)
                }
            }
            Spacer()
            Button("忽略", action: onDismiss).buttonStyle(.bordered)
            Button("添加", action: onAccept).buttonStyle(.borderedProminent).tint(MediaFetchTheme.cloudAccent).keyboardShortcut(.defaultAction)
        }
        .padding(14)
        .background(MediaFetchTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(MediaFetchTheme.cloudAccent.opacity(0.4), lineWidth: 1))
        .shadow(color: .black.opacity(0.4), radius: 18, y: 6)
        .frame(maxWidth: 640)
        .padding(.top, 14)
    }
}
#endif
