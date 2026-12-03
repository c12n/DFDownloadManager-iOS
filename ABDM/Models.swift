import Foundation

enum DownloadStatus: String, Codable {
    case queued, downloading, paused, completed, failed
}

/// One byte-range slice of a download. `end` is inclusive; -1 means "to EOF" (unknown total).
struct SegmentInfo: Codable, Equatable {
    var start: Int64
    var end: Int64
    var downloaded: Int64 = 0
    var length: Int64 { end >= 0 ? (end - start + 1) : -1 }
    var isDone: Bool { end >= 0 && downloaded >= length }
}

/// File categories, mirroring AB Download Manager's defaults
/// (DefaultCategories.kt in the original): each category has its own
/// folder inside the app's Downloads folder and a set of extensions.
struct DownloadCategory: Identifiable, Equatable {
    var id: String { name }
    let name: String
    let symbol: String
    let extensions: [String]

    static let compressed = DownloadCategory(
        name: "Compressed", symbol: "doc.zipper",
        extensions: ["zip", "rar", "7z", "tar", "gz", "bz2", "xz", "iso", "dmg", "tgz"])
    static let programs = DownloadCategory(
        name: "Programs", symbol: "app.badge",
        extensions: ["apk", "exe", "msi", "bat", "sh", "jar", "app", "deb", "rpm", "bin", "ipa"])
    static let videos = DownloadCategory(
        name: "Videos", symbol: "film",
        extensions: ["mp4", "avi", "mkv", "mov", "wmv", "flv", "webm", "m4v", "3gp", "mpeg", "mpg", "m3u8", "ts"])
    static let music = DownloadCategory(
        name: "Music", symbol: "music.note",
        extensions: ["mp3", "wav", "flac", "aac", "ogg", "m4a", "opus", "aif", "aiff", "wma"])
    static let documents = DownloadCategory(
        name: "Documents", symbol: "doc.text",
        extensions: ["pdf", "doc", "docx", "txt", "md", "xls", "xlsx", "ppt", "pptx", "odt", "epub", "csv", "rtf"])
    static let other = DownloadCategory(name: "Other", symbol: "doc", extensions: [])

    static let all: [DownloadCategory] = [.compressed, .programs, .videos, .music, .documents, .other]

    static func detect(filename: String) -> DownloadCategory {
        let ext = (filename as NSString).pathExtension.lowercased()
        guard !ext.isEmpty else { return .other }
        return all.first { $0.extensions.contains(ext) } ?? .other
    }

    static func named(_ name: String) -> DownloadCategory {
        all.first { $0.name == name } ?? .other
    }
}

struct DownloadItem: Identifiable, Codable {
    var id: UUID = UUID()
    var urlString: String
    var filename: String
    var totalBytes: Int64 = -1
    var status: DownloadStatus = .queued
    var errorMessage: String? = nil
    var createdAt: Date = Date()
    var segments: [SegmentInfo] = []
    var probed: Bool = false
    var supportsRanges: Bool = false
    var rangeFallbackTried: Bool = false
    var autoRetried: Bool? = nil

    /// AB Download Manager parity fields: the file's category (its
    /// folder), per-download request headers (the original's HTTP
    /// credentials: user agent, referer, cookie, authorization), an
    /// optional per-download connection count, and HLS routing
    /// (.m3u8 links go through the HLS engine, mirroring the
    /// original's separate HLS download job).
    var categoryName: String = DownloadCategory.other.name
    var headers: [String: String] = [:]
    var connectionsOverride: Int? = nil
    var isHLS: Bool = false
    var customName: Bool? = nil

    /// Debrid routing (TorBox / Premiumize / Real-Debrid): when set,
    /// urlString starts as the hoster link or magnet; once resolved
    /// it is replaced by the direct link and debridResolved is true.
    var viaDebrid: String? = nil        // display name, e.g. "TorBox"
    var debridService: String? = nil    // DebridServiceID raw value
    var originalURLString: String? = nil
    var debridResolved: Bool? = nil
    var debridPhase: String? = nil      // e.g. "Fetching via TorBox"
    var isMagnet: Bool? = nil
    var isTorrentFile: Bool? = nil
    /// Public Telegram post link (t.me/...): resolved on-device from
    /// the post's public embed page at start (the TDL route).
    var isTelegram: Bool? = nil
    var telegramResolved: Bool? = nil

