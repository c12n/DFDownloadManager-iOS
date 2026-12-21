import Foundation
import UIKit
import Network
import UserNotifications

@MainActor
final class DownloadManager: ObservableObject {
    @Published private(set) var items: [DownloadItem] = []
    /// Whether the current network path includes Wi-Fi (or wired).
    /// Only enforced when the Wi-Fi-only setting is on.
    @Published private(set) var wifiAvailable = false
    /// Aggregate speed across running downloads (bytes/sec), for the header readout.
    @Published private(set) var totalSpeed: Double = 0

    let engine = BackgroundDownloadEngine()
    private var engineActive: Set<UUID> = []
    private var throttled: Set<UUID> = []
    private var speedSamples: [UUID: (bytes: Int64, time: Date)] = [:]
    private var speedTimer: Timer?
    private var progressSaveCounter = 0
    private let pathMonitor = NWPathMonitor()
    private var notificationAuthRequested = false
    /// Cancellable probe/resolution work per item, with a generation
    /// so stale completions cannot touch a newer run.
    private var activeTasks: [UUID: Task<Void, Never>] = [:]
    private var generations: [UUID: Int] = [:]
    private var restartAfterStop: Set<UUID> = []
    private var assembling: Set<UUID> = []

    // MARK: Paths

    private var downloadsDir: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    func categoryDir(for item: DownloadItem) -> URL {
        let dir = downloadsDir.appendingPathComponent(item.category.name, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private var partsRoot: URL {
        let sup = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = sup.appendingPathComponent("Parts", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private var stateFile: URL {
        let sup = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: sup, withIntermediateDirectories: true)
        return sup.appendingPathComponent("state.json")
    }
    func partsDir(for id: UUID) -> URL { partsRoot.appendingPathComponent(id.uuidString, isDirectory: true) }
    func finalURL(for item: DownloadItem) -> URL { categoryDir(for: item).appendingPathComponent(item.filename) }
    func fileExistsCompleted(_ item: DownloadItem) -> Bool {
        FileManager.default.fileExists(atPath: finalURL(for: item).path)
    }

    init() {
        loadState()
        // Wire the background engine. Downloads may have kept going
        // while the app was away; attach to whatever it still holds.
        engine.onProgress = { [weak self] id, segs, live in
            Task { @MainActor in self?.applyProgress(id: id, segments: segs, liveBytes: live) }
        }
        engine.onFinish = { [weak self] id, result, segs in
            Task { @MainActor in self?.applyFinish(id: id, result: result, segments: segs) }
        }
        BackgroundSessionRelay.shared.engine = engine
        if let pending = BackgroundSessionRelay.shared.pendingHandlers
            .removeValue(forKey: BackgroundDownloadEngine.sessionIdentifier) {
            engine.backgroundCompletionHandler = pending
        }
        HLSKit.shared.onProgress = { [weak self] id, fraction in
            Task { @MainActor in
                guard let self, let idx = self.items.firstIndex(where: { $0.id == id }) else { return }
                self.items[idx].hlsFraction = fraction
            }
        }
        HLSKit.shared.onComplete = { [weak self] id, fileURL in
            Task { @MainActor in self?.applyHLSFinish(id: id, fileURL: fileURL) }
        }
        HLSKit.shared.onFailure = { [weak self] id, message in
            Task { @MainActor in
                guard let self, let idx = self.items.firstIndex(where: { $0.id == id }) else { return }
                if self.items[idx].status == .downloading {
                    self.items[idx].status = .failed
                    self.items[idx].errorMessage = message
                    self.saveState()
                }
                self.schedule()
            }
        }
        HLSKit.shared.reconcileOrphans()
        for item in items where !item.isHLS && item.status != .completed {
            let preSegs = engine.segments(for: item.id)
            if let result = engine.attach(itemID: item.id, segments: item.segments, partsDir: partsDir(for: item.id)) {
                applyFinish(id: item.id, result: result, segments: preSegs ?? item.segments)
            } else if item.status == .downloading {
                if engine.hasLiveWork(for: item.id) {
                    engineActive.insert(item.id)
                    if let idx = items.firstIndex(where: { $0.id == item.id }), let segs = preSegs {
                        items[idx].segments = segs
                    }
                } else {
                    // Died while probing/resolving, or its tasks are
                    // gone: settle as paused instead of wedging.
                    if let idx = items.firstIndex(where: { $0.id == item.id }) {
                        items[idx].status = .paused
                        items[idx].debridPhase = nil
                        if let segs = preSegs { items[idx].segments = segs }
                    }
                }
            }
        }
        // HLS jobs do not survive relaunch (the asset session can
        // keep its download, but its bookkeeping here cannot be
        // re-attached reliably): settle them as paused.
        for i in items.indices where items[i].status == .downloading && items[i].isHLS {
            items[i].status = .paused
        }
        // Anything still marked downloading that the engine knows
        // nothing about settles as paused via the orphan sweep.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self else { return }
            self.engine.sweepOrphans(self.items.filter { $0.status == .downloading && !$0.isHLS }.map(\.id))
        }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let wifi = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
            Task { @MainActor in
                guard let self else { return }
                let wasAvailable = self.wifiAvailable
                self.wifiAvailable = wifi
                if AppSettings.wifiOnly && wasAvailable && !wifi {
                    // Wi-Fi only means running downloads stop too.
                    for item in self.items where item.status == .downloading {
                        self.pause(item)
                    }
                }
                self.schedule()
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "path-monitor"))
        speedTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateSpeeds() }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                // Never leave tasks throttle-suspended while the
                // foreground timer cannot run.
                for id in self.throttled { self.setSuspended(false, itemID: id) }
                self.throttled.removeAll()
                self.saveState()
            }
        }
        drainSharedLinks()
        schedule()
    }

    // MARK: Persistence

    @discardableResult
    private func saveState() -> Bool {
        // Headers live in the Keychain, never in this file.
        for item in items { Keychain.setHeaders(item.headers, for: item.id) }
        var snapshot = items
        for i in snapshot.indices {
            snapshot[i].speedBytesPerSec = 0
            snapshot[i].etaSeconds = -1
            snapshot[i].headers = [:]
        }
        guard let data = try? JSONEncoder().encode(snapshot) else { return false }
        do {
            try data.write(to: stateFile,
                           options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var url = stateFile
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? url.setResourceValues(values)
            return true
        } catch {
            return false
        }
    }

    private func loadState() {
        guard let data = try? Data(contentsOf: stateFile) else { return }
        // Decode row by row so one bad entry cannot wipe the queue.
        struct LossyItem: Decodable {
            var item: DownloadItem?
            init(from decoder: Decoder) throws {
                item = try? DownloadItem(from: decoder)
            }
        }
        guard let rows = try? JSONDecoder().decode([LossyItem].self, from: data) else {
            let backup = stateFile.appendingPathExtension("bak-\(Int(Date().timeIntervalSince1970))")
            try? FileManager.default.copyItem(at: stateFile, to: backup)
            return
        }
        items = rows.compactMap(\.item).map { item in
            var item = item
            item.speedBytesPerSec = 0
            item.etaSeconds = -1
            item.transientBytes = item.downloadedBytes
            item.headers = Keychain.headers(for: item.id)
            if item.headersHost == nil, !item.headers.isEmpty {
                item.headersHost = URL(string: item.originalURLString ?? item.urlString)?.host
            }
            return item
        }
    }

    // MARK: Adding

    /// Adds one link per line of `text`. Returns (added, invalid,
    /// duplicates). Exact duplicates already in the list are skipped.
    /// `headers` carries per-download HTTP credentials, bound to the
    /// first link's host only so a batch cannot spray them at other
    /// hosts.
    @discardableResult
    func addURLs(text: String, customFilename: String, headers: [String: String] = [:],
                 connections: Int? = nil, directOnly: Bool = false) -> (Int, Int, Int) {
        var added = 0, invalid = 0, duplicates = 0
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let headersHost = lines.lazy.compactMap { URL(string: $0)?.host?.lowercased() }.first
        for line in lines {
            if items.contains(where: { $0.urlString == line || $0.originalURLString == line }) {
                duplicates += 1; continue
            }
            if DebridLinks.isMagnet(line) {
                var item = DownloadItem(urlString: line, filename: uniqueFilename(DebridLinks.magnetName(line), category: .other))
                item.isMagnet = true
                item.originalURLString = line
                item.debridResolved = false
                item.categoryName = DownloadCategory.other.name
                if let service = DebridStore.shared.firstVerified() {
                    item.viaDebrid = service.displayName
                    item.debridService = service.rawValue
                }
                items.append(item)
                added += 1
                continue
            }
            guard let url = URL(string: line), let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https", url.host != nil else { invalid += 1; continue }
            var name = ""
            var isCustom = false
            if lines.count == 1 && !customFilename.trimmingCharacters(in: .whitespaces).isEmpty {
                name = sanitizeFilename(customFilename)
                isCustom = true
            } else {
                name = sanitizeFilename(url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent)
                if name == "download" || name.isEmpty {
                    name = "file-\(UUID().uuidString.prefix(6).lowercased())"
                }
            }
            let isHLS = url.pathExtension.lowercased() == "m3u8"
            if isHLS && (name as NSString).pathExtension.lowercased() == "m3u8" {
                name = (name as NSString).deletingPathExtension + ".mp4"
            }
            name = uniqueFilename(name, category: DownloadCategory.detect(filename: name))
            var item = DownloadItem(urlString: line, filename: name)
            item.customName = isCustom
            item.isHLS = isHLS
            item.directOnly = directOnly
            if let host = url.host?.lowercased(), host == headersHost {
                item.headers = headers
                item.headersHost = host
            }
            item.connectionsOverride = connections
            item.categoryName = DownloadCategory.detect(filename: name).name
            // Routing, in the original spirit: a .torrent file or a
            // hoster link supported by a verified debrid service goes
            // through that service; a public Telegram post link is
            // resolved from its embed page at start.
            if !directOnly, url.pathExtension.lowercased() == "torrent",
               let service = DebridStore.shared.firstVerified() {
                item.isTorrentFile = true
                item.viaDebrid = service.displayName
                item.debridService = service.rawValue
                item.originalURLString = line
                item.debridResolved = false
            } else if ["t.me", "telegram.me", "www.t.me", "www.telegram.me"]
                        .contains(url.host?.lowercased() ?? "") {
                item.isTelegram = true
                item.telegramResolved = false
            } else if !directOnly, let host = url.host,
                      let service = DebridStore.shared.service(forHost: host) {
                item.viaDebrid = service.displayName
                item.debridService = service.rawValue
                item.originalURLString = line
                item.debridResolved = false
            }
            items.append(item)
            added += 1
        }
        if added > 0 {
            requestNotificationAuthorizationOnce()
            saveState(); schedule()
        }
        return (added, invalid, duplicates)
    }

    /// Imports a file the built-in browser had to fetch itself
    /// (form-post and blob downloads WebKit handles internally)
    /// into the category folders as a finished download.
    @discardableResult
    func importCompletedFile(at source: URL, suggestedFilename: String) -> Bool {
        let category = DownloadCategory.detect(filename: suggestedFilename)
        let name = uniqueFilename(sanitizeFilename(suggestedFilename), category: category)
        var item = DownloadItem(urlString: "", filename: name)
        item.categoryName = category.name
        let dest = finalURL(for: item)
        do {
            try FileManager.default.moveItem(at: source, to: dest)
        } catch {
            do {
                try FileManager.default.copyItem(at: source, to: dest)
                try? FileManager.default.removeItem(at: source)
            } catch {
                return false
            }
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?
            .int64Value ?? -1
        item.status = .completed
        item.totalBytes = size
        item.probed = true
        items.append(item)
        saveState()
        notifyCompleted(item)
        return true
    }

    private func uniqueFilename(_ name: String, category: DownloadCategory,
                                excluding excludedID: UUID? = nil) -> String {
        var candidate = name
        var n = 2
        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        let dir = downloadsDir.appendingPathComponent(category.name, isDirectory: true)
        while items.contains(where: {
                $0.id != excludedID &&
                $0.filename.lowercased() == candidate.lowercased() &&
                $0.categoryName == category.name
              }) ||
              FileManager.default.fileExists(atPath: dir.appendingPathComponent(candidate).path) {
            candidate = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
            n += 1
        }
        return candidate
    }

    // MARK: Controls

    /// Restart preparation: debrid and Telegram direct links expire,
    /// so a resolved item re-resolves from its original link. Parts
    /// are kept; the probe's validator check discards them if the
    /// file changed.
    private func resetForRestart(_ idx: Int) {
        if items[idx].debridResolved == true, let original = items[idx].originalURLString {
            items[idx].urlString = original
            items[idx].debridResolved = false
            items[idx].probed = false
        }
        if items[idx].telegramResolved == true, let original = items[idx].originalURLString {
            items[idx].urlString = original
            items[idx].telegramResolved = false
            items[idx].probed = false
        }
        items[idx].debridPhase = nil
        items[idx].retryAfter = nil
    }

    private func bumpGeneration(_ id: UUID) -> Int {
        let next = (generations[id] ?? 0) + 1
        generations[id] = next
        return next
    }
    private func isCurrent(_ id: UUID, _ generation: Int) -> Bool {
        generations[id] == generation &&
        items.first(where: { $0.id == id })?.status == .downloading &&
        !Task.isCancelled
    }

    func pause(_ item: DownloadItem) {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        _ = bumpGeneration(item.id)
        activeTasks[item.id]?.cancel()
        activeTasks.removeValue(forKey: item.id)
        restartAfterStop.remove(item.id)
        items[idx].debridPhase = nil
        throttled.remove(item.id)
        if items[idx].isHLS {
            HLSKit.shared.suspend(itemID: item.id)
            items[idx].status = .paused
            saveState(); updateIdleTimer(); schedule()
            return
        }
        let wasActive = engineActive.contains(item.id)
        items[idx].status = .paused
        if wasActive { engine.pause(itemID: item.id) }
        saveState()
        updateIdleTimer()
        schedule()
    }

    func resume(_ item: DownloadItem) {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        if items[idx].status == .completed { return }
        if items[idx].status == .failed { items[idx].autoRetried = nil }
        resetForRestart(idx)
        items[idx].status = .queued
        items[idx].errorMessage = nil
        // A pause is still settling in the engine: restart as soon
        // as its paused result lands instead of dropping the resume.
        if engineActive.contains(item.id) { restartAfterStop.insert(item.id) }
        saveState()
        schedule()
    }

    func retry(_ item: DownloadItem) { resume(item) }

    func delete(_ item: DownloadItem) {
        _ = bumpGeneration(item.id)
        activeTasks[item.id]?.cancel()
        activeTasks.removeValue(forKey: item.id)
        restartAfterStop.remove(item.id)
        if item.isHLS { HLSKit.shared.cancel(itemID: item.id) }
        engine.cancel(itemID: item.id)
        engine.acknowledge(itemID: item.id)
        engineActive.remove(item.id)
        throttled.remove(item.id)
        try? FileManager.default.removeItem(at: partsDir(for: item.id))
        // Only a completed item owns its final file; deleting a
        // queued/paused row must never erase an unrelated file that
        // happens to sit at that path.
        if item.status == .completed {
            try? FileManager.default.removeItem(at: finalURL(for: item))
        }
        Keychain.deleteHeaders(for: item.id)
        items.removeAll { $0.id == item.id }
        saveState()
        schedule()
        updateIdleTimer()
    }

    func pauseAll() { for item in items where item.status == .downloading || item.status == .queued { pause(item) } }
    func resumeAll() {
        for i in items.indices where items[i].status == .paused || items[i].status == .failed {
            resetForRestart(i)
            items[i].status = .queued; items[i].errorMessage = nil
        }
        saveState(); schedule()
    }
    func clearCompleted() {
        // List entries only; the downloaded files stay in
        // Documents/Downloads (visible in the Files app).
        for item in items where item.status == .completed {
            Keychain.deleteHeaders(for: item.id)
        }
        items.removeAll { $0.status == .completed }
        saveState()
    }

    /// Settings changed (concurrency, Wi-Fi only, keep awake, speed).
    func settingsChanged() {
        if AppSettings.wifiOnly && !wifiAvailable {
            for item in items where item.status == .downloading { pause(item) }
        }
        updateIdleTimer()
        schedule()
    }

    // MARK: Scheduling

    private func schedule() {
        if AppSettings.wifiOnly && !wifiAvailable { updateIdleTimer(); return }
        let active = items.filter { $0.status == .downloading }.count
        guard active < AppSettings.maxSimultaneous else { return }
        for item in items where item.status == .queued {
            if items.filter({ $0.status == .downloading }).count >= AppSettings.maxSimultaneous { break }
            if let retryAfter = item.retryAfter, retryAfter > Date() { continue }
            start(item)
        }
        updateIdleTimer()
    }

    private func start(_ item: DownloadItem) {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        if engineActive.contains(item.id) { restartAfterStop.insert(item.id); return }
        items[idx].status = .downloading
        items[idx].retryAfter = nil
        saveState()
        let current = items[idx]
        let generation = bumpGeneration(item.id)
        func track(_ work: @escaping () async -> Void) {
            activeTasks[item.id] = Task { @MainActor [weak self] in
                await work()
                if self?.generations[item.id] == generation {
                    self?.activeTasks.removeValue(forKey: item.id)
                }
            }
        }
        if (current.isMagnet == true || current.isTorrentFile == true) && current.debridResolved != true {
            track { [weak self] in await self?.resolveTorrentAndStart(current, generation: generation) }
        } else if current.debridService != nil && current.debridResolved != true {
            track { [weak self] in await self?.resolveDebridAndStart(current, generation: generation) }
        } else if current.isTelegram == true && current.telegramResolved != true {
            track { [weak self] in await self?.resolveTelegramAndStart(current, generation: generation) }
        } else if current.isHLS {
            startHLS(current)
        } else if !current.probed {
            if current.debridService == nil && current.directOnly != true {
                // Auto debrid routing: check the link against the
                // saved, verified services right now (with fresh
                // hoster lists), not only when the link was added.
                track { [weak self] in await self?.routeViaDebridIfSupported(current, generation: generation) }
            } else {
                track { [weak self] in await self?.probeAndStart(current, generation: generation) }
            }
        } else {
            startRunner(current)
        }
        updateIdleTimer()
    }

    /// Start-time debrid check: if any saved verified service
    /// supports this link's host, route the download through it;
    /// otherwise download directly.
    private func routeViaDebridIfSupported(_ item: DownloadItem, generation: Int) async {
        guard let host = URL(string: item.urlString)?.host,
              let service = await DebridStore.shared.refreshedService(forHost: host) else {
            if isCurrent(item.id, generation) { await probeAndStart(item, generation: generation) }
            return
        }
        guard isCurrent(item.id, generation),
              let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[idx].viaDebrid = service.displayName
        items[idx].debridService = service.rawValue
        items[idx].originalURLString = item.urlString
        items[idx].debridResolved = false
        saveState()
        await resolveDebridAndStart(items[idx], generation: generation)
    }

    /// Magnets and .torrent files: the debrid service fetches the
    /// torrent on its own servers, then the resulting files download
    /// like any other debrid link. There is no direct-download
    /// fallback for a magnet, so a failure fails the item with the
    /// service's message.
    private func resolveTorrentAndStart(_ item: DownloadItem, generation: Int) async {
        // A magnet added before any key was verified picks up the
        // current verified service on each fresh attempt.
        var item = item
        if DebridServiceID(rawValue: item.debridService ?? "") == nil,
           let service = DebridStore.shared.firstVerified() {
            item.debridService = service.rawValue
            item.viaDebrid = service.displayName
            if let idx = items.firstIndex(where: { $0.id == item.id }) {
                items[idx].debridService = service.rawValue
                items[idx].viaDebrid = service.displayName
            }
        }
        guard let serviceID = DebridServiceID(rawValue: item.debridService ?? "") else {
            fail(item.id, "Magnets and torrents need a debrid service. Add a TorBox, Premiumize or Real-Debrid key in Settings and tap Test to verify it.")
            return
        }
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[idx].debridPhase = "\(serviceID.displayName): preparing torrent"
        saveState()
        do {
            let files: [DebridFile]
            let onPhase: (String) -> Void = { [weak self] text in
                Task { @MainActor in
                    guard let self, let i = self.items.firstIndex(where: { $0.id == item.id }),
                          self.items[i].status == .downloading else { return }
                    self.items[i].debridPhase = text
                }
            }
            if item.isMagnet == true {
                files = try await DebridStore.shared.resolveMagnet(item.urlString, service: serviceID, onPhase: onPhase)
            } else if let torrentURL = URL(string: item.originalURLString ?? item.urlString) {
                files = try await DebridStore.shared.resolveTorrentURL(torrentURL, service: serviceID, onPhase: onPhase)
            } else {
                throw DebridError.message("The torrent link is not valid.")
            }
            guard isCurrent(item.id, generation),
                  let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
            items[idx].debridPhase = nil
            // Restarting one file of a set re-requests only that file.
            let wantedKey = items[idx].debridFileKey
            let selected = wantedKey.flatMap { key in
                files.first { sanitizeFilename($0.filename ?? $0.directURL.lastPathComponent) == key }
            } ?? files.first
            guard let first = selected else { throw DebridError.message("The torrent contained no files.") }
            items[idx].urlString = first.directURL.absoluteString
            items[idx].headers = [:]
            items[idx].headersHost = nil
            if items[idx].customName != true, let fn = first.filename, !fn.isEmpty {
                let cat = DownloadCategory.detect(filename: fn)
                items[idx].filename = uniqueFilename(sanitizeFilename(fn), category: cat, excluding: item.id)
                items[idx].categoryName = cat.name
            }
            items[idx].debridFileKey = sanitizeFilename(first.filename ?? first.directURL.lastPathComponent)
            items[idx].debridResolved = true
            items[idx].isHLS = first.directURL.pathExtension.lowercased() == "m3u8"
            if wantedKey == nil {
                var insertAt = idx + 1
                for extra in files where extra.directURL != first.directURL {
                    let fn = sanitizeFilename(extra.filename ?? extra.directURL.lastPathComponent)
                    let cat = DownloadCategory.detect(filename: fn)
                    var extraItem = DownloadItem(
                        urlString: extra.directURL.absoluteString,
                        filename: uniqueFilename(fn, category: cat))
                    extraItem.categoryName = cat.name
                    extraItem.viaDebrid = serviceID.displayName
                    extraItem.debridService = serviceID.rawValue
                    extraItem.originalURLString = item.originalURLString
                    extraItem.debridResolved = true
                    extraItem.isMagnet = item.isMagnet
                    extraItem.isTorrentFile = item.isTorrentFile
                    extraItem.debridFileKey = fn
                    extraItem.connectionsOverride = item.connectionsOverride
                    extraItem.isHLS = extra.directURL.pathExtension.lowercased() == "m3u8"
                    items.insert(extraItem, at: insertAt)
                    insertAt += 1
                }
            }
            saveState()
            if let j = items.firstIndex(where: { $0.id == item.id }) {
                if items[j].isHLS { startHLS(items[j]) }
                else { await probeAndStart(items[j], generation: generation) }
            }
            schedule()
        } catch {
            guard isCurrent(item.id, generation),
                  let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
            items[idx].debridPhase = nil
            fail(item.id, scrubSecrets((error as? DebridError)?.errorDescription ?? error.localizedDescription))
        }
    }

    /// Resolves a debrid-routed hoster link to direct link(s), then
    /// hands over to the normal probe/start. Each verified service
    /// is tried at most once; if all fail the item fails with the
    /// service's message instead of saving the hoster's web page
    /// as a completed file.
    private func resolveDebridAndStart(_ item: DownloadItem, generation: Int,
                                       tried: Set<DebridServiceID> = []) async {
        guard let serviceID = DebridServiceID(rawValue: item.debridService ?? ""),
              let original = URL(string: item.originalURLString ?? item.urlString) else {
            await probeAndStart(item, generation: generation); return
        }
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[idx].debridPhase = "Fetching via \(serviceID.displayName)"
        saveState()
        do {
            let files = try await DebridStore.shared.resolve(url: original, service: serviceID)
            guard isCurrent(item.id, generation),
                  let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
            items[idx].debridPhase = nil
            let wantedKey = items[idx].debridFileKey
            let selected = wantedKey.flatMap { key in
                files.first { sanitizeFilename($0.filename ?? $0.directURL.lastPathComponent) == key }
            } ?? files.first
            guard let first = selected else { throw DebridError.message("No files returned.") }
            items[idx].urlString = first.directURL.absoluteString
            items[idx].headers = [:]
            items[idx].headersHost = nil
            if items[idx].customName != true, let fn = first.filename, !fn.isEmpty {
                let cat = DownloadCategory.detect(filename: fn)
                items[idx].filename = uniqueFilename(sanitizeFilename(fn), category: cat, excluding: item.id)
                items[idx].categoryName = cat.name
            }
            items[idx].debridFileKey = sanitizeFilename(first.filename ?? first.directURL.lastPathComponent)
            items[idx].debridResolved = true
            items[idx].isHLS = first.directURL.pathExtension.lowercased() == "m3u8"
            if wantedKey == nil {
                var insertAt = idx + 1
                for extra in files where extra.directURL != first.directURL {
                    let fn = sanitizeFilename(extra.filename ?? extra.directURL.lastPathComponent)
                    let cat = DownloadCategory.detect(filename: fn)
                    var extraItem = DownloadItem(
                        urlString: extra.directURL.absoluteString,
                        filename: uniqueFilename(fn, category: cat))
                    extraItem.categoryName = cat.name
                    extraItem.viaDebrid = serviceID.displayName
                    extraItem.debridService = serviceID.rawValue
                    extraItem.originalURLString = item.originalURLString
                    extraItem.debridResolved = true
                    extraItem.debridFileKey = fn
                    extraItem.connectionsOverride = item.connectionsOverride
                    extraItem.isHLS = extra.directURL.pathExtension.lowercased() == "m3u8"
                    items.insert(extraItem, at: insertAt)
                    insertAt += 1
                }
            }
            saveState()
            if let j = items.firstIndex(where: { $0.id == item.id }) {
                if items[j].isHLS { startHLS(items[j]) }
                else { await probeAndStart(items[j], generation: generation) }
            }
            schedule()
        } catch {
            guard isCurrent(item.id, generation) else { return }
            let message = scrubSecrets((error as? DebridError)?.errorDescription ?? error.localizedDescription)
            // Try each other saved service that supports this host,
            // at most once each.
            var triedNow = tried
            triedNow.insert(serviceID)
            if let host = original.host {
                for candidate in DebridServiceID.priority where !triedNow.contains(candidate) {
                    if await DebridStore.shared.refreshedService(forHost: host, excluding: nil) == candidate
                        || DebridStore.shared.service(forHost: host) == candidate {
                        guard isCurrent(item.id, generation),
                              let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
                        items[idx].viaDebrid = candidate.displayName
                        items[idx].debridService = candidate.rawValue
                        saveState()
                        await resolveDebridAndStart(items[idx], generation: generation, tried: triedNow)
                        return
                    }
                }
            }
            guard isCurrent(item.id, generation),
                  let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
            items[idx].debridPhase = nil
            fail(item.id, message)
        }
    }

    /// Public Telegram post links (the TDL route): the file is read
    /// from the post's public embed page, then downloads normally.
    /// Private posts need a logged-in Telegram session, which an app
    /// cannot hold; those fail with that explanation.
    private func resolveTelegramAndStart(_ item: DownloadItem, generation: Int) async {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[idx].debridPhase = "Reading Telegram post"
        saveState()
        do {
            let resolved = try await TelegramResolver.resolve(postURLString: item.urlString)
            guard isCurrent(item.id, generation),
                  let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
            items[idx].debridPhase = nil
            items[idx].originalURLString = items[idx].urlString
            items[idx].urlString = resolved.directURL.absoluteString
            items[idx].telegramResolved = true
            items[idx].headers = [:]
            items[idx].headersHost = nil
            if items[idx].customName != true {
                let fn = sanitizeFilename(resolved.filename)
                let cat = DownloadCategory.detect(filename: fn)
                items[idx].filename = uniqueFilename(fn, category: cat, excluding: item.id)
                items[idx].categoryName = cat.name
                items[idx].isHLS = (fn as NSString).pathExtension.lowercased() == "m3u8"
            }
            saveState()
            if items[idx].isHLS {
                startHLS(items[idx])
            } else {
                await probeAndStart(items[idx], generation: generation)
            }
        } catch {
            guard isCurrent(item.id, generation),
                  let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
            items[idx].debridPhase = nil
            fail(item.id, scrubSecrets((error as? TelegramError)?.errorDescription ?? error.localizedDescription))
        }
    }

    private func startHLS(_ item: DownloadItem) {
        guard let url = URL(string: item.urlString) else { fail(item.id, "Invalid URL"); return }
        if HLSKit.shared.hasTask(itemID: item.id) {
            HLSKit.shared.resume(itemID: item.id)
        } else {
            HLSKit.shared.start(itemID: item.id, url: url, headers: item.headers(for: url),
                                title: item.filename, wifiOnly: AppSettings.wifiOnly)
        }
    }

    private func applyHLSFinish(id: UUID, fileURL: URL) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        let item = items[idx]
        var dest = finalURL(for: item)
        do {
            if FileManager.default.fileExists(atPath: dest.path) {
                let unique = uniqueFilename(item.filename, category: item.category, excluding: item.id)
                items[idx].filename = unique
                dest = categoryDir(for: items[idx]).appendingPathComponent(unique)
            }
            try FileManager.default.moveItem(at: fileURL, to: dest)
            items[idx].status = .completed
            items[idx].hlsFraction = 1
            items[idx].errorMessage = nil
            if let size = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?.int64Value {
                items[idx].totalBytes = size
            }
            Keychain.deleteHeaders(for: item.id)
            items[idx].headers = [:]
            notifyCompleted(items[idx])
        } catch {
            items[idx].status = .failed
            items[idx].errorMessage = "Couldn't save the file: \(error.localizedDescription)"
        }
        saveState()
        updateIdleTimer()
        schedule()
    }

    // MARK: Probe + segments

    /// Header-only probe: bytes(for:) returns as soon as response
    /// headers arrive and the task is cancelled immediately, so a
    /// server that ignores Range can never make the probe buffer
    /// the whole file. Captures validators for If-Range.
    private func probeAndStart(_ item: DownloadItem, generation: Int) async {
        guard let url = URL(string: item.urlString),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil else { fail(item.id, "Invalid URL"); return }
        var total: Int64 = -1
        var ranges = false
        var dispositionName: String? = nil
        var etag: String? = nil
        var lastModified: String? = nil
        var contentType: String? = nil

        func probeRequest(method: String, range: Bool) async -> HTTPURLResponse? {
            var req = URLRequest(url: url)
            req.httpMethod = method
            for (k, v) in item.headers(for: url) { req.setValue(v, forHTTPHeaderField: k) }
            req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            if AppSettings.wifiOnly {
                req.allowsCellularAccess = false
                req.allowsExpensiveNetworkAccess = false
            }
            if range { req.setValue("bytes=0-0", forHTTPHeaderField: "Range") }
            req.timeoutInterval = 30
            do {
                let (bytes, response) = try await PrivateSession.shared.bytes(for: req)
                bytes.task.cancel()
                return response as? HTTPURLResponse
            } catch {
                return nil
            }
        }

        if let http = await probeRequest(method: "HEAD", range: false),
           (200...299).contains(http.statusCode) {
            total = http.expectedContentLength
            if let ar = http.value(forHTTPHeaderField: "Accept-Ranges") {
                ranges = ar.lowercased().contains("bytes")
            }
            dispositionName = filenameFromDisposition(http.value(forHTTPHeaderField: "Content-Disposition"))
            etag = http.value(forHTTPHeaderField: "ETag")
            lastModified = http.value(forHTTPHeaderField: "Last-Modified")
            contentType = http.value(forHTTPHeaderField: "Content-Type")
        }
        if total < 0 || !ranges {
            if let http = await probeRequest(method: "GET", range: true) {
                if http.statusCode == 206 {
                    ranges = true
                    if let cr = http.value(forHTTPHeaderField: "Content-Range"),
                       let slash = cr.lastIndex(of: "/") {
                        total = Int64(cr[cr.index(after: slash)...]) ?? total
                    }
                } else if (200...299).contains(http.statusCode), total < 0 {
                    total = http.expectedContentLength
                }
                if dispositionName == nil {
                    dispositionName = filenameFromDisposition(http.value(forHTTPHeaderField: "Content-Disposition"))
                }
                if etag == nil { etag = http.value(forHTTPHeaderField: "ETag") }
                if lastModified == nil { lastModified = http.value(forHTTPHeaderField: "Last-Modified") }
                if contentType == nil { contentType = http.value(forHTTPHeaderField: "Content-Type") }
            }
        }
        guard isCurrent(item.id, generation),
              let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        // A debrid-resolved link that now serves an HTML page is a
        // landing/sign-in page, not the file.
        if items[idx].debridResolved == true,
           let contentType, contentType.lowercased().contains("text/html"),
           dispositionName == nil,
           !["html", "htm"].contains((items[idx].filename as NSString).pathExtension.lowercased()) {
            fail(item.id, "The resolved link returned a web page instead of the file. Retry to resolve it again.")
            return
        }
        // File changed since parts were downloaded: discard parts.
        let oldValidator = items[idx].etag ?? items[idx].lastModified
        let newValidator = etag ?? lastModified
        if let oldValidator, let newValidator, oldValidator != newValidator,
           items[idx].downloadedBytes > 0 {
            items[idx].segments = []
            items[idx].transientBytes = 0
            try? FileManager.default.removeItem(at: partsDir(for: item.id))
        }
        items[idx].totalBytes = total
        items[idx].supportsRanges = ranges
        items[idx].probed = true
        if let etag { items[idx].etag = etag }
        if let lastModified { items[idx].lastModified = lastModified }
        if let dn = dispositionName, !dn.isEmpty, items[idx].customName != true {
            let clean = sanitizeFilename(dn)
            let cat = DownloadCategory.detect(filename: clean)
            items[idx].filename = uniqueFilename(clean, category: cat, excluding: item.id)
            items[idx].categoryName = cat.name
        }
        if total == 0 {
            // Zero-byte file: publish an empty file directly.
            let dest = finalURL(for: items[idx])
            if !FileManager.default.fileExists(atPath: dest.path) {
                FileManager.default.createFile(atPath: dest.path, contents: nil)
            }
            items[idx].status = .completed
            items[idx].transientBytes = 0
            saveState()
            notifyCompleted(items[idx])
            schedule()
            return
        }
        items[idx].segments = makeSegments(total: total, ranges: ranges,
                                           existing: items[idx].segments,
                                           connections: items[idx].connectionsOverride ?? AppSettings.connections)
        saveState()
        startRunner(items[idx])
    }

    private func filenameFromDisposition(_ header: String?) -> String? {
        guard let header else { return nil }
        if let range = header.range(of: "filename\\*\\s*=\\s*[^']*''([^;]+)", options: .regularExpression) {
            let raw = String(header[range])
            if let last = raw.split(separator: "''").last {
                return String(last).removingPercentEncoding ?? String(last)
            }
        }
        if let range = header.range(of: "filename\\s*=\\s*\"([^\"]+)\"", options: [.regularExpression, .caseInsensitive]) {
            let m = String(header[range])
            if let first = m.firstIndex(of: "\""), let last = m.lastIndex(of: "\""), first != last {
                return String(m[m.index(after: first)..<last])
            }
        }
        if let range = header.range(of: "filename\\s*=\\s*([^;\\s]+)", options: [.regularExpression, .caseInsensitive]) {
            let m = String(header[range])
            return String(m.split(separator: "=").last ?? "")
        }
        return nil
    }

    /// AB Download Manager splits into up to `connections` parts
    /// (default 8) with a 512 KB minimum part size.
    private func makeSegments(total: Int64, ranges: Bool, existing: [SegmentInfo], connections: Int) -> [SegmentInfo] {
        if !existing.isEmpty, total >= 0, existing.last!.end == total - 1 {
            return existing
        }
        if !existing.isEmpty && total < 0 { return existing }
        if ranges, total >= 1_048_576, connections > 1 {
            let n = min(connections, max(1, Int(total / 524_288)))
            let count = max(2, n)
            var segs: [SegmentInfo] = []
            let chunk = total / Int64(count)
            for i in 0..<count {
                let start = Int64(i) * chunk
                let end = (i == count - 1) ? total - 1 : start + chunk - 1
                segs.append(SegmentInfo(start: start, end: end))
            }
            return segs
        }
        return [SegmentInfo(start: 0, end: total >= 0 ? total - 1 : -1)]
    }

    private func startRunner(_ item: DownloadItem) {
        guard let idx = items.firstIndex(where: { $0.id == item.id }), !engineActive.contains(item.id),
              let url = URL(string: item.urlString) else { return }
        engineActive.insert(item.id)
        engine.start(itemID: item.id, url: url, segments: items[idx].segments,
                     partsDir: partsDir(for: item.id),
                     headers: items[idx].headers(for: url),
                     validator: items[idx].etag ?? items[idx].lastModified,
                     supportsRanges: items[idx].supportsRanges,
                     wifiOnly: AppSettings.wifiOnly)
    }

    // MARK: Engine callbacks

    private func applyProgress(id: UUID, segments: [SegmentInfo], liveBytes: Int64) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].segments = segments
        items[idx].transientBytes = liveBytes
        progressSaveCounter += 1
        if progressSaveCounter % 20 == 0 { saveState() }
    }

    private func applyFinish(id: UUID, result: RunnerResult, segments: [SegmentInfo]) {
        engineActive.remove(id)
        throttled.remove(id)
        guard let idx = items.firstIndex(where: { $0.id == id }) else {
            engine.acknowledge(itemID: id); schedule(); return
        }
        items[idx].segments = segments
        items[idx].transientBytes = segments.reduce(0) { $0 + $1.downloaded }
        switch result {
        case .paused:
            if items[idx].status == .downloading { items[idx].status = .paused }
            saveState()
            engine.acknowledge(itemID: id)
            if restartAfterStop.remove(id) != nil, items[idx].status == .queued || items[idx].status == .paused {
                items[idx].status = .queued
                saveState()
            }
        case .failed(let message):
            if items[idx].status == .paused {
                saveState(); engine.acknowledge(itemID: id); break
            }
            if items[idx].autoRetried != true {
                items[idx].autoRetried = true
                resetForRestart(idx)
                items[idx].status = .queued
                items[idx].errorMessage = nil
                items[idx].retryAfter = Date().addingTimeInterval(2)
                saveState()
                engine.acknowledge(itemID: id)
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 2_100_000_000)
                    self?.schedule()
                }
                updateIdleTimer()
                return
            }
            items[idx].status = .failed
            items[idx].errorMessage = scrubSecrets(message)
            saveState()
            engine.acknowledge(itemID: id)
        case .rangeIgnored:
            if !items[idx].rangeFallbackTried && items[idx].totalBytes > 0 {
                items[idx].rangeFallbackTried = true
                items[idx].supportsRanges = false
                items[idx].segments = [SegmentInfo(start: 0, end: items[idx].totalBytes - 1)]
                items[idx].transientBytes = 0
                try? FileManager.default.removeItem(at: partsDir(for: id))
                items[idx].status = .downloading
                saveState()
                engine.acknowledge(itemID: id)
                startRunner(items[idx])
                return
            }
            items[idx].status = .failed
            items[idx].errorMessage = "Server does not honour range requests for this file."
            saveState()
            engine.acknowledge(itemID: id)
        case .finished:
            guard !assembling.contains(id) else { return }
            assembling.insert(id)
            let item = items[idx]
            let parts = partsDir(for: id)
            let destDir = categoryDir(for: item)
            Task { @MainActor [weak self] in
                let outcome = await Task.detached(priority: .utility) {
                    Self.assemble(item: item, partsDir: parts, destDir: destDir)
                }.value
                guard let self else { return }
                self.assembling.remove(id)
                guard let j = self.items.firstIndex(where: { $0.id == id }) else {
                    self.engine.acknowledge(itemID: id); self.schedule(); return
                }
                if let published = outcome {
                    self.items[j].filename = published.lastPathComponent
                    self.items[j].status = .completed
                    self.items[j].errorMessage = nil
                    if let size = (try? FileManager.default.attributesOfItem(atPath: published.path)[.size] as? NSNumber)?.int64Value {
                        self.items[j].totalBytes = size
                        self.items[j].transientBytes = size
                    }
                    try? FileManager.default.removeItem(at: parts)
                    Keychain.deleteHeaders(for: id)
                    self.items[j].headers = [:]
                    self.saveState()
                    self.engine.acknowledge(itemID: id)
                    self.notifyCompleted(self.items[j])
                } else {
                    self.items[j].status = .failed
                    self.items[j].errorMessage = "Download finished but the file could not be assembled. Retry to re-download missing parts."
                    // Reset done flags for missing/short parts so a
                    // retry actually fetches them.
                    for k in self.items[j].segments.indices where self.items[j].segments[k].isDone {
                        let part = parts.appendingPathComponent("part-\(k)")
                        let size = (try? FileManager.default.attributesOfItem(atPath: part.path)[.size] as? NSNumber)?.int64Value ?? -1
                        if size != self.items[j].segments[k].length {
                            self.items[j].segments[k].downloaded = 0
                        }
                    }
                    self.saveState()
                    self.engine.acknowledge(itemID: id)
                }
                self.updateIdleTimer()
                self.schedule()
            }
            return
        }
        updateIdleTimer()
        schedule()
    }

    private func fail(_ id: UUID, _ message: String) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].status = .failed
        items[idx].errorMessage = scrubSecrets(message)
        saveState()
        schedule()
    }

    // MARK: Notifications + shared links

    private func requestNotificationAuthorizationOnce() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
    }

    private func notifyCompleted(_ item: DownloadItem) {
        let content = UNMutableNotificationContent()
        content.title = "Download complete"
        content.body = item.filename
        content.sound = .default
        let request = UNNotificationRequest(identifier: "done-\(item.id.uuidString)",
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    /// Links handed over by the share extension wait in the App
    /// Group container as one file per share batch (plus the legacy
    /// pending-links.json); drain them into the queue, deleting a
    /// batch only after the queue is saved.
    func drainSharedLinks() {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.com.c12n.dfdm") else { return }
        var files: [URL] = []
        if let contents = try? FileManager.default.contentsOfDirectory(
            at: container, includingPropertiesForKeys: nil) {
            files = contents.filter {
                $0.lastPathComponent.hasPrefix("pending-") && $0.pathExtension == "json"
            }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        for file in files {
            var links: [String] = []
            let coordinator = NSFileCoordinator()
            var coordError: NSError?
            coordinator.coordinate(readingItemAt: file, options: [], error: &coordError) { url in
                if let data = try? Data(contentsOf: url),
                   let decoded = try? JSONDecoder().decode([String].self, from: data) {
                    links = decoded
                }
            }
            guard !links.isEmpty else { continue }
            addURLs(text: links.joined(separator: "\n"), customFilename: "")
            if saveState() {
                coordinator.coordinate(writingItemAt: file, options: .forDeleting, error: &coordError) { url in
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
    }

    /// Concatenate part files into a private staging file, verify,
    /// then publish without overwriting anything. Runs off the main
    /// actor; returns the published URL.
    nonisolated static func assemble(item: DownloadItem, partsDir: URL, destDir: URL) -> URL? {
        // Idempotent replay: already published with the right size.
        let intended = destDir.appendingPathComponent(item.filename)
        if item.totalBytes > 0,
           let size = (try? FileManager.default.attributesOfItem(atPath: intended.path)[.size] as? NSNumber)?.int64Value,
           size == item.totalBytes,
           !FileManager.default.fileExists(atPath: partsDir.appendingPathComponent("part-0").path) {
            return intended
        }
        for i in item.segments.indices {
            let part = partsDir.appendingPathComponent("part-\(i)")
            guard let size = (try? FileManager.default.attributesOfItem(atPath: part.path)[.size] as? NSNumber)?.int64Value
            else { return nil }
            if item.segments[i].length >= 0 && size != item.segments[i].length { return nil }
        }
        // Single segment: move the part into place when possible.
        let staging = partsDir.appendingPathComponent("assembled.tmp")
        try? FileManager.default.removeItem(at: staging)
        if item.segments.count == 1 {
            do {
                try FileManager.default.copyItem(
                    at: partsDir.appendingPathComponent("part-0"), to: staging)
            } catch { return nil }
        } else {
            guard FileManager.default.createFile(atPath: staging.path, contents: nil),
                  let out = try? FileHandle(forWritingTo: staging) else { return nil }
            do {
                for i in item.segments.indices {
                    let input = try FileHandle(forReadingFrom: partsDir.appendingPathComponent("part-\(i)"))
                    while true {
                        let chunk = try input.read(upToCount: 1_048_576) ?? Data()
                        if chunk.isEmpty { break }
                        try out.write(contentsOf: chunk)
                    }
                    try input.close()
                }
                try out.synchronize()
                try out.close()
            } catch {
                try? out.close()
                try? FileManager.default.removeItem(at: staging)
                return nil
            }
        }
        let stagedSize = (try? FileManager.default.attributesOfItem(atPath: staging.path)[.size] as? NSNumber)?.int64Value ?? -1
        if item.totalBytes > 0 && stagedSize != item.totalBytes {
            try? FileManager.default.removeItem(at: staging)
            return nil
        }
        // Publish exclusively, picking a fresh name on collision.
        var dest = intended
        var n = 2
        let ext = (item.filename as NSString).pathExtension
        let base = (item.filename as NSString).deletingPathExtension
        while FileManager.default.fileExists(atPath: dest.path) {
            let candidate = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
            dest = destDir.appendingPathComponent(candidate)
            n += 1
        }
        do {
            try FileManager.default.moveItem(at: staging, to: dest)
            return dest
        } catch {
            try? FileManager.default.removeItem(at: staging)
            return nil
        }
    }

    // MARK: Speed / ETA / throttle / idle timer

    private func updateSpeeds() {
        let now = Date()
        var aggregate: Double = 0
        for i in items.indices {
            let id = items[i].id
            let bytes = items[i].effectiveDownloaded
            if items[i].status == .downloading, let prev = speedSamples[id] {
                let dt = now.timeIntervalSince(prev.time)
                if dt > 0.4 {
                    let rate = max(0, Double(bytes - prev.bytes) / dt)
                    items[i].speedBytesPerSec = items[i].speedBytesPerSec * 0.5 + rate * 0.5
                    if items[i].speedBytesPerSec < 1 { items[i].speedBytesPerSec = 0 }
                    speedSamples[id] = (bytes, now)
                    let remaining = items[i].totalBytes - bytes
                    items[i].etaSeconds = (remaining > 0 && items[i].speedBytesPerSec > 0)
                        ? Double(remaining) / items[i].speedBytesPerSec : -1
                }
            } else {
                speedSamples[id] = (bytes, now)
                if items[i].status != .downloading { items[i].speedBytesPerSec = 0; items[i].etaSeconds = -1 }
            }
            if items[i].status == .downloading { aggregate += max(0, items[i].speedBytesPerSec) }
        }
        totalSpeed = aggregate
        applyThrottle(aggregate: aggregate)
    }

    /// Global speed limit (the original has one too): when the aggregate
    /// speed runs over the limit, suspend the running tasks; lift
    /// the suspension when it falls back under. Coarse on/off pacing
    /// at the speed-tick cadence.
    private func applyThrottle(aggregate: Double) {
        let limit = AppSettings.speedLimit
        let activeIDs = items.filter { $0.status == .downloading && engineActive.contains($0.id) }.map(\.id)
        if limit <= 0 {
            for id in throttled { setSuspended(false, itemID: id) }
            throttled.removeAll()
            return
        }
        if aggregate > Double(limit) {
            for id in activeIDs where !throttled.contains(id) {
                setSuspended(true, itemID: id)
                throttled.insert(id)
            }
        } else if aggregate < Double(limit) * 0.85 {
            for id in throttled { setSuspended(false, itemID: id) }
            throttled.removeAll()
        }
    }

    private func setSuspended(_ suspended: Bool, itemID: UUID) {
        // Never resume something the user has since paused.
        if !suspended,
           let item = items.first(where: { $0.id == itemID }),
           item.status != .downloading { return }
        if let item = items.first(where: { $0.id == itemID }), item.isHLS {
            HLSKit.shared.setSuspended(suspended, itemID: itemID)
        } else {
            engine.setSuspended(suspended, itemID: itemID)
        }
    }

    private func updateIdleTimer() {
        let anyActive = items.contains { $0.status == .downloading }
        UIApplication.shared.isIdleTimerDisabled = anyActive && AppSettings.keepAwake
    }
}
