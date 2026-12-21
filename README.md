<p align="center">
  <img src="DFDM/AppIcon1024.png" width="120" alt="DF Download Manager app icon">
</p>

<h1 align="center">DF Download Manager</h1>

<p align="center">An iOS fork of <b>AB Download Manager</b> for iPhone and iPad | multi-connection part downloads, queues, categories, a built-in browser with download capture, debrid services, YT-DLP and Telegram downloads.</p>

<p align="center">
  <img src="https://img.shields.io/badge/Platform-iOS%2018.4%2B-897BFF" alt="Platform: iOS 18.4+">
  <a href="https://github.com/c12n/DFDownloadManager-iOS/releases/latest"><img src="https://img.shields.io/github/v/release/c12n/DFDownloadManager-iOS?label=Latest%20release&color=897BFF" alt="Latest release"></a>
  <a href="https://github.com/c12n/DFDownloadManager-iOS/releases"><img src="https://img.shields.io/github/downloads/c12n/DFDownloadManager-iOS/total?label=Downloads&color=897BFF" alt="Downloads"></a>
  <img src="https://img.shields.io/github/license/c12n/DFDownloadManager-iOS?color=897BFF" alt="License: Apache-2.0">
</p>

<p align="center">
  📥 <a href="https://github.com/c12n/DFDownloadManager-iOS/releases/latest"><b>Download v0.4.0</b></a> · 🐛 <a href="https://github.com/c12n/DFDownloadManager-iOS/issues"><b>Report an issue</b></a> · ⬆️ <a href="https://github.com/amir1376/ab-download-manager"><b>Original project</b></a>
</p>

`v0.4.0` | The app is now called DF Download Manager, with a new bundle ID (`com.c12n.dfdm`), so it installs beside the old AB Download Manager build instead of replacing it; queue, settings and debrid keys do not carry over. New in this release: a built-in browser with download capture. Browse, log in, tap a file link or open the media finder, and the download joins the queue carrying your browser session (cookies bound to that host only, referer, user agent), so login-walled files keep working. Bookmarks, history, desktop-site toggle, long-press download, magnet capture and stream sniffing included.

`v0.3.0` | Triple-model audit release (shipped under the old name): every confirmed bug from ChatGPT Astra 6.3, Claude Opus 5.5 and Gemini Neon fixed. Credential safety (headers bound to their host and kept in the Keychain), byte-range and ETag integrity checks, relaunch recovery, debrid routing fixes, Telegram on telesco.pe, and signed-build/App Group fixes.

