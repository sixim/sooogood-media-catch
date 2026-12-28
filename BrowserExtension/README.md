# Sooogood Media Catch 浏览器扩展

Chrome / Edge / Brave / Arc（Chromium 121+）和 Firefox 121+ 用同一份代码（Manifest V3）。

## 功能

- 右键菜单：下载此链接、下载本页视频、下载选中的链接（选中整段分享文字时会带上提取码）。
- 工具栏弹窗：抓取当前页的网盘分享、磁力链接和文件直链，勾选后一次发送。
- 可选：接管浏览器下载。超过设定大小或扩展名匹配的下载会交给 Sooogood，享有多线程、断点续传和 SHA-256 清单。

扩展只通过本机的 `sooogood://add?url=…&referer=…&filename=…&kind=download|link` 把链接交给应用，不联网，也不发送 Cookie。应用收到请求后总会先显示确认横幅，所以网页无法静默触发下载。

## 安装（开发者模式）

**Chrome / Edge / Brave / Arc**：打开 `chrome://extensions`，打开“开发者模式”，点“加载已解压的扩展程序”，选择本 `BrowserExtension` 文件夹。

**Firefox**：打开 `about:debugging#/runtime/this-firefox`，点“临时载入附加组件”，选择本文件夹里的 `manifest.json`。正式长期使用需要 Mozilla 签名。

第一次发送时，浏览器会询问是否允许打开 “Sooogood Media Catch”，勾选“始终允许”即可。

## 未包含

Safari 需要用 Xcode 打包成 Safari Web Extension 并签名，本版本没有提供。在 Safari 里可以使用应用的“自动抓取”（复制链接即提示）。
