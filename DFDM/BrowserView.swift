import SwiftUI
import UIKit
import WebKit
import UniformTypeIdentifiers

// MARK: - Capture classification (pure helpers, unit-testable)

/// Decides what the built-in browser treats as a download and
/// builds the session headers a captured download carries into
/// the queue. Cookies are matched to the download's host exactly
/// the way a browser would send them (domain, path, secure flag,
/// expiry), and the queue binds them to that host only.
enum BrowserCapture {
    /// Extensions that are files, not pages. Clicking one of these
    /// links offers a download instead of navigating.
    static let downloadableExtensions: Set<String> = [
        // archives / disk images
        "zip", "rar", "7z", "tar", "gz", "bz2", "xz", "tgz", "iso", "dmg", "img",
        // programs / packages
        "apk", "ipa", "exe", "msi", "pkg", "deb", "rpm", "appimage", "bin", "jar",
        // video / audio
        "mp4", "mkv", "mov", "m4v", "webm", "avi", "wmv", "flv", "3gp", "mpeg", "mpg", "ts", "m2ts",
        "mp3", "wav", "flac", "aac", "ogg", "m4a", "opus", "aiff", "wma",
        // documents / books
        "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "odt", "epub", "mobi", "cbz", "cbr",
        // torrents / subtitles / misc payloads
        "torrent", "srt", "vtt", "ass", "nfo", "dat",
    ]

    static let videoExtensions: Set<String> = [
        "mp4", "mkv", "mov", "m4v", "webm", "avi", "wmv", "flv", "3gp", "mpeg", "mpg", "ts", "m2ts",
    ]
    static let audioExtensions: Set<String> = [
        "mp3", "wav", "flac", "aac", "ogg", "m4a", "opus", "aiff", "wma",
    ]

    enum Kind: String {
        case stream, video, audio, file, dash
        var label: String {
            switch self {
            case .stream: return "HLS stream"
            case .video: return "Video"
            case .audio: return "Audio"
            case .file: return "File"
            case .dash: return "DASH stream"
            }
        }
        var symbol: String {
            switch self {
            case .stream, .dash: return "antenna.radiowaves.left.and.right"
            case .video: return "film"
            case .audio: return "music.note"
            case .file: return "doc"
            }
        }
        /// DASH manifests are listed so the user can see what the
        /// page is playing, but the engine downloads HLS only.
        var queueable: Bool { self != .dash }
    }

    /// Classifies a URL the page loaded or linked. Signed stream
    /// URLs often hide the extension in the query, so the whole
    /// string is checked for .m3u8 / .mpd.
    static func kind(of url: URL) -> Kind? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return nil
        }
        let lower = url.absoluteString.lowercased()
        let ext = url.pathExtension.lowercased()
        if ext == "m3u8" || lower.contains(".m3u8") { return .stream }
        if ext == "mpd" || lower.contains(".mpd") { return .dash }
        if videoExtensions.contains(ext) { return .video }
        if audioExtensions.contains(ext) { return .audio }
        if downloadableExtensions.contains(ext) { return .file }
        return nil
    }

    static func isDownloadable(_ url: URL) -> Bool {
        kind(of: url) != nil
    }

    /// Turns address-bar text into a URL: full URLs pass through,
    /// bare hosts get https, anything else is a web search.
    static func addressURL(from text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed),
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https", url.host != nil {
            return url
        }
        let looksLikeHost = !trimmed.contains(" ") &&
            (trimmed.contains(".") || trimmed.hasPrefix("localhost"))
        if looksLikeHost, let url = URL(string: "https://" + trimmed), url.host != nil {
            return url
        }
        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = "duckduckgo.com"
        comps.path = "/"
        comps.queryItems = [URLQueryItem(name: "q", value: trimmed)]
        return comps.url
    }

    /// The Cookie header a browser would send to `url`, built from
    /// the web view's cookie store. Longer paths win name clashes,
    /// secure cookies never go to plain http.
    static func cookieHeader(cookies: [HTTPCookie], for url: URL) -> String? {
        guard let host = url.host?.lowercased() else { return nil }
        let isHTTPS = url.scheme?.lowercased() == "https"
        let path = url.path.isEmpty ? "/" : url.path
        let matching = cookies.filter { cookie in
            var domain = cookie.domain.lowercased()
            if domain.hasPrefix(".") { domain.removeFirst() }
            guard host == domain || host.hasSuffix("." + domain) else { return false }
            if cookie.isSecure && !isHTTPS { return false }
            if let expires = cookie.expiresDate, expires < Date() { return false }
            let cookiePath = cookie.path.isEmpty ? "/" : cookie.path
            return path.hasPrefix(cookiePath)
        }.sorted { $0.path.count > $1.path.count }
        var seen = Set<String>()
        var pairs: [String] = []
        for cookie in matching where !seen.contains(cookie.name) {
            seen.insert(cookie.name)
            pairs.append("\(cookie.name)=\(cookie.value)")
        }
        return pairs.isEmpty ? nil : pairs.joined(separator: "; ")
    }

    static func suggestedFilename(for url: URL, kind: Kind?) -> String {
        var name = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
        if name.isEmpty || name == "/" {
            name = (url.host ?? "download")
        }
        if kind == .stream, (name as NSString).pathExtension.lowercased() != "mp4" {
            name = (name as NSString).deletingPathExtension + ".mp4"
        }
        if (name as NSString).pathExtension.isEmpty, kind == .video {
            name += ".mp4"
        }
        return sanitizeFilename(name)
    }
}

