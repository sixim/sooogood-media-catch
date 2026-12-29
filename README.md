# Sooogood Media Catch

**English** · [Français](docs/README.fr.md) · [Deutsch](docs/README.de.md) · [日本語](docs/README.ja.md) · [한국어](docs/README.ko.md) · [中文](docs/README.zh-Hans.md)

A local-first macOS app for creators: save the best media streams a platform actually provides, download music in its original quality with tags, covers and lyrics, and hand everything to DaVinci Resolve as verifiable packages — every file with a SHA-256 manifest.

![Home](docs/images/home.png)

## Install in one line

Paste into Terminal (or hand it to an AI agent):

```bash
curl -fsSL https://raw.githubusercontent.com/sixim/sooogood-media-catch/main/install.sh | bash
```

It downloads the latest release (universal: Apple silicon + Intel), verifies its SHA-256 and code signature, installs to /Applications and installs yt-dlp, FFmpeg and deno with [Homebrew](https://brew.sh). No sudo, no prompts. For agents — also registers the MCP server with Claude Code:

```bash
curl -fsSL https://raw.githubusercontent.com/sixim/sooogood-media-catch/main/install.sh | bash -s -- --with-mcp
```

Other options: `--no-deps`, `--dir <folder>`, `--version vX.Y.Z`, `--open`. The app is ad-hoc signed (not notarized); if you download the zip from the Releases page in a browser instead, open it the first time with right-click → Open.

## Highlights

- **Video** — YouTube, Vimeo, Bilibili, Youku, HLS / DASH and the ~1,700 sites supported by [yt-dlp](https://github.com/yt-dlp/yt-dlp). A format inspector shows every stream (resolution, fps, codec, bitrate, size) before you download. Highest-quality mode merges the best video and audio without re-encoding.
- **Music download** — NetEase Cloud Music and QQ Music songs, albums, playlists, artists and charts. Quality follows your own account (up to lossless / Hi-Res for members). Tags, cover art and lyrics are written into the file, the real audio quality is measured after download, and songs you already have are detected and skipped.
- **Verifiable packages** — every download gets its own folder and a `manifest.json` with source, formats, tool versions and the SHA-256 of each file.
- **DaVinci Resolve** — one click imports a package into the current project's media pool (music lands in *Sooogood › Music › album*), with source, artist, album, measured quality and checksums as clip metadata.
- **Creator toolbox** — hardware ProRes Proxy / LT / 422, DNxHR, H.264 proxies, HEVC, lossless audio extraction, WAV, GIF and on-device whisper.cpp transcription.
- **Courses & playlists** — YouTube playlists, Udemy and Bilibili courses expand by chapter; DRM-protected lessons are skipped.
- **Torrents** — magnet links and `.torrent` files through a private, local Transmission engine, with file selection, sequential download and seeding limits.
- **RSS auto-download** — subscribe to tracker / release-group feeds (RSS, Atom, nyaa / torrent extensions) with include / exclude / regex / size rules and a smart "once per episode" filter. Subscribing never floods the queue with the backlog.
- **Cloud drives & direct links** — share links from Baidu, Quark, UC, Aliyun, Thunder, 115, 123, Tianyi, Lanzou, PikPak, Dropbox, Google Drive, OneDrive, MEGA and TeraBox. The access code is picked up from the share text. Drive accounts and shares go through a private local [OpenList](https://github.com/OpenListTeam/OpenList) engine (loopback only, admin password in the Keychain). Browse a drive and download files or whole folders. Quark and UC shares download **without saving them to your own drive** first. Sign in to Quark, UC, 115 and TeraBox **inside the app** on the drive's own page (password or phone-app QR scan); the cookie is picked up for you. Share pages that only show a QR code can be read from a screenshot.
- **Download manager** — multi-connection downloads in ordered chunks (so you can **play a video while it downloads** in IINA / VLC), resume across restarts, automatic retry of network failures, expired-link refresh, retries, speed limits, a disk-space check before a whole folder is queued, fewer connections on spinning hard disks, link export for curl / aria2c, no overwrites and a SHA-256 manifest per download. Connections are kept low for drives that police them (Baidu, Quark…). Drive speed limits and paid tiers are never bypassed.
- **Auto-capture** — optional clipboard watching that offers copied share links, files, magnets and video links. There is also a Chrome / Firefox extension (`BrowserExtension/`) with context menus, page link scanning and optional download takeover, using a local `sooogood://` URL with no cookies. Every browser request asks before anything is added.
- **AI agents (MCP)** — `sooogood-mcp` lets Claude Code, Hermes and other agents analyze, queue, check and send to Resolve. No delete operations are exposed.
- **Move to…** — move finished packages to another folder or disk; copies across disks are verified against the manifest before the original is removed.
- **Six languages** — English, Français, Deutsch, 日本語, 한국어, 中文.

| Video analysis | Music download |
|---|---|
| ![Video](docs/images/video.png) | ![Music](docs/images/music.png) |

| Downloads | Toolbox |
|---|---|
| ![Downloads](docs/images/downloads.png) | ![Toolbox](docs/images/toolbox.png) |

| Cloud & direct links: 8 connections per file |
|---|
| ![Cloud & direct links](docs/images/cloud.png) |

## Promo kit

**v0.23 kit, Chinese and English:** five 3:4 cards for Instagram / Xiaohongshu, a 16:9 image for X / Weibo, a GitHub social preview, and ready-to-post copy for each platform. Files: [docs/promo/v0.23](docs/promo/v0.23/) (images in `out/`, copy in [social-posts.md](docs/promo/v0.23/social-posts.md)) · rebuild with `docs/promo/v0.23/render.sh`.

| | | | | |
|---|---|---|---|---|
| <img src="docs/promo/v0.23/out/en-01-cover-1080x1440@2x.png" width="150"> | <img src="docs/promo/v0.23/out/en-02-cloud-1080x1440@2x.png" width="150"> | <img src="docs/promo/v0.23/out/en-03-engine-1080x1440@2x.png" width="150"> | <img src="docs/promo/v0.23/out/en-04-auto-1080x1440@2x.png" width="150"> | <img src="docs/promo/v0.23/out/en-05-privacy-1080x1440@2x.png" width="150"> |

Earlier nine-card grid:

Nine 1080×1080 cards for social posts (a 3×3 grid, in order). Files: [docs/promo](docs/promo/) · rebuild with `python3 Scripts/build_promo.py`.

| | | |
|---|---|---|
| <img src="docs/promo/01.png" width="260"> | <img src="docs/promo/02.png" width="260"> | <img src="docs/promo/03.png" width="260"> |
| <img src="docs/promo/04.png" width="260"> | <img src="docs/promo/05.png" width="260"> | <img src="docs/promo/06.png" width="260"> |
| <img src="docs/promo/07.png" width="260"> | <img src="docs/promo/08.png" width="260"> | <img src="docs/promo/09.png" width="260"> |

## Requirements

- macOS 14 Sonoma or later
- [Homebrew](https://brew.sh) for the command-line engines (the app never downloads executables itself):

```bash
brew install yt-dlp ffmpeg deno
```

Optional, only for the matching features:

```bash
brew install transmission-cli whisper-cpp openlist
```

## Build and run

```bash
git clone https://github.com/sixim/sooogood-media-catch.git
cd sooogood-media-catch
./Scripts/package_app.sh
open "dist/Sooogood Media Catch.app"
```

For development: `swift run SooogoodMediaCatch`. Tests: `swift test`.

Connect an AI agent (the exact path is also shown in *Settings › AI Agent*):

```bash
claude mcp add sooogood -- "/path/to/Sooogood Media Catch.app/Contents/MacOS/sooogood-mcp"
```

## Sign-in and privacy

- Site sign-in happens in a separate in-app WebKit window per platform, or by reusing the session of a browser you choose. Cookies are only exported to a private temporary file for the local engine and deleted afterwards; history and manifests never contain cookie data.
- Spotify is used through official OAuth (PKCE) for track identity and order only; tokens live in the macOS Keychain. Spotify audio is never downloaded.
- No telemetry, ads or tracking. Nothing is uploaded to any Sooogood server.

## Limits, on purpose

- No DRM circumvention (Netflix titles, protected Spotify audio, DRM course lessons are refused or skipped).
- Music quality depends on your own account. Tracks a platform has no rights to are flagged as such, and region checks are not bypassed.
- QQ Music works with a QQ-number sign-in; WeChat sign-in is not supported by the download engine.
- Sites change often — keep yt-dlp current with `brew upgrade yt-dlp`.
- Cloud-drive speed follows your own membership. Speed limits, captchas and paid tiers are not bypassed, and credentials are only those you obtain from the drive itself.

**Only download content you own, are licensed for, or that the platform explicitly allows you to save.**

## License

GPL-3.0 — see [LICENSE](LICENSE). The external engines (yt-dlp, FFmpeg, deno, Transmission, whisper.cpp) are not bundled; they are installed separately with Homebrew and keep their own licenses.

## Documentation

- [Architecture](ARCHITECTURE.md) — modules and dependency rules
- [Developer guide (Chinese)](docs/DEVELOPMENT.zh-Hans.md) — profiles, packaging, release checks, platform details
- [Changelog](CHANGELOG.md)
- [Brochure](docs/brochure/) — two-page PDF in six languages ([EN](docs/brochure/Sooogood-Media-Catch-en.pdf) · [FR](docs/brochure/Sooogood-Media-Catch-fr.pdf) · [DE](docs/brochure/Sooogood-Media-Catch-de.pdf) · [JA](docs/brochure/Sooogood-Media-Catch-ja.pdf) · [KO](docs/brochure/Sooogood-Media-Catch-ko.pdf) · [中文](docs/brochure/Sooogood-Media-Catch-zh-Hans.pdf)); rebuild with `python3 Scripts/build_brochure.py`

---

Screenshot of *Big Buck Bunny* © Blender Foundation, [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/).
