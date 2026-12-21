import Foundation

enum DownloadStatus: String, Codable {
    case queued, downloading, paused, completed, failed
}

/// One byte-range slice of a download. `end` is inclusive; -1 means "to EOF" (unknown total).
struct SegmentInfo: Codable, Equatable {
    var start: Int64
    var end: Int64
    var downloaded: Int64 = 0
    /// In-flight bytes for display only; never persisted.
    var liveDownloaded: Int64 = 0
    var length: Int64 { end >= 0 ? (end - start + 1) : -1 }
    var isDone: Bool { end >= 0 && downloaded >= length }
    var displayDownloaded: Int64 { max(downloaded, liveDownloaded) }

    enum CodingKeys: String, CodingKey { case start, end, downloaded }
    init(start: Int64, end: Int64, downloaded: Int64 = 0) {
        self.start = start; self.end = end; self.downloaded = downloaded
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        start = try c.decodeIfPresent(Int64.self, forKey: .start) ?? 0
        end = try c.decodeIfPresent(Int64.self, forKey: .end) ?? -1
        downloaded = try c.decodeIfPresent(Int64.self, forKey: .downloaded) ?? 0
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(start, forKey: .start)
        try c.encode(end, forKey: .end)
        try c.encode(downloaded, forKey: .downloaded)
    }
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
    /// Host the custom headers were entered for; they are only ever
    /// sent to that host (never to a resolved CDN/debrid host).
    var headersHost: String? = nil
    /// Representation validators from the probe, for If-Range.
    var etag: String? = nil
    var lastModified: String? = nil
    /// Already a direct media link (yt-dlp pick): skip debrid routing.
    var directOnly: Bool? = nil
    /// Stable identity of this file inside a multi-file debrid set
    /// (its filename), so a restart re-requests only this file.
    var debridFileKey: String? = nil
    /// Earliest time an automatic retry may start.
    var retryAfter: Date? = nil

    /// Bytes the engine reports in flight; segment counters only
    /// advance when a whole segment lands, so live progress is
    /// tracked separately and merged for display. For HLS items this
    /// carries the downloaded fraction scaled to totalBytes when the
    /// total is known, or a nominal value otherwise.
    var transientBytes: Int64 = 0
    /// HLS progress 0...1 (the stream's total size is not knowable
    /// up front, so HLS items report a fraction instead of bytes).
    var hlsFraction: Double = 0