struct CapturedDownload: Identifiable {
    let id = UUID()
    let url: URL
    let suggestedFilename: String
    let referer: String?
    let kind: BrowserCapture.Kind?
}

struct MediaCandidate: Identifiable, Equatable {
    let url: URL
    let kind: BrowserCapture.Kind
    var id: String { url.absoluteString }
}

struct BrowserPageRecord: Codable, Identifiable, Equatable {
    var id: String { url }
    var title: String
    var url: String
    var date: Date
}

// MARK: - Browser model

@MainActor
final class BrowserModel: ObservableObject {
    @Published var addressText = ""
    @Published var pageTitle = ""
    @Published var currentURL: URL?
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    @Published var progress: Double = 0
    @Published var candidates: [MediaCandidate] = []
    @Published var pendingCapture: CapturedDownload?
    @Published var note: String?
    @Published var bookmarks: [BrowserPageRecord] = []
    @Published var history: [BrowserPageRecord] = []
    @Published var desktopMode = false

    weak var manager: DownloadManager?
    let webView: WKWebView
    private let coordinator: BrowserCoordinator
    private var observations: [NSKeyValueObservation] = []

    private static let bookmarksKey = "browserBookmarks"
    private static let historyKey = "browserHistory"
    private static let desktopKey = "browserDesktopMode"
    private static let desktopUA =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15"