> [!NOTE]
> **Fork.** DF Download Manager is an iOS fork of [AB Download Manager](https://github.com/amir1376/ab-download-manager) by Amir Hossein Ghasemi and contributors. It re-implements the original's download engine design and feature set in SwiftUI for iOS, and adds the built-in browser, debrid, YT-DLP and Telegram routes. It is not affiliated with the original project. The original is Apache License 2.0, and this fork keeps that license and credit. See [CREDITS.md](CREDITS.md).

---

## 🌟 Features

| **Built-in browser**<br>Address bar with search, bookmarks and history, desktop-site toggle, pull to refresh. File links, attachment responses and long-press offer a download; the media finder lists streams and files the page loads. Captured downloads carry the browser session, so files behind a login work in the queue. | **Part downloads**<br>Files split into parts that download at once over multiple connections (16 by default, up to 32), with a 512 KB minimum part size, exactly like the original. Per-part progress shows in the list and in a parts map on the detail screen. |
| :--- | :--- |
| **Queue**<br>Downloads run a few at a time (3 by default) and the rest wait their turn. Pause, resume, retry, pause all and resume all, with state and progress saved across relaunches. | **Categories**<br>The original's categories (Compressed, Programs, Videos, Music, Documents, Other) sort every file into its own folder under Files, with status and category filters and search. |
| **Batch add**<br>Paste one link per line to queue a whole batch at once. A share extension adds links from any app's share sheet. | **Debrid built in**<br>TorBox, Premiumize and Real-Debrid: add your key in Settings and tap Test. Supported hoster links are fetched through your service automatically, and magnet links and .torrent files are downloaded through it. |
| **YT-DLP and Telegram**<br>Video sites work through your own yt-dlp server (format picker included, downloads run in the app's own engine). Public Telegram post links (t.me/channel/123) download directly, the TDL way. | **HLS streams**<br>.m3u8 links download as streams and are saved as MP4. |
| **Per-download options**<br>Custom connections per download, and per-download request headers (User-Agent, Referer, Cookie, Authorization) for links that need them. Headers are bound to their host and kept in the Keychain. | **Controls**<br>Global speed limit, Wi-Fi only downloads, keep-screen-awake, light and dark appearance, completion notifications, and a checksum tool (MD5 and SHA-256) on finished files. |
| **Background downloads**<br>File downloads run on iOS's background transfer system, so they keep going with the app closed and are picked up again on the next launch. | **Private by design**<br>No account, no ads, no analytics, no tracking. Debrid keys and download headers stay in the iOS Keychain on your device. Browser cookies are attached only to downloads you capture, and sent only to that download's host. |

---

## 🚀 Installation

### iOS (sideload)

1. Download `DFDM-0.4.0.ipa` from the [latest release](https://github.com/c12n/DFDownloadManager-iOS/releases/latest).
2. Install it with Feather, AltStore, SideStore, or your preferred sideloading tool.
3. Open DF Download Manager and add a link with the + button, or tap the globe to browse and capture a download.

> [!NOTE]
> **Renamed in v0.4.0.** The bundle ID changed from `com.c12n.abdm` to `com.c12n.dfdm`, so this installs as a new app next to the old one. Your old queue, settings and debrid keys stay in the old app; re-add your keys in Settings, then delete the old app when you are done with it.

---

## ⚖️ iOS differences

A few things work differently from the Android and desktop originals, because iOS does not allow them:

- There is no foreground service or reboot resume on iOS. File downloads use the background transfer system instead; an HLS download interrupted by a relaunch settles as paused and can be resumed.
- There is no browser extension on iOS, so Safari downloads cannot be intercepted. The built-in browser covers capture inside DF Download Manager, and the share extension covers links from any other app.
- yt-dlp is a Python program that spawns processes, so it cannot run inside an iOS app. DF Download Manager talks to a yt-dlp server you run yourself (the standard youtube-dl-server API) and downloads the files itself.
- Telegram downloads cover public posts. Private posts need a logged-in Telegram session, which a sandboxed app cannot hold; tdl on a computer remains the tool for those.

---

## 🔒 Privacy

- Downloads, browser history and bookmarks stay on your device.
- Captured browser cookies are stored in the Keychain with the download, sent only to that download's host, and never over plain http.
- Debrid keys stay in the iOS Keychain. No analytics, no tracking, no third-party servers beyond the services you configure.

---

## 🛠️ Building

Open `DFDM.xcodeproj` in Xcode, pick your signing team, and build. The app target is `DFDM` (bundle `com.c12n.dfdm`) with a share extension (`com.c12n.dfdm.ShareExtension`), App Group `group.com.c12n.dfdm`, iOS 18.4+. GitHub Actions builds the unsigned IPA on every push to main.

---

## 🙏 Credits

- **Amir Hossein Ghasemi** | creator of AB Download Manager, the upstream project DF Download Manager is forked from. Upstream: [amir1376/ab-download-manager](https://github.com/amir1376/ab-download-manager)
- **c12n Apps** | this iOS fork: the SwiftUI app, built-in browser, debrid, YT-DLP and Telegram routes, CI and sideload packaging

## 📄 License

Apache License 2.0. See [LICENSE](LICENSE) and [CREDITS.md](CREDITS.md). Copyright (c) 2026 c12n Apps for this fork's code; the original project remains under its authors' copyright.

---

<p align="center">This fork was made using the assistance of Claude Code &amp; ChatGPT Codex.</p>
