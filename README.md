<p align="center">
  <img src="ABDM/AppIcon1024.png" width="120" alt="AB Download Manager iOS app icon">
</p>

<h1 align="center">AB Download Manager for iOS</h1>

<p align="center">The AB Download Manager experience on iPhone and iPad | Multi-connection part downloads, queues, categories, debrid services, YT-DLP and Telegram downloads.</p>

<p align="center">
  <img src="https://img.shields.io/badge/Platform-iOS%2017%2B-897BFF" alt="Platform: iOS 17+">
  <a href="https://github.com/c12n/ABDownloadManager-iOS/releases/latest"><img src="https://img.shields.io/github/v/release/c12n/ABDownloadManager-iOS?label=Latest%20release&color=897BFF" alt="Latest release"></a>
  <a href="https://github.com/c12n/ABDownloadManager-iOS/releases"><img src="https://img.shields.io/github/downloads/c12n/ABDownloadManager-iOS/total?label=Downloads&color=897BFF" alt="Downloads"></a>
  <img src="https://img.shields.io/github/license/c12n/ABDownloadManager-iOS?color=897BFF" alt="License: Apache-2.0">
</p>

<p align="center">
  📥 <a href="https://github.com/c12n/ABDownloadManager-iOS/releases/latest"><b>Download the latest release</b></a> · 🐛 <a href="https://github.com/c12n/ABDownloadManager-iOS/issues"><b>Report an issue</b></a> · ⬆️ <a href="https://github.com/amir1376/ab-download-manager"><b>Original project</b></a>
</p>

`v0.3.0` · Triple-model audit release: every confirmed bug from ChatGPT Astra 6.3, Claude Opus 5.5 and Gemini Neon fixed. Credential safety (headers bound to their host and kept in the Keychain), byte-range and ETag integrity checks, relaunch recovery, debrid routing fixes, Telegram on telesco.pe, and signed-build/App Group fixes.

> [!NOTE]
> **Unofficial port.** This is an independent iOS port of [AB Download Manager](https://github.com/amir1376/ab-download-manager) by Amir Hossein Ghasemi and contributors. It is not affiliated with the original project. The original is Apache License 2.0, and this port keeps that license and credit. See [CREDITS.md](CREDITS.md).

---

## 🌟 Features

| **Part downloads**<br>Files split into parts that download at once over multiple connections (16 by default, up to 32), with a 512 KB minimum part size, exactly like the original. Per-part progress shows in the list and in a parts map on the detail screen. | **Queue**<br>Downloads run a few at a time (3 by default) and the rest wait their turn. Pause, resume, retry, pause all and resume all, with state and progress saved across relaunches. |
| :--- | :--- |
| **Categories**<br>The original's categories (Compressed, Programs, Videos, Music, Documents, Other) sort every file into its own folder under Files, with status and category filters and search. | **Batch add**<br>Paste one link per line to queue a whole batch at once. A share extension adds links from any app's share sheet. |
| **Debrid built in**<br>TorBox, Premiumize and Real-Debrid: add your key in Settings and tap Test. Supported hoster links are fetched through your service automatically, and magnet links and .torrent files are downloaded through it. | **YT-DLP and Telegram**<br>Video sites work through your own yt-dlp server (format picker included, downloads run in the app's engine). Public Telegram post links (t.me/channel/123) download directly, the TDL way. |
| **HLS streams**<br>.m3u8 links download as streams and are saved as MP4. | **Per-download options**<br>Custom connections per download, and per-download request headers (User-Agent, Referer, Cookie, Authorization) for links that need them. |
| **Controls**<br>Global speed limit, Wi-Fi only downloads, keep-screen-awake, light and dark appearance, completion notifications, and a checksum tool (MD5 and SHA-256) on finished files. | **Background downloads**<br>File downloads run on iOS's background transfer system, so they keep going with the app closed and are picked up again on the next launch. |

---

## 🚀 Installation

### iOS (sideload)

1. Download the `.ipa` from the [latest release](https://github.com/c12n/ABDownloadManager-iOS/releases/latest).
2. Install it with your sideloading tool of choice (Feather, AltStore, SideStore, or a signing service).
3. Open AB Download Manager and add a link with the + button.

No account, no ads, no analytics, no tracking. Debrid keys (if you add them) stay in the iOS Keychain on your device.

### Building from source

Open `ABDM.xcodeproj` in Xcode, pick your signing team, and build. The app target is `ABDM` (bundle `com.c12n.abdm`) with a share extension (`com.c12n.abdm.ShareExtension`), App Group `group.com.c12n.abdm`, iOS 17+.

---

## ⚖️ iOS differences

A few things work differently from the Android and desktop originals, because iOS does not allow them:

- There is no foreground service or reboot resume on iOS. File downloads use the background transfer system instead; an HLS download interrupted by a relaunch settles as paused and can be resumed.
- There is no browser extension on iOS. The share extension covers the same flow: share a link to ABDM from any app.
- yt-dlp is a Python program that spawns processes, so it cannot run inside an iOS app. ABDM talks to a yt-dlp server you run yourself (the standard youtube-dl-server API) and downloads the files itself.
- Telegram downloads cover public posts. Private posts need a logged-in Telegram session, which a sandboxed app cannot hold; tdl on a computer remains the tool for those.

---

## 📄 License

Apache License 2.0. See [LICENSE](LICENSE). Original project: [amir1376/ab-download-manager](https://github.com/amir1376/ab-download-manager).
