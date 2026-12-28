#if !MEDIAFETCH_STORE_PROFILE
import AppKit
import SwiftUI
import MediaFetchCore
import MediaFetchTorrent

/// RSS subscriptions and auto-download rules for the Torrent page.
struct RSSView: View {
    @ObservedObject var service: RSSService
    let onClose: () -> Void

    @State private var selectedFeed: UUID?
    @State private var newFeedURL = ""
    @State private var editingRule: RSSRule?
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("RSS 订阅与自动下载", systemImage: "dot.radiowaves.up.forward")
                    .font(.title2.weight(.bold)).foregroundStyle(MediaFetchTheme.primaryText)
                Spacer()
                Button("全部刷新") { Task { await service.refreshAll() } }.disabled(service.feeds.isEmpty)
                Button("完成", action: onClose).keyboardShortcut(.defaultAction)
            }
            Text("订阅 PT/BT 站或字幕组提供的 RSS，按规则自动把新发布的种子交给 Torrent 引擎。首次订阅只记录现有条目，不会一次下载全部旧内容。请只订阅你有权下载和分享的内容。")
                .font(.caption).foregroundStyle(MediaFetchTheme.secondaryText).fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .top, spacing: 14) {
                feedsColumn.frame(width: 300)
                VStack(alignment: .leading, spacing: 14) {
                    rulesPanel
                    itemsPanel
                }
            }
            if let error = service.errorMessage ?? message {
                Text(error).font(.caption).foregroundStyle(MediaFetchTheme.warning)
            }
        }
        .padding(24)
        .frame(minWidth: 980, minHeight: 640, alignment: .topLeading)
        .background(MediaFetchTheme.background)
        .environment(\.colorScheme, .dark)
        .sheet(item: $editingRule) { rule in
            RSSRuleEditor(rule: rule, feeds: service.feeds) { saved in
                service.saveRule(saved)
                editingRule = nil
            } onCancel: { editingRule = nil }
        }
        .onAppear { if selectedFeed == nil { selectedFeed = service.feeds.first?.id } }
    }

    private var feedsColumn: some View {
        MediaFetchPanel {
            VStack(alignment: .leading, spacing: 8) {
                Text("订阅").font(.headline).foregroundStyle(MediaFetchTheme.primaryText)
                HStack {
                    TextField("RSS 地址", text: $newFeedURL).textFieldStyle(.roundedBorder).onSubmit(addFeed)
                    Button("添加", action: addFeed).disabled(newFeedURL.isEmpty)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(service.feeds) { feed in feedRow(feed) }
                    }
                }
                .frame(minHeight: 300)
            }
        }
    }

    private func feedRow(_ feed: RSSFeed) -> some View {
        let selected = selectedFeed == feed.id
        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                Toggle("", isOn: Binding(get: { feed.enabled }, set: { var f = feed; f.enabled = $0; service.updateFeed(f) }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.mini)
                Text(feed.name).lineLimit(1).foregroundStyle(MediaFetchTheme.primaryText)
                Spacer()
                if service.refreshing.contains(feed.id) { ProgressView().controlSize(.small) }
            }
            HStack(spacing: 6) {
                Picker("", selection: Binding(get: { feed.intervalMinutes }, set: { var f = feed; f.intervalMinutes = $0; service.updateFeed(f) })) {
                    ForEach([10, 15, 30, 60, 180, 720], id: \.self) { Text("每 \($0) 分钟").tag($0) }
                }
                .labelsHidden().controlSize(.small).frame(width: 110)
                if let date = feed.lastChecked { Text(date, style: .relative).font(.caption2) }
                Spacer()
                Button { Task { await service.refresh(feed.id) } } label: { Image(systemName: "arrow.clockwise") }.buttonStyle(.borderless)
                Button { service.removeFeed(feed.id); if selected { selectedFeed = service.feeds.first?.id } } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless).help("取消订阅（已下载的不受影响）")
            }
            .foregroundStyle(MediaFetchTheme.secondaryText)
            if let error = feed.lastError { Text(error).font(.caption2).foregroundStyle(MediaFetchTheme.danger).lineLimit(2) }
        }
        .padding(8)
        .background(selected ? MediaFetchTheme.torrentAccent.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
        .onTapGesture { selectedFeed = feed.id }
    }

    private var rulesPanel: some View {
        MediaFetchPanel {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("自动下载规则").font(.headline).foregroundStyle(MediaFetchTheme.primaryText)
                    Spacer()
                    Button("新建规则") { editingRule = RSSRule(name: String(localized: "新规则")) }
                }
                if service.rules.isEmpty {
                    Text("没有规则时只记录条目，不会自动下载。").font(.caption).foregroundStyle(MediaFetchTheme.secondaryText)
                }
                ForEach(service.rules) { rule in
                    HStack {
                        Toggle("", isOn: Binding(get: { rule.enabled }, set: { var r = rule; r.enabled = $0; service.saveRule(r) }))
                            .labelsHidden().toggleStyle(.switch).controlSize(.mini)
                        Text(rule.name).foregroundStyle(MediaFetchTheme.primaryText)
                        Text(rule.mustContain.isEmpty ? String(localized: "全部") : rule.mustContain)
                            .font(.caption.monospaced()).foregroundStyle(MediaFetchTheme.secondaryText).lineLimit(1)
                        if rule.smartEpisodeFilter { Text("每集一次").font(.caption2).foregroundStyle(MediaFetchTheme.torrentAccent) }
                        Spacer()
                        if let date = rule.lastMatch { Text(date, style: .relative).font(.caption2).foregroundStyle(MediaFetchTheme.secondaryText) }
                        Button("编辑") { editingRule = rule }.buttonStyle(.link)
                        Button { service.removeRule(rule.id) } label: { Image(systemName: "trash") }.buttonStyle(.borderless)
                    }
                }
            }
        }
    }

    private var itemsPanel: some View {
        MediaFetchPanel {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("最新条目").font(.headline).foregroundStyle(MediaFetchTheme.primaryText)
                    Spacer()
                    if let id = selectedFeed {
                        Button("对当前条目执行规则") {
                            Task {
                                let done = await service.applyRulesToCurrentItems(id)
                                message = String(localized: "已按规则添加 \(done.count) 个")
                            }
                        }
                        .help("包括订阅前已有的旧条目")
                    }
                }
                let items = selectedFeed.flatMap { service.items[$0] } ?? []
                if items.isEmpty {
                    Text(selectedFeed == nil ? "选择一个订阅" : "刷新后显示条目").font(.caption).foregroundStyle(MediaFetchTheme.secondaryText)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(items) { item in
                            HStack {
                                let downloaded = service.downloadedLog.contains { $0.guid == item.guid }
                                Image(systemName: downloaded ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(downloaded ? MediaFetchTheme.success : MediaFetchTheme.secondaryText)
                                Text(item.title).lineLimit(1).truncationMode(.middle).foregroundStyle(MediaFetchTheme.primaryText)
                                Spacer()
                                if let size = item.size { Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)).font(.caption) }
                                if let date = item.published { Text(date, format: .dateTime.month().day().hour().minute()).font(.caption) }
                                if let page = item.pageURL, let url = URL(string: page) {
                                    Button { NSWorkspace.shared.open(url) } label: { Image(systemName: "safari") }.buttonStyle(.borderless)
                                }
                                Button { Task { do { try await service.download(item) } catch { message = error.localizedDescription } } } label: {
                                    Image(systemName: "arrow.down.circle")
                                }
                                .buttonStyle(.borderless).disabled(!item.hasTorrent)
                            }
                            .foregroundStyle(MediaFetchTheme.secondaryText)
                        }
                    }
                }
                .frame(minHeight: 220)
            }
        }
    }

    private func addFeed() {
        do {
            let feed = try service.addFeed(name: "", url: newFeedURL)
            newFeedURL = ""
            selectedFeed = feed.id
            Task { await service.refresh(feed.id) }
        } catch {
            message = error.localizedDescription
        }
    }
}

