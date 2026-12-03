# Credits

**AB Download Manager** was created by **Amir Hossein Ghasemi** ([amir1376](https://github.com/amir1376)) and contributors.

- Original project: https://github.com/amir1376/ab-download-manager
- License: Apache License 2.0 (see [LICENSE](LICENSE))

This repository is an independent, unofficial iOS port written in SwiftUI. It re-implements the original's download engine design and feature set for iOS:

- Segmented multi-connection downloads (default 8 connections, 512 KB minimum part size)
- Download queues (default 3 at once) and schedulable state persistence
- File categories with per-category folders
- HLS download support
- Per-download HTTP credentials (headers)

Additional integrations in this port (debrid services TorBox, Premiumize and Real-Debrid, yt-dlp server support, and public Telegram post downloads) follow the same spirit: your keys and servers, your device, no tracking.