    /// Bytes the engine reports in flight; segment counters only
    /// advance when a whole segment lands, so live progress is
    /// tracked separately and merged for display. For HLS items this
    /// carries the downloaded fraction scaled to totalBytes when the
    /// total is known, or a nominal value otherwise.
    var transientBytes: Int64 = 0
    /// HLS progress 0...1 (the stream's total size is not knowable
    /// up front, so HLS items report a fraction instead of bytes).
    var hlsFraction: Double = 0

    var host: String { URL(string: urlString)?.host ?? "" }
    var category: DownloadCategory { DownloadCategory.named(categoryName) }

    // Transient speed readout (reset on load)
    var speedBytesPerSec: Double = 0
    var etaSeconds: Double = -1

    var downloadedBytes: Int64 { segments.reduce(0) { $0 + $1.downloaded } }
    var effectiveDownloaded: Int64 { max(downloadedBytes, transientBytes) }
    var fraction: Double {
        if isHLS { return status == .completed ? 1 : hlsFraction }
        guard totalBytes > 0 else { return status == .completed ? 1 : 0 }
        return min(1, Double(effectiveDownloaded) / Double(totalBytes))
    }
}

enum AppSettings {
    static let connectionsKey = "connectionsPerDownload"
    static let maxSimultaneousKey = "maxSimultaneousDownloads"
    static let keepAwakeKey = "keepScreenAwake"
    static let wifiOnlyKey = "wifiOnlyDownloads"
    static let speedLimitKey = "speedLimitBytesPerSec"
    static let appearanceKey = "appearance"

    /// Default thread count: 16 (the fastest-speed profile; the
    /// original AB Download Manager defaults to 8, adjustable 1 to 32).
    static var connections: Int {
        let v = UserDefaults.standard.integer(forKey: connectionsKey)
        return v == 0 ? 16 : min(32, max(1, v))
    }
    /// AB Download Manager's default max concurrent downloads is 3.
    static var maxSimultaneous: Int {
        let v = UserDefaults.standard.integer(forKey: maxSimultaneousKey)
        return v == 0 ? 3 : min(10, max(1, v))
    }
    static var keepAwake: Bool {
        if UserDefaults.standard.object(forKey: keepAwakeKey) == nil { return true }
        return UserDefaults.standard.bool(forKey: keepAwakeKey)
    }
    static var wifiOnly: Bool { UserDefaults.standard.bool(forKey: wifiOnlyKey) }
    /// Global speed limit in bytes/sec; 0 = unlimited (the original's default).
    static var speedLimit: Int64 {
        Int64(UserDefaults.standard.integer(forKey: speedLimitKey))
    }
    static var appearance: String {
        UserDefaults.standard.string(forKey: appearanceKey) ?? "system"
    }
}

func formatBytes(_ bytes: Int64) -> String {
    if bytes < 0 { return "—" }
    return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

func formatSpeed(_ bps: Double) -> String {
    if bps <= 0 { return "" }
    return ByteCountFormatter.string(fromByteCount: Int64(bps), countStyle: .file) + "/s"
}

func formatETA(_ seconds: Double) -> String {
    if seconds < 0 || !seconds.isFinite { return "" }
    let s = Int(seconds.rounded())
    if s < 60 { return "\(s)s left" }
    if s < 3600 { return "\(s / 60)m \(s % 60)s left" }
    return "\(s / 3600)h \((s % 3600) / 60)m left"
}

func sanitizeFilename(_ name: String) -> String {
    var n = name.trimmingCharacters(in: .whitespacesAndNewlines)
    for bad in ["/", ":", "\\", "\0"] { n = n.replacingOccurrences(of: bad, with: "_") }
    if n.isEmpty || n == "." || n == ".." { n = "download" }
    return n
}
