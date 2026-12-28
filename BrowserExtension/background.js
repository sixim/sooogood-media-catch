// Chrome loads this as a service worker, Firefox as a background script.
if (typeof importScripts === "function") importScripts("shared.js");

const MENU = { link: "sooogood-link", page: "sooogood-page", selection: "sooogood-selection" };

api.runtime.onInstalled.addListener(() => {
  api.contextMenus.removeAll(() => {
    api.contextMenus.create({ id: MENU.link, title: "用 Sooogood 下载此链接", contexts: ["link"] });
    api.contextMenus.create({ id: MENU.page, title: "用 Sooogood 下载本页视频", contexts: ["page", "video", "audio"] });
    api.contextMenus.create({ id: MENU.selection, title: "用 Sooogood 下载选中的链接", contexts: ["selection"] });
  });
});

api.contextMenus.onClicked.addListener(async (info, tab) => {
  const referer = tab?.url;
  if (info.menuItemId === MENU.link && info.linkUrl) {
    await sendToApp([info.linkUrl], { referer });
  } else if (info.menuItemId === MENU.page) {
    await sendToApp([info.srcUrl && /^https?:/.test(info.srcUrl) && !/^blob:/.test(info.srcUrl) ? info.srcUrl : tab.url], { referer });
  } else if (info.menuItemId === MENU.selection && info.selectionText) {
    // Share text keeps its 提取码, so send it as one item when it is a share.
    const text = info.selectionText;
    const links = text.match(/(magnet:\?[^\s"'<>]+|https?:\/\/[^\s"'<>，。]+)/g) ?? [];
    const code = text.match(/(?:提取码|密码|pwd|code)\s*[:：=]?\s*([A-Za-z0-9]{4,8})/i)?.[1];
    const urls = links.map((link) => {
      if (!code || link.startsWith("magnet:")) return link;
      try {
        const url = new URL(link);
        if (SHARE_HOSTS.test(url.hostname) && !url.searchParams.has("pwd")) url.searchParams.set("pwd", code);
        return url.toString();
      } catch { return link; }
    });
    await sendToApp(urls, { referer });
  }
});

// Optional: take over browser downloads that match the size/extension filter.
api.downloads.onCreated.addListener(async (item) => {
  const options = await settings();
  if (!options.captureDownloads) return;
  const url = item.finalUrl || item.url;
  if (!/^https?:/.test(url)) return; // blob:, data: and file: stay with the browser
  const size = item.totalBytes ?? item.fileSize ?? -1;
  const name = (item.filename || new URL(url).pathname.split("/").pop() || "").toLowerCase();
  const extensions = options.extensions.split(/\s+/).filter(Boolean);
  const byExtension = extensions.some((ext) => name.endsWith("." + ext.toLowerCase()));
  const bySize = size >= options.minSizeMB * 1024 * 1024;
  if (!byExtension && !bySize) return;
  try {
    await api.downloads.cancel(item.id);
    await api.downloads.erase({ id: item.id });
  } catch { /* already finished: leave it to the browser */ return; }
  await sendToApp([url], { referer: item.referrer, filename: item.filename?.split(/[\\/]/).pop(), kind: "download" });
});