    // Tolerant decoding: every field falls back to its default, so
    // adding a field in a future version never wipes the queue.
    // Headers and transient speed fields are not persisted here at
    // all (headers live in the Keychain, keyed by item id).
    enum CodingKeys: String, CodingKey {
        case id, urlString, filename, totalBytes, status, errorMessage, createdAt
        case segments, probed, supportsRanges, rangeFallbackTried, autoRetried
        case categoryName, connectionsOverride, isHLS, customName
        case viaDebrid, debridService, originalURLString, debridResolved
        case debridPhase, isMagnet, isTorrentFile, isTelegram, telegramResolved
        case headersHost, etag, lastModified, directOnly, debridFileKey, retryAfter
        case transientBytes, hlsFraction
    }
    init(id: UUID = UUID(), urlString: String, filename: String) {
        self.id = id; self.urlString = urlString; self.filename = filename
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        urlString = try c.decodeIfPresent(String.self, forKey: .urlString) ?? ""
        filename = try c.decodeIfPresent(String.self, forKey: .filename) ?? "download"
        totalBytes = try c.decodeIfPresent(Int64.self, forKey: .totalBytes) ?? -1
        status = try c.decodeIfPresent(DownloadStatus.self, forKey: .status) ?? .queued
        errorMessage = try c.decodeIfPresent(String.self, forKey: .errorMessage)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        segments = try c.decodeIfPresent([SegmentInfo].self, forKey: .segments) ?? []
        probed = try c.decodeIfPresent(Bool.self, forKey: .probed) ?? false
        supportsRanges = try c.decodeIfPresent(Bool.self, forKey: .supportsRanges) ?? false
        rangeFallbackTried = try c.decodeIfPresent(Bool.self, forKey: .rangeFallbackTried) ?? false
        autoRetried = try c.decodeIfPresent(Bool.self, forKey: .autoRetried)
        categoryName = try c.decodeIfPresent(String.self, forKey: .categoryName) ?? DownloadCategory.other.name
        connectionsOverride = try c.decodeIfPresent(Int.self, forKey: .connectionsOverride)
        isHLS = try c.decodeIfPresent(Bool.self, forKey: .isHLS) ?? false
        customName = try c.decodeIfPresent(Bool.self, forKey: .customName)
        viaDebrid = try c.decodeIfPresent(String.self, forKey: .viaDebrid)
        debridService = try c.decodeIfPresent(String.self, forKey: .debridService)
        originalURLString = try c.decodeIfPresent(String.self, forKey: .originalURLString)
        debridResolved = try c.decodeIfPresent(Bool.self, forKey: .debridResolved)
        debridPhase = try c.decodeIfPresent(String.self, forKey: .debridPhase)
        isMagnet = try c.decodeIfPresent(Bool.self, forKey: .isMagnet)
        isTorrentFile = try c.decodeIfPresent(Bool.self, forKey: .isTorrentFile)
        isTelegram = try c.decodeIfPresent(Bool.self, forKey: .isTelegram)
        telegramResolved = try c.decodeIfPresent(Bool.self, forKey: .telegramResolved)
        headersHost = try c.decodeIfPresent(String.self, forKey: .headersHost)
        etag = try c.decodeIfPresent(String.self, forKey: .etag)
        lastModified = try c.decodeIfPresent(String.self, forKey: .lastModified)
        directOnly = try c.decodeIfPresent(Bool.self, forKey: .directOnly)
        debridFileKey = try c.decodeIfPresent(String.self, forKey: .debridFileKey)
        retryAfter = try c.decodeIfPresent(Date.self, forKey: .retryAfter)
        transientBytes = try c.decodeIfPresent(Int64.self, forKey: .transientBytes) ?? 0
        hlsFraction = try c.decodeIfPresent(Double.self, forKey: .hlsFraction) ?? 0
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(urlString, forKey: .urlString)
        try c.encode(filename, forKey: .filename)
        try c.encode(totalBytes, forKey: .totalBytes)
        try c.encode(status, forKey: .status)
        try c.encodeIfPresent(errorMessage, forKey: .errorMessage)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(segments, forKey: .segments)
        try c.encode(probed, forKey: .probed)
        try c.encode(supportsRanges, forKey: .supportsRanges)
        try c.encode(rangeFallbackTried, forKey: .rangeFallbackTried)
        try c.encodeIfPresent(autoRetried, forKey: .autoRetried)
        try c.encode(categoryName, forKey: .categoryName)
        try c.encodeIfPresent(connectionsOverride, forKey: .connectionsOverride)
        try c.encode(isHLS, forKey: .isHLS)
        try c.encodeIfPresent(customName, forKey: .customName)
        try c.encodeIfPresent(viaDebrid, forKey: .viaDebrid)
        try c.encodeIfPresent(debridService, forKey: .debridService)
        try c.encodeIfPresent(originalURLString, forKey: .originalURLString)
        try c.encodeIfPresent(debridResolved, forKey: .debridResolved)
        try c.encodeIfPresent(debridPhase, forKey: .debridPhase)
        try c.encodeIfPresent(isMagnet, forKey: .isMagnet)
        try c.encodeIfPresent(isTorrentFile, forKey: .isTorrentFile)
        try c.encodeIfPresent(isTelegram, forKey: .isTelegram)
        try c.encodeIfPresent(telegramResolved, forKey: .telegramResolved)
        try c.encodeIfPresent(headersHost, forKey: .headersHost)
        try c.encodeIfPresent(etag, forKey: .etag)
        try c.encodeIfPresent(lastModified, forKey: .lastModified)
        try c.encodeIfPresent(directOnly, forKey: .directOnly)
        try c.encodeIfPresent(debridFileKey, forKey: .debridFileKey)
        try c.encodeIfPresent(retryAfter, forKey: .retryAfter)
        try c.encode(transientBytes, forKey: .transientBytes)
        try c.encode(hlsFraction, forKey: .hlsFraction)
    }

