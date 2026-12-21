import Foundation

// MARK: - Telegram public post downloads (the TDL route)

struct TelegramError: LocalizedError {
    var message: String
    var errorDescription: String? { message }
    static func message(_ text: String) -> TelegramError { TelegramError(message: text) }
}

struct TelegramResolved {
    var directURL: URL
    var filename: String
}

/// Downloads from Telegram the way tdl does, within what iOS
/// allows: for a PUBLIC post (t.me/<channel>/<message>), the post's
/// public embed page carries the file on Telegram's CDN, and that
/// link downloads like any other file. Private posts and groups
/// need a logged-in Telegram session (phone code + MTProto), which
/// a sandboxed app cannot hold; tdl on a computer remains the tool
/// for those, and this resolver says so instead of failing silently.
enum TelegramResolver {
    private static let ua = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15"

    static func resolve(postURLString: String) async throws -> TelegramResolved {
        guard let postURL = URL(string: postURLString) else {
            throw TelegramError.message("That Telegram link is not valid.")
        }
        let path = postURL.pathComponents.filter { $0 != "/" }
        // Public post: t.me/<channel>/<id> (optionally /s/ prefix).
        let parts = path.first == "s" ? Array(path.dropFirst()) : path
        guard parts.count >= 2, Int(parts.last ?? "") != nil else {
            throw TelegramError.message("That looks like a private or invite Telegram link. Only public post links (t.me/channel/123) can be downloaded in the app; private content needs tdl with a logged-in Telegram session.")
        }
        var embed = URLComponents(url: postURL, resolvingAgainstBaseURL: false)
        embed?.scheme = "https"
        embed?.host = "t.me"
        embed?.path = "/" + parts.joined(separator: "/")
        embed?.queryItems = [URLQueryItem(name: "embed", value: "1"), URLQueryItem(name: "mode", value: "tme")]
        guard let embedURL = embed?.url else {
            throw TelegramError.message("That Telegram link is not valid.")
        }
        var req = URLRequest(url: embedURL)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await PrivateSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw TelegramError.message("Telegram answered \(http.statusCode) for that post.")
        }
        let html = String(decoding: data, as: UTF8.self)
        // Prefer the media element itself (video src, then document
        // anchor) over the first CDN URL on the page, which is
        // often the channel avatar or a thumbnail. Telegram serves
        // media from cdn*.telesco.pe now, formerly telegram.org.
        let cdn = #"https://cdn\d*\.(?:telesco\.pe|telegram\.org)/file/[^"'<>\s]+"#
        let patterns = [
            #"<video[^>]+src="("# + cdn + #")""#,
            #"tgme_widget_message_(?:video|document)[^>]*href="("# + cdn + #")""#,
            "(" + cdn + ")",
        ]
        var found: String? = nil
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
               match.numberOfRanges > 1,
               let range = Range(match.range(at: 1), in: html) {
                found = String(html[range])
                break
            }
        }
        guard let found else {
            throw TelegramError.message("No downloadable file was found in that post. It may be private, deleted, a document Telegram does not expose publicly, or a photo post (photos are not supported).")
        }
        let direct = found.replacingOccurrences(of: "&amp;", with: "&")
        guard let directURL = URL(string: direct) else {
            throw TelegramError.message("Telegram returned an unusable file link.")
        }
        var filename = directURL.lastPathComponent
        if filename.isEmpty || !filename.contains(".") {
            let isVideo = html.contains("<video") || html.contains("tgme_widget_message_video")
            filename = "telegram-\(parts.last ?? "file").\(isVideo ? "mp4" : "bin")"
        }
        return TelegramResolved(directURL: directURL, filename: filename)
    }
}