struct RSSRuleEditor: View {
    @State var rule: RSSRule
    let feeds: [RSSFeed]
    let onSave: (RSSRule) -> Void
    let onCancel: () -> Void

    var body: some View {
        Form {
            TextField("名称", text: $rule.name)
            Toggle("使用正则表达式", isOn: $rule.useRegex)
            TextField(rule.useRegex ? "必须匹配（正则）" : "必须包含（空格分隔都要有，| 表示或）", text: $rule.mustContain)
            TextField(rule.useRegex ? "排除（正则）" : "排除（任一出现即跳过）", text: $rule.mustNotContain)
            HStack {
                TextField("最小 MB", value: $rule.minSizeMB, format: .number)
                TextField("最大 MB", value: $rule.maxSizeMB, format: .number)
            }
            Toggle("每集只下载一次（智能剧集过滤）", isOn: $rule.smartEpisodeFilter)
                .help("同一集被不同字幕组或分辨率重复发布时，只下载最先出现的那个")
            Toggle("顺序下载", isOn: $rule.sequential)
            Section("适用订阅（不选 = 全部）") {
                ForEach(feeds) { feed in
                    Toggle(feed.name, isOn: Binding(get: { rule.feedIDs.contains(feed.id) }, set: { on in
                        if on { rule.feedIDs.append(feed.id) } else { rule.feedIDs.removeAll { $0 == feed.id } }
                    }))
                }
            }
            HStack {
                Text(rule.downloadDirectory ?? String(localized: "使用 Torrent 默认下载位置")).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("选择…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.canCreateDirectories = true
                    if panel.runModal() == .OK { rule.downloadDirectory = panel.url?.path }
                }
                if rule.downloadDirectory != nil { Button("默认") { rule.downloadDirectory = nil } }
            }
            if !rule.isValid { Text("正则表达式无效").foregroundStyle(MediaFetchTheme.danger) }
            HStack {
                Spacer()
                Button("取消", action: onCancel)
                Button("保存") { onSave(rule) }.keyboardShortcut(.defaultAction).disabled(!rule.isValid || rule.name.isEmpty)
            }
        }
        .formStyle(.grouped)
        .frame(width: 560)
        .padding()
    }
}
#endif
