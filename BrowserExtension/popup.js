const $ = (id) => document.getElementById(id);

async function activeTab() {
  const [tab] = await api.tabs.query({ active: true, currentWindow: true });
  return tab;
}

$("sendPage").addEventListener("click", async () => {
  const tab = await activeTab();
  if (tab?.url && /^https?:/.test(tab.url)) await sendToApp([tab.url]);
  window.close();
});

$("scan").addEventListener("click", async () => {
  const tab = await activeTab();
  if (!tab?.id) return;
  const [{ result }] = await api.scripting.executeScript({
    target: { tabId: tab.id },
    func: () => {
      const hrefs = [...document.querySelectorAll("a[href]")].map((a) => a.href);
      const text = document.body?.innerText ?? "";
      const inText = text.match(/(magnet:\?xt=urn:bt[a-z]h:[^\s"'<>]+|https?:\/\/[^\s"'<>，。]+)/gi) ?? [];
      return [...new Set([...hrefs, ...inText])];
    }
  });
  const links = (result ?? []).filter(isInteresting).slice(0, 200);
  const list = $("links");
  list.replaceChildren(...links.map((link) => {
    const item = document.createElement("li");
    const box = document.createElement("input");
    box.type = "checkbox";
    box.checked = true;
    box.value = link;
    const text = document.createElement("span");
    text.textContent = link.length > 90 ? link.slice(0, 90) + "…" : link;
    item.append(box, text);
    return item;
  }));
  if (!links.length) list.replaceChildren(Object.assign(document.createElement("li"), { textContent: "本页没有找到可下载的链接" }));
  $("sendLinks").hidden = links.length === 0;
});

$("sendLinks").addEventListener("click", async () => {
  const tab = await activeTab();
  const urls = [...document.querySelectorAll("#links input:checked")].map((box) => box.value);
  await sendToApp(urls, { referer: tab?.url });
  window.close();
});

(async () => {
  const options = await settings();
  $("captureDownloads").checked = options.captureDownloads;
  $("minSizeMB").value = options.minSizeMB;
  $("extensions").value = options.extensions;
  for (const id of ["captureDownloads", "minSizeMB", "extensions"]) {
    $(id).addEventListener("change", () => api.storage.local.set({
      captureDownloads: $("captureDownloads").checked,
      minSizeMB: Math.max(0, Number($("minSizeMB").value) || 0),
      extensions: $("extensions").value
    }));
  }
})();
