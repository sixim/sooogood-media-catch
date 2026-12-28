// Shared by the background worker and the popup. No network requests are made:
// links are handed to the app through the local sooogood:// URL scheme.
const api = globalThis.browser ?? globalThis.chrome;

const DEFAULTS = {
  captureDownloads: false,
  minSizeMB: 5,
  extensions: "zip rar 7z tar gz dmg pkg iso exe msi apk mkv mp4 mov mxf braw r3d wav flac pdf cube"
};

async function settings() {
  return { ...DEFAULTS, ...(await api.storage.local.get(Object.keys(DEFAULTS))) };
}

const SHARE_HOSTS = /(^|\.)(pan\.baidu\.com|yun\.baidu\.com|pan\.quark\.cn|drive\.uc\.cn|aliyundrive\.com|alipan\.com|pan\.xunlei\.com|115\.com|115cdn\.com|123pan\.com|123pan\.cn|cloud\.189\.cn|lanzou[a-z]*\.com|ilanzou\.com|mypikpak\.com|dropbox\.com|drive\.google\.com|1drv\.ms|mega\.nz|terabox\.com)$/i;

function isInteresting(href) {
  if (!href) return false;
  if (href.startsWith("magnet:?")) return true;
  let url;
  try { url = new URL(href); } catch { return false; }
  if (!/^https?:$/.test(url.protocol)) return false;
  if (SHARE_HOSTS.test(url.hostname) && /\/(s|t|scl|file|folder|d)\//.test(url.pathname + "/")) return true;
  return /\.(torrent|zip|rar|7z|tar|gz|tgz|dmg|pkg|iso|exe|msi|apk|mkv|mp4|mov|mxf|braw|r3d|wav|aiff?|flac|pdf|cube|exr|safetensors|gguf)$/i.test(url.pathname);
}

/// Builds sooogood://add?… ; cookies are never included.
function appURL(urls, { referer, filename, kind } = {}) {
  const query = new URLSearchParams();
  for (const url of urls.slice(0, 200)) query.append("url", url);
  if (referer && /^https?:/.test(referer)) query.set("referer", referer);
  if (filename) query.set("filename", filename);
  if (kind) query.set("kind", kind);
  return "sooogood://add?" + query.toString();
}

/// Opening the custom scheme from the active tab shows the browser's
/// "open Sooogood Media Catch?" prompt and keeps the page where it is.
async function sendToApp(urls, options = {}) {
  if (!urls.length) return;
  const target = appURL(urls, options);
  const [tab] = await api.tabs.query({ active: true, currentWindow: true });
  if (tab?.id !== undefined && /^https?:/.test(tab.url ?? "")) {
    await api.tabs.update(tab.id, { url: target });
  } else {
    await api.tabs.create({ url: target, active: false });
  }
}