    init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        let coordinator = BrowserCoordinator()
        self.coordinator = coordinator
        config.userContentController.addUserScript(WKUserScript(
            source: Self.sniffScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        config.userContentController.add(WeakScriptHandler(coordinator), name: "dfdmSniff")
        webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.isFindInteractionEnabled = true
        coordinator.model = self
        let refresh = UIRefreshControl()
        refresh.addTarget(coordinator, action: #selector(BrowserCoordinator.pullToRefresh), for: .valueChanged)
        webView.scrollView.refreshControl = refresh

        bookmarks = Self.loadRecords(Self.bookmarksKey)
        history = Self.loadRecords(Self.historyKey)
        desktopMode = UserDefaults.standard.bool(forKey: Self.desktopKey)
        applyUserAgent()

        observations = [
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] view, _ in
                Task { @MainActor in self?.progress = view.estimatedProgress }
            },
            webView.observe(\.url, options: [.new]) { [weak self] view, _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.currentURL = view.url
                    if let url = view.url, url.scheme == "http" || url.scheme == "https" {
                        self.addressText = url.absoluteString
                    }
                }
            },
            webView.observe(\.title, options: [.new]) { [weak self] view, _ in
                Task { @MainActor in self?.pageTitle = view.title ?? "" }
            },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] view, _ in
                Task { @MainActor in self?.canGoBack = view.canGoBack }
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] view, _ in
                Task { @MainActor in self?.canGoForward = view.canGoForward }
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] view, _ in
                Task { @MainActor in
                    self?.isLoading = view.isLoading
                    if !view.isLoading { view.scrollView.refreshControl?.endRefreshing() }
                }
            },
        ]
    }

    /// Watches the page's own network and media elements so streams
    /// the player fetches (including in iframes) show up in the
    /// media list without the user hunting through page source.
    private static let sniffScript = """
    (() => {
      if (window.__dfdmSniff) return;
      window.__dfdmSniff = true;
      const send = (u) => {
        try { window.webkit.messageHandlers.dfdmSniff.postMessage([String(u)]); } catch (e) {}
      };
      try {
        new PerformanceObserver((list) => {
          list.getEntries().forEach((e) => send(e.name));
        }).observe({ entryTypes: ['resource'] });
      } catch (e) {}
      let lastScan = 0;
      const scan = () => {
        const now = Date.now();
        if (now - lastScan < 1000) return;
        lastScan = now;
        document.querySelectorAll('video, audio, source').forEach((el) => {
          if (el.currentSrc) send(el.currentSrc);
          if (el.src) send(el.src);
        });
      };
      document.addEventListener('DOMContentLoaded', scan);
      try {
        new MutationObserver(scan).observe(document.documentElement,
          { childList: true, subtree: true });
      } catch (e) {}
      setInterval(scan, 4000);
    })();
    """

    // MARK: Navigation

    func loadAddress() {
        guard let url = BrowserCapture.addressURL(from: addressText) else { return }
        load(url)
    }

    func load(_ url: URL) {
        candidates = []
        webView.load(URLRequest(url: url))
    }

    func openInBrowser(_ capture: CapturedDownload) {
        coordinator.bypassURL = capture.url.absoluteString
        webView.load(URLRequest(url: capture.url))
    }

    func toggleDesktopMode() {
        desktopMode.toggle()
        UserDefaults.standard.set(desktopMode, forKey: Self.desktopKey)
        applyUserAgent()
        webView.reload()
    }

    private func applyUserAgent() {
        webView.customUserAgent = desktopMode ? Self.desktopUA : nil
    }

    func clearSiteData() {
        let store = WKWebsiteDataStore.default()
        store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                         modifiedSince: .distantPast) { [weak self] in
            Task { @MainActor in
                self?.showNote("Site data cleared. Logins in the browser are signed out.")
                self?.webView.reload()
            }
        }
    }

    // MARK: Candidates

    func addCandidates(_ strings: [String]) {
        var changed = false
        for string in strings.prefix(200) {
            guard candidates.count < 100,
                  let url = URL(string: string),
                  let kind = BrowserCapture.kind(of: url),
                  !candidates.contains(where: { $0.url == url }) else { continue }
            candidates.append(MediaCandidate(url: url, kind: kind))
            changed = true
        }
        if changed {
            // Streams first, then video, audio, files.
            let order: [BrowserCapture.Kind: Int] = [.stream: 0, .video: 1, .audio: 2, .file: 3, .dash: 4]
            candidates.sort { (order[$0.kind] ?? 9) < (order[$1.kind] ?? 9) }
        }
    }

    /// Re-scans the live page (links, media elements, everything it
    /// has fetched) for the media sheet.
    func rescanPage() {
        let script = """
        (() => {
          const out = new Set();
          try { performance.getEntriesByType('resource').forEach((r) => out.add(r.name)); } catch (e) {}
          document.querySelectorAll('video, audio, source').forEach((el) => {
            if (el.currentSrc) out.add(el.currentSrc);
            if (el.src) out.add(el.src);
          });
          document.querySelectorAll('a[href]').forEach((a) => out.add(a.href));
          return Array.from(out).slice(0, 500);
        })()
        """
        webView.evaluateJavaScript(script) { [weak self] result, _ in
            guard let strings = result as? [String] else { return }
            Task { @MainActor in self?.addCandidates(strings) }
        }
    }

    func capture(_ candidate: MediaCandidate) {
        pendingCapture = CapturedDownload(
            url: candidate.url,
            suggestedFilename: BrowserCapture.suggestedFilename(for: candidate.url, kind: candidate.kind),
            referer: currentURL?.absoluteString,
            kind: candidate.kind)
    }

    // MARK: Queueing a capture

    /// Queues the capture with this browser session's cookies,
    /// referer and user agent attached. Direct-only: the link is
    /// already the file, so debrid routing must not strip the
    /// session headers by resolving it somewhere else.
    func queue(_ capture: CapturedDownload, filename: String) async -> String {
        guard let manager else { return "Download manager unavailable." }
        var headers: [String: String] = [:]
        if let referer = capture.referer, !referer.isEmpty {
            headers["Referer"] = referer
        }
        if capture.url.scheme?.lowercased() == "https" {
            let cookies = await withCheckedContinuation { continuation in
                webView.configuration.websiteDataStore.httpCookieStore.getAllCookies {
                    continuation.resume(returning: $0)
                }
            }
            if let cookie = BrowserCapture.cookieHeader(cookies: cookies, for: capture.url) {
                headers["Cookie"] = cookie
            }
        }
        let ua = await withCheckedContinuation { continuation in
            webView.evaluateJavaScript("navigator.userAgent") { result, _ in
                continuation.resume(returning: result as? String)
            }
        }
        if let ua, !ua.isEmpty { headers["User-Agent"] = ua }
        let (added, _, duplicates) = manager.addURLs(
            text: capture.url.absoluteString, customFilename: filename,
            headers: headers, directOnly: true)
        if added > 0 {
            return headers["Cookie"] != nil
                ? "Added to downloads with your browser session."
                : "Added to downloads."
        }
        return duplicates > 0 ? "That link is already in the queue." : "That link could not be added."
    }

    func queueMagnet(_ url: URL) {
        guard let manager else { return }
        let (added, _, duplicates) = manager.addURLs(text: url.absoluteString, customFilename: "")
        showNote(added > 0 ? "Magnet added. It downloads through your debrid service."
                           : duplicates > 0 ? "That magnet is already in the queue."
                                            : "That magnet could not be added.")
    }

    /// A download WebKit had to fetch itself (form posts, blob
    /// links) lands here and joins the list as a finished file.
    func importFinishedFile(at url: URL, suggestedFilename: String) {
        guard let manager else { return }
        if manager.importCompletedFile(at: url, suggestedFilename: suggestedFilename) {
            showNote("Downloaded \(suggestedFilename). It is in your downloads list.")
        } else {
            showNote("The browser download could not be saved.")
        }
    }

    func showNote(_ text: String) {
        note = text
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if self?.note == text { self?.note = nil }
        }
    }

    // MARK: Bookmarks and history

    var isBookmarked: Bool {
        guard let currentURL else { return false }
        return bookmarks.contains { $0.url == currentURL.absoluteString }
    }

    func toggleBookmark() {
        guard let currentURL else { return }
        if isBookmarked {
            bookmarks.removeAll { $0.url == currentURL.absoluteString }
        } else {
            bookmarks.insert(BrowserPageRecord(
                title: pageTitle.isEmpty ? (currentURL.host ?? currentURL.absoluteString) : pageTitle,
                url: currentURL.absoluteString, date: Date()), at: 0)
        }
        Self.saveRecords(bookmarks, Self.bookmarksKey)
    }

    func recordHistory(url: URL, title: String) {
        guard url.scheme == "http" || url.scheme == "https" else { return }
        history.removeAll { $0.url == url.absoluteString }
        history.insert(BrowserPageRecord(
            title: title.isEmpty ? (url.host ?? url.absoluteString) : title,
            url: url.absoluteString, date: Date()), at: 0)
        if history.count > 200 { history = Array(history.prefix(200)) }
        Self.saveRecords(history, Self.historyKey)
    }

    func deleteBookmark(_ record: BrowserPageRecord) {
        bookmarks.removeAll { $0.url == record.url }
        Self.saveRecords(bookmarks, Self.bookmarksKey)
    }

    func clearHistory() {
        history = []
        Self.saveRecords(history, Self.historyKey)
    }

    private static func loadRecords(_ key: String) -> [BrowserPageRecord] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let records = try? JSONDecoder().decode([BrowserPageRecord].self, from: data)
        else { return [] }
        return records
    }

    private static func saveRecords(_ records: [BrowserPageRecord], _ key: String) {
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

/// WKUserContentController retains its handlers; the web view is
/// owned by the model that owns the coordinator, so the handler
/// must not retain the coordinator back.
private final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

// MARK: - Web view delegate

final class BrowserCoordinator: NSObject, WKNavigationDelegate, WKUIDelegate,
                                WKDownloadDelegate, WKScriptMessageHandler,
                                UIDocumentPickerDelegate {
    weak var model: BrowserModel?
    /// One navigation the user explicitly chose to open in the
    /// browser instead of downloading (e.g. play an .mp4 inline).
    var bypassURL: String?
    private var downloadDestinations: [ObjectIdentifier: (url: URL, name: String)] = [:]
    private var openPanelCompletion: (([URL]?) -> Void)?
    private var accessedURLs: [URL] = []

    @objc func pullToRefresh() {
        model?.webView.reload()
    }

    // Sniffed resource/media URLs from the page.
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard let strings = message.body as? [String] else { return }
        Task { @MainActor [weak model] in model?.addCandidates(strings) }
    }

    // MARK: Navigation policy

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow); return
        }
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "magnet" {
            decisionHandler(.cancel)
            Task { @MainActor [weak model] in model?.queueMagnet(url) }
            return
        }
        if ["tel", "mailto", "sms", "facetime"].contains(scheme) {
            decisionHandler(.cancel)
            UIApplication.shared.open(url)
            return
        }
        guard scheme == "http" || scheme == "https" || scheme == "about" || scheme == "data" || scheme == "blob" else {
            decisionHandler(.cancel)
            return
        }
        if bypassURL == url.absoluteString {
            bypassURL = nil
            decisionHandler(.allow)
            return
        }
        // A tapped file link is a download, not a page.
        if navigationAction.navigationType == .linkActivated,
           let kind = BrowserCapture.kind(of: url), kind.queueable {
            decisionHandler(.cancel)
            let capture = CapturedDownload(
                url: url,
                suggestedFilename: BrowserCapture.suggestedFilename(for: url, kind: kind),
                referer: navigationAction.request.value(forHTTPHeaderField: "Referer")
                    ?? webView.url?.absoluteString,
                kind: kind)
            Task { @MainActor [weak model] in model?.pendingCapture = capture }
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        let response = navigationResponse.response
        guard let url = response.url else {
            decisionHandler(.allow); return
        }
        let disposition = (response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Disposition")?.lowercased() ?? ""
        let isAttachment = disposition.contains("attachment")
        let cannotShow = !navigationResponse.canShowMIMEType
        guard isAttachment || cannotShow else {
            decisionHandler(.allow); return
        }
        if !navigationResponse.isForMainFrame && !isAttachment {
            // A subframe payload the browser cannot render: drop it
            // quietly instead of erroring inside the page.
            decisionHandler(.cancel); return
        }
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "http" || scheme == "https" {
            // Hand it to the download engine so it gets parts,
            // pause/resume and the queue. (Form-post downloads also
            // arrive here; the engine re-requests the URL, which
            // covers the common redirect-to-file pattern. A POST
            // whose body matters will fail in the queue and can be
            // retried from the page.)
            decisionHandler(.cancel)
            let kind = BrowserCapture.kind(of: url)
            var name = response.suggestedFilename ?? ""
            if name.isEmpty {
                name = BrowserCapture.suggestedFilename(for: url, kind: kind)
            }
            let capture = CapturedDownload(
                url: url, suggestedFilename: sanitizeFilename(name),
                referer: webView.url?.absoluteString, kind: kind)
            Task { @MainActor [weak model] in model?.pendingCapture = capture }
        } else {
            // blob:/data: payloads only exist inside WebKit.
            decisionHandler(.download)
        }
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction,
                 didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse,
                 didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let url = webView.url else { return }
        let title = webView.title ?? ""
        Task { @MainActor [weak model] in
            model?.recordHistory(url: url, title: title)
            model?.rescanPage()
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        let nsError = error as NSError
        // Cancellations are our own interceptions, not failures.
        guard nsError.code != NSURLErrorCancelled else { return }
        Task { @MainActor [weak model] in
            model?.showNote("Page failed to load: \(error.localizedDescription)")
        }
    }

    // MARK: WKDownload (blob/data payloads WebKit fetches itself)

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        let name = sanitizeFilename(suggestedFilename)
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("dfdm-browser-\(UUID().uuidString)-\(name)")
        downloadDestinations[ObjectIdentifier(download)] = (dest, name)
        completionHandler(dest)
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let entry = downloadDestinations.removeValue(forKey: ObjectIdentifier(download))
        else { return }
        Task { @MainActor [weak model] in
            model?.importFinishedFile(at: entry.url, suggestedFilename: entry.name)
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        if let entry = downloadDestinations.removeValue(forKey: ObjectIdentifier(download)) {
            try? FileManager.default.removeItem(at: entry.url)
        }
        Task { @MainActor [weak model] in
            model?.showNote("Browser download failed: \(error.localizedDescription)")
        }
    }

    // MARK: UI delegate

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        // New-window links load in this tab; file links were already
        // intercepted as captures above.
        if let url = navigationAction.request.url {
            webView.load(URLRequest(url: url))
        }
        return nil
    }

    func webView(_ webView: WKWebView,
                 contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo,
                 completionHandler: @escaping (UIContextMenuConfiguration?) -> Void) {
        guard let link = elementInfo.linkURL,
              let scheme = link.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            completionHandler(nil); return
        }
        let configuration = UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            let download = UIAction(title: "Download link",
                                    image: UIImage(systemName: "arrow.down.circle")) { [weak self] _ in
                let kind = BrowserCapture.kind(of: link)
                let capture = CapturedDownload(
                    url: link,
                    suggestedFilename: BrowserCapture.suggestedFilename(for: link, kind: kind),
                    referer: webView.url?.absoluteString, kind: kind)
                Task { @MainActor [weak self] in self?.model?.pendingCapture = capture }
            }
            let copy = UIAction(title: "Copy link",
                                image: UIImage(systemName: "doc.on.doc")) { _ in
                UIPasteboard.general.string = link.absoluteString
            }
            return UIMenu(children: [download, copy])
        }
        completionHandler(configuration)
    }

    private func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        var top = scene?.keyWindow?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler() })
        if let top = topViewController() {
            top.present(alert, animated: true)
        } else {
            completionHandler()
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (Bool) -> Void) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(false) })
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler(true) })
        if let top = topViewController() {
            top.present(alert, animated: true)
        } else {
            completionHandler(false)
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        alert.addTextField { $0.text = defaultText }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(nil) })
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
            completionHandler(alert.textFields?.first?.text)
        })
        if let top = topViewController() {
            top.present(alert, animated: true)
        } else {
            completionHandler(nil)
        }
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping ([URL]?) -> Void) {
        openPanelCompletion?(nil)
        openPanelCompletion = completionHandler
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item])
        picker.allowsMultipleSelection = parameters.allowsMultipleSelection
        picker.delegate = self
        if let top = topViewController() {
            top.present(picker, animated: true)
        } else {
            openPanelCompletion = nil
            completionHandler(nil)
        }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController,
                        didPickDocumentsAt urls: [URL]) {
        for url in accessedURLs { url.stopAccessingSecurityScopedResource() }
        accessedURLs = urls.filter { $0.startAccessingSecurityScopedResource() }
        openPanelCompletion?(urls)
        openPanelCompletion = nil
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        openPanelCompletion?(nil)
        openPanelCompletion = nil
    }
}

