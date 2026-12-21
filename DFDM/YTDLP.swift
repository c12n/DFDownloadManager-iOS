import Foundation

// MARK: - YT-DLP (video sites through a yt-dlp server)

struct YTDLPError: LocalizedError {
    var message: String
    var errorDescription: String? { message }
    static func message(_ text: String) -> YTDLPError { YTDLPError(message: text) }
}

struct YTDLPFormat: Identifiable {
    var id: String { formatID }
    var formatID: String
    var label: String
    var ext: String
    var height: Int
    var sizeBytes: Int64?
    var url: URL
    var note: String
    var headers: [String: String] = [:]
    var isHLS: Bool = false
}

struct YTDLPInfo: Identifiable {
    var id: String { title }
    var title: String
    var formats: [YTDLPFormat]
}

/// yt-dlp cannot run inside a sandboxed iOS app (it is a Python
/// program that spawns processes), so DF Download Manager talks to a yt-dlp server
/// instead: the user runs the standard youtube-dl-server (the
/// yt-dlp fork's /api/info API) anywhere reachable, for example on
/// their own home server, and the app asks it for the video's real
/// formats. Downloads themselves then run in the app's own
/// multi-connection engine, straight from the site's CDN.
enum YTDLPClient {
    static var serverBase: String {
        (UserDefaults.standard.string(forKey: "ytdlp.serverURL") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func info(pageURL: String) async throws -> YTDLPInfo {
        guard let page = URL(string: pageURL.trimmingCharacters(in: .whitespaces)),
              ["http", "https"].contains(page.scheme?.lowercased() ?? ""),
              page.host != nil else {
            throw YTDLPError.message("That is not a valid http(s) video page link.")
        }
        let base = serverBase
        guard !base.isEmpty, let baseURL = URL(string: base),
              ["http", "https"].contains(baseURL.scheme?.lowercased() ?? ""),
              baseURL.host != nil else {
            throw YTDLPError.message("No YT-DLP server is set. Add one in Settings (a youtube-dl-server running yt-dlp, for example on your home server), then try again.")
        }
        var components = URLComponents(url: baseURL.appendingPathComponent("api/info"), resolvingAgainstBaseURL: false)
        components?.queryItems = [
            URLQueryItem(name: "url", value: pageURL),
            URLQueryItem(name: "flatten", value: "False"),
        ]
        guard let url = components?.url else {
            throw YTDLPError.message("The YT-DLP server address is not valid.")
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 60
        let (data, response) = try await PrivateSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw YTDLPError.message("The YT-DLP server answered \(http.statusCode). Check the address in Settings.")
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw YTDLPError.message("The YT-DLP server returned an unexpected answer.")
        }
        let info = (root["info"] as? [String: Any]) ?? root
        let title = (info["title"] as? String) ?? "Video"
        let rawFormats = (info["formats"] as? [[String: Any]]) ?? []
        var formats: [YTDLPFormat] = []
        for raw in rawFormats {
            guard let rawURL = raw["url"] as? String, let mediaURL = URL(string: rawURL),
                  ["http", "https"].contains(mediaURL.scheme?.lowercased() ?? ""),
                  mediaURL.host != nil,
                  let formatID = raw["format_id"] as? String else { continue }
            let protocolName = (raw["protocol"] as? String) ?? ""
            if protocolName.contains("dash") { continue } // segments, not a file
            let formatHeaders = (raw["http_headers"] as? [String: String]) ?? [:]
            let ext = (raw["ext"] as? String) ?? "mp4"
            let height = (raw["height"] as? Int) ?? 0
            let vcodec = (raw["vcodec"] as? String) ?? "none"
            let acodec = (raw["acodec"] as? String) ?? "none"
            if vcodec == "none" && acodec == "none" { continue } // storyboards etc.
            let size = (raw["filesize"] as? Int64) ?? (raw["filesize_approx"] as? Int64)
            let kind = vcodec == "none" ? "Audio only" : (acodec == "none" ? "Video only" : "Video + audio")
            let label = height > 0 ? "\(height)p" : (raw["format_note"] as? String ?? formatID)
            formats.append(YTDLPFormat(
                formatID: formatID, label: label, ext: ext, height: height,
                sizeBytes: size, url: mediaURL, note: kind,
                headers: formatHeaders,
                isHLS: protocolName.contains("m3u8") || ext == "m3u8"))
        }
        // Best first: combined formats ahead of split ones, then height.
        formats.sort { a, b in
            let aCombined = a.note == "Video + audio"
            let bCombined = b.note == "Video + audio"
            if aCombined != bCombined { return aCombined }
            return a.height > b.height
        }
        guard !formats.isEmpty else {
            throw YTDLPError.message("The YT-DLP server found no downloadable formats for that link.")
        }
        return YTDLPInfo(title: title, formats: formats)
    }

    /// Quick reachability check for Settings' Test button.
    static func test() async -> (ok: Bool, message: String) {
        let base = serverBase
        guard !base.isEmpty, let baseURL = URL(string: base),
              ["http", "https"].contains(baseURL.scheme?.lowercased() ?? ""),
              baseURL.host != nil else {
            return (false, "Enter a valid http(s) server address first.")
        }
        var req = URLRequest(url: baseURL.appendingPathComponent("api/version"))
        req.timeoutInterval = 15
        do {
            let (data, response) = try await PrivateSession.shared.data(for: req)
            if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let version = (root["yt-dlp"] as? String) ?? (root["youtube-dl"] as? String) {
                    return (true, "Connected. yt-dlp \(version).")
                }
                return (false, "That address answered, but not like a youtube-dl-server. Check the address and port.")
            }
            return (false, "Server answered \((response as? HTTPURLResponse)?.statusCode ?? 0).")
        } catch {
            return (false, error.localizedDescription)
        }
    }
}