    /// Headers that may be sent to `url`: only to the host they were
    /// entered for, and credentials never over plain http.
    func headers(for url: URL) -> [String: String] {
        guard !headers.isEmpty else { return [:] }
        let host = url.host?.lowercased() ?? ""
        var out: [String: String] = [:]
        for (field, value) in headers {
            let lower = field.lowercased()
            if lower == "user-agent" { out[field] = value; continue }
            guard let bound = headersHost?.lowercased(), bound == host else { continue }
            if url.scheme?.lowercased() != "https",
               ["cookie", "authorization"].contains(lower) { continue }
            out[field] = value
        }
        return out
    }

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
    guard bps.isFinite, bps > 0, bps < Double(Int64.max) else { return "" }
    return ByteCountFormatter.string(fromByteCount: Int64(bps), countStyle: .file) + "/s"
}

func formatETA(_ seconds: Double) -> String {
    // Bounded well below Int.max: a stalled download's ETA grows
    // without limit and Int(seconds) would trap.
    guard seconds.isFinite, seconds >= 0, seconds < 86_400 * 365 else { return "" }
    let s = Int(seconds.rounded())
    if s < 60 { return "\(s)s left" }
    if s < 3600 { return "\(s / 60)m \(s % 60)s left" }
    return "\(s / 3600)h \((s % 3600) / 60)m left"
}

func sanitizeFilename(_ name: String) -> String {
    var n = name.trimmingCharacters(in: .whitespacesAndNewlines)
    for bad in ["/", ":", "\\", "\0"] { n = n.replacingOccurrences(of: bad, with: "_") }
    // Strip control and bidirectional-override characters.
    n = String(n.unicodeScalars.filter {
        !CharacterSet.controlCharacters.contains($0) &&
        !(0x202A...0x202E).contains($0.value) && !(0x2066...0x2069).contains($0.value)
    })
    while n.hasPrefix(".") { n.removeFirst() }
    n = n.trimmingCharacters(in: .whitespaces)
    if n.isEmpty || n == "_" || n == "." || n == ".." { n = "download" }
    // APFS caps a name at 255 bytes; cap at 200 keeping the extension.
    if n.utf8.count > 200 {
        let ext = (n as NSString).pathExtension
        var base = (n as NSString).deletingPathExtension
        let suffix = ext.isEmpty ? "" : "." + ext
        while (base + suffix).utf8.count > 200, !base.isEmpty { base.removeLast() }
        n = base + suffix
    }
    return n
}

/// True for loopback / link-local / RFC1918 / CGNAT hosts, used to
/// refuse auto-uploading LAN responses to a debrid service.
func isPrivateHost(_ host: String?) -> Bool {
    guard let host = host?.lowercased(), !host.isEmpty else { return true }
    if host == "localhost" || host.hasSuffix(".local") || host == "::1" { return true }
    let parts = host.split(separator: ".").compactMap { Int($0) }
    guard parts.count == 4, host.allSatisfy({ $0.isNumber || $0 == "." }) else {
        return host.contains(":") // bare IPv6 literal: treat as private unless proven otherwise
    }
    let (a, b) = (parts[0], parts[1])
    return a == 10 || a == 127 || (a == 172 && (16...31).contains(b)) ||
           (a == 192 && b == 168) || (a == 169 && b == 254) ||
           (a == 100 && (64...127).contains(b)) || a == 0
}