// MARK: - Browser screen

struct BrowserView: View {
    @EnvironmentObject private var manager: DownloadManager
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = BrowserModel()
    @State private var showMedia = false
    @State private var showLibrary = false
    @State private var showShare = false
    @State private var confirmClearData = false
    @FocusState private var addressFocused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                addressBar
                if model.isLoading {
                    ProgressView(value: model.progress)
                        .progressViewStyle(.linear)
                        .tint(Color.dfdm)
                }
                ZStack(alignment: .bottom) {
                    if model.currentURL == nil {
                        startPage
                    } else {
                        BrowserWebView(webView: model.webView)
                    }
                    if let note = model.note {
                        Text(note)
                            .font(.footnote.weight(.semibold))
                            .padding(.horizontal, 14).padding(.vertical, 10)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(.bottom, 12)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                bottomBar
            }
            .navigationTitle(model.pageTitle.isEmpty ? "Browser" : model.pageTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { model.toggleBookmark() } label: {
                        Image(systemName: model.isBookmarked ? "star.fill" : "star")
                    }
                    .disabled(model.currentURL == nil)
                    .accessibilityLabel(model.isBookmarked ? "Remove bookmark" : "Bookmark page")
                }
            }
            .sheet(item: $model.pendingCapture) { capture in
                CaptureSheet(capture: capture, model: model)
            }
            .sheet(isPresented: $showMedia) {
                MediaSheet(model: model)
            }
            .sheet(isPresented: $showLibrary) {
                LibrarySheet(model: model)
            }
            .sheet(isPresented: $showShare) {
                if let url = model.currentURL {
                    ShareSheet(url: url)
                }
            }
            .alert("Clear browser site data?", isPresented: $confirmClearData) {
                Button("Clear", role: .destructive) { model.clearSiteData() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Cookies, cache and site storage are removed. Sites you logged into in this browser sign out. Downloads already queued keep the session they were added with.")
            }
            .onAppear { model.manager = manager }
        }
        .tint(Color.dfdm)
    }

    private var addressBar: some View {
        HStack(spacing: 8) {
            Image(systemName: model.currentURL?.scheme == "https" ? "lock.fill" : "globe")
                .font(.footnote)
                .foregroundStyle(.secondary)
            TextField("Search or enter address", text: $model.addressText)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .keyboardType(.webSearch)
                .submitLabel(.go)
                .focused($addressFocused)
                .onSubmit { model.loadAddress() }
            if !model.addressText.isEmpty {
                Button {
                    model.addressText = ""
                    addressFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .accessibilityLabel("Clear address")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(Color(.secondarySystemBackground), in: Capsule())
        .padding(.horizontal).padding(.vertical, 8)
    }

    private var startPage: some View {
        List {
            Section {
                Text("Browse to a file or video page, then tap a download link or the media button. Downloads carry this browser's login session, so files behind a sign-in or a countdown page just work.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if !model.bookmarks.isEmpty {
                Section("Bookmarks") {
                    ForEach(model.bookmarks) { record in
                        pageRow(record)
                    }
                }
            }
            if !model.history.isEmpty {
                Section("Recent") {
                    ForEach(Array(model.history.prefix(20))) { record in
                        pageRow(record)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    private func pageRow(_ record: BrowserPageRecord) -> some View {
        Button {
            if let url = URL(string: record.url) { model.load(url) }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(record.title).lineLimit(1).foregroundStyle(.primary)
                Text(URL(string: record.url)?.host ?? record.url)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 4) {
            barButton("chevron.left", label: "Back", disabled: !model.canGoBack) {
                model.webView.goBack()
            }
            barButton("chevron.right", label: "Forward", disabled: !model.canGoForward) {
                model.webView.goForward()
            }
            barButton(model.isLoading ? "xmark" : "arrow.clockwise",
                      label: model.isLoading ? "Stop loading" : "Reload",
                      disabled: model.currentURL == nil) {
                if model.isLoading { model.webView.stopLoading() } else { model.webView.reload() }
            }
            Button {
                model.rescanPage()
                showMedia = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "play.rectangle.on.rectangle")
                    if !model.candidates.isEmpty {
                        Text("\(model.candidates.count)")
                            .font(.caption.weight(.bold))
                    }
                }
                .frame(maxWidth: .infinity).padding(.vertical, 8)
            }
            .accessibilityLabel("Media found on this page, \(model.candidates.count)")
            barButton("book", label: "Bookmarks and history") { showLibrary = true }
            Menu {
                Button { model.toggleBookmark() } label: {
                    Label(model.isBookmarked ? "Remove bookmark" : "Bookmark page",
                          systemImage: model.isBookmarked ? "star.fill" : "star")
                }
                .disabled(model.currentURL == nil)
                Button { model.toggleDesktopMode() } label: {
                    Label(model.desktopMode ? "Request mobile site" : "Request desktop site",
                          systemImage: "desktopcomputer")
                }
                Button { showShare = true } label: {
                    Label("Share page", systemImage: "square.and.arrow.up")
                }
                .disabled(model.currentURL == nil)
                Button {
                    UIPasteboard.general.string = model.currentURL?.absoluteString
                    model.showNote("Link copied.")
                } label: {
                    Label("Copy link", systemImage: "doc.on.doc")
                }
                .disabled(model.currentURL == nil)
                Divider()
                Button(role: .destructive) { confirmClearData = true } label: {
                    Label("Clear site data", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .frame(maxWidth: .infinity).padding(.vertical, 8)
            }
            .accessibilityLabel("Browser options")
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(.ultraThinMaterial)
    }

    private func barButton(_ symbol: String, label: String, disabled: Bool = false,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .frame(maxWidth: .infinity).padding(.vertical, 8)
        }
        .disabled(disabled)
        .accessibilityLabel(label)
    }
}

private struct BrowserWebView: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

// MARK: - Capture confirmation

private struct CaptureSheet: View {
    let capture: CapturedDownload
    @ObservedObject var model: BrowserModel
    @Environment(\.dismiss) private var dismiss
    @State private var filename: String
    @State private var busy = false

    init(capture: CapturedDownload, model: BrowserModel) {
        self.capture = capture
        self.model = model
        _filename = State(initialValue: capture.suggestedFilename)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("From", value: capture.url.host ?? "")
                    if let kind = capture.kind {
                        LabeledContent("Type", value: kind.label)
                    }
                    TextField("File name", text: $filename)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } header: {
                    Text("Download this file?")
                } footer: {
                    Text(footerText)
                }
                Section {
                    Button {
                        busy = true
                        Task {
                            let result = await model.queue(capture, filename: filename)
                            busy = false
                            dismiss()
                            model.showNote(result)
                        }
                    } label: {
                        HStack {
                            Label("Add to downloads", systemImage: "arrow.down.circle.fill")
                            if busy { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(busy || filename.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button {
                        dismiss()
                        model.openInBrowser(capture)
                    } label: {
                        Label("Open in browser instead", systemImage: "safari")
                    }
                }
            }
            .navigationTitle("Download")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("Cancel") { dismiss() }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var footerText: String {
        if capture.url.scheme?.lowercased() == "https" {
            return "Your browser session for this site (cookies, referer, user agent) is attached to the download and sent only to \(capture.url.host ?? "this host"), so files behind a login keep working in the queue."
        }
        return "This is a plain http link, so browser cookies are not sent with it. The referer and user agent still are."
    }
}

// MARK: - Media found on page

private struct MediaSheet: View {
    @ObservedObject var model: BrowserModel
    @EnvironmentObject private var manager: DownloadManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if model.candidates.isEmpty {
                    ContentUnavailableView(
                        "No media found yet",
                        systemImage: "play.rectangle.on.rectangle",
                        description: Text("Play the video or start the file on the page, then check here again. Streams the page fetches appear automatically."))
                } else {
                    List(model.candidates) { candidate in
                        Button {
                            dismiss()
                            // Let the sheet close before the capture
                            // sheet presents.
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 350_000_000)
                                model.capture(candidate)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: candidate.kind.symbol)
                                    .foregroundStyle(Color.dfdm)
                                    .frame(width: 26)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(BrowserCapture.suggestedFilename(
                                        for: candidate.url, kind: candidate.kind))
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text("\(candidate.kind.label) · \(candidate.url.host ?? "")")
                                        .font(.caption).foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                if inQueue(candidate) {
                                    Text("In queue").font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                } else if candidate.kind.queueable {
                                    Image(systemName: "arrow.down.circle.fill")
                                        .foregroundStyle(Color.dfdm)
                                } else {
                                    Text("Not supported").font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .disabled(!candidate.kind.queueable)
                    }
                }
            }
            .navigationTitle("Media on this page")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { model.rescanPage() } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("Rescan page")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func inQueue(_ candidate: MediaCandidate) -> Bool {
        manager.items.contains { $0.urlString == candidate.url.absoluteString }
    }
}

// MARK: - Bookmarks and history

private struct LibrarySheet: View {
    @ObservedObject var model: BrowserModel
    @Environment(\.dismiss) private var dismiss
    @State private var tab = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Library", selection: $tab) {
                    Text("Bookmarks").tag(0)
                    Text("History").tag(1)
                }
                .pickerStyle(.segmented)
                .padding()
                if tab == 0 {
                    if model.bookmarks.isEmpty {
                        ContentUnavailableView("No bookmarks", systemImage: "star",
                                               description: Text("Tap the star on a page to bookmark it."))
                    } else {
                        List {
                            ForEach(model.bookmarks) { record in
                                row(record)
                            }
                            .onDelete { offsets in
                                for offset in offsets { model.deleteBookmark(model.bookmarks[offset]) }
                            }
                        }
                    }
                } else {
                    if model.history.isEmpty {
                        ContentUnavailableView("No history", systemImage: "clock")
                    } else {
                        List {
                            ForEach(model.history) { record in
                                row(record)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Library")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if tab == 1 && !model.history.isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Clear", role: .destructive) { model.clearHistory() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func row(_ record: BrowserPageRecord) -> some View {
        Button {
            dismiss()
            if let url = URL(string: record.url) { model.load(url) }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(record.title).lineLimit(1).foregroundStyle(.primary)
                Text(record.url).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }
}
