import AVFoundation
import Foundation
import UIKit

// MARK: - HLS downloads

/// AB Download Manager has a separate HLS download job; this is its
/// iOS counterpart. AVFoundation's asset download session fetches
/// the stream (background-capable), and the finished asset is
/// exported to a plain MP4 for the manager to file away.
final class HLSKit: NSObject, AVAssetDownloadDelegate {
    static let shared = HLSKit()
    static let sessionIdentifier = "com.c12n.dfdm.hls"
    var backgroundCompletionHandler: (() -> Void)?
    private var exports: [String: AVAssetExportSession] = [:]

    var onProgress: ((UUID, Double) -> Void)?
    var onComplete: ((UUID, URL) -> Void)?
    var onFailure: ((UUID, String) -> Void)?

    private var tasks: [String: AVAssetDownloadTask] = [:]
    private let tasksLock = NSLock()

    private func setTask(_ task: AVAssetDownloadTask?, for id: String) {
        tasksLock.lock(); defer { tasksLock.unlock() }
        tasks[id] = task
    }
    private func task(for id: String) -> AVAssetDownloadTask? {
        tasksLock.lock(); defer { tasksLock.unlock() }
        return tasks[id]
    }

    private lazy var session: AVAssetDownloadURLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        return AVAssetDownloadURLSession(configuration: config,
                                         assetDownloadDelegate: self,
                                         delegateQueue: queue)
    }()

    /// On relaunch, cancel asset tasks left from a previous run so
    /// resuming cannot download the same stream twice.
    func reconcileOrphans() {
        session.getAllTasks { [weak self] tasks in
            for task in tasks { task.cancel() }
            self?.tasksLock.lock(); self?.tasks.removeAll(); self?.tasksLock.unlock()
        }
    }

    func start(itemID: UUID, url: URL, headers: [String: String], title: String,
               wifiOnly: Bool = false) {
        // Public API only: cookies scoped to their domain, user
        // agent, cellular policy. Arbitrary headers (Authorization)
        // cannot be delivered safely by AVFoundation.
        var options: [String: Any] = [:]
        if let ua = headers.first(where: { $0.key.lowercased() == "user-agent" })?.value {
            options[AVURLAssetHTTPUserAgentKey] = ua
        }
        if let cookie = headers.first(where: { $0.key.lowercased() == "cookie" })?.value,
           let host = url.host {
            let cookies = cookie.split(separator: ";").compactMap { pair -> HTTPCookie? in
                let parts = pair.split(separator: "=", maxSplits: 1)
                guard parts.count == 2 else { return nil }
                return HTTPCookie(properties: [
                    .domain: host, .path: "/",
                    .name: parts[0].trimmingCharacters(in: .whitespaces),
                    .value: parts[1].trimmingCharacters(in: .whitespaces),
                    .secure: url.scheme?.lowercased() == "https" ? "TRUE" : "FALSE",
                ])
            }
            if !cookies.isEmpty { options[AVURLAssetHTTPCookiesKey] = cookies }
        }
        if wifiOnly { options[AVURLAssetAllowsCellularAccessKey] = false }
        let asset = AVURLAsset(url: url, options: options)
        guard let task = session.makeAssetDownloadTask(
            asset: asset, assetTitle: title, assetArtworkData: nil, options: nil) else {
            onFailure?(itemID, "This stream can't be downloaded on this device.")
            return
        }
        task.taskDescription = itemID.uuidString
        setTask(task, for: itemID.uuidString)
        task.resume()
    }

    func suspend(itemID: UUID) { task(for: itemID.uuidString)?.suspend() }
    func resume(itemID: UUID) { task(for: itemID.uuidString)?.resume() }
    func setSuspended(_ suspended: Bool, itemID: UUID) {
        if suspended { suspend(itemID: itemID) } else { resume(itemID: itemID) }
    }
    func cancel(itemID: UUID) {
        task(for: itemID.uuidString)?.cancel()
        setTask(nil, for: itemID.uuidString)
        tasksLock.lock()
        let export = exports.removeValue(forKey: itemID.uuidString)
        tasksLock.unlock()
        export?.cancelExport()
    }
    func hasTask(itemID: UUID) -> Bool { task(for: itemID.uuidString) != nil }

    // MARK: AVAssetDownloadDelegate

    func urlSession(_ session: URLSession,
                    assetDownloadTask: AVAssetDownloadTask,
                    didLoad timeRange: CMTimeRange,
                    totalTimeRangesLoaded loadedTimeRanges: [NSValue],
                    timeRangeExpectedToLoad: CMTimeRange) {
        guard let idString = assetDownloadTask.taskDescription,
              let itemID = UUID(uuidString: idString) else { return }
        let loaded = loadedTimeRanges.reduce(0.0) { $0 + CMTimeGetSeconds($1.timeRangeValue.duration) }
        let total = CMTimeGetSeconds(timeRangeExpectedToLoad.duration)
        if total > 0 { onProgress?(itemID, min(loaded / total, 1)) }
    }

    func urlSession(_ session: URLSession,
                    assetDownloadTask: AVAssetDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let idString = assetDownloadTask.taskDescription,
              let itemID = UUID(uuidString: idString) else { return }
        setTask(nil, for: idString)
        let asset = AVURLAsset(url: location)
        // Passthrough when possible: no re-encode, no quality loss.
        let preset = AVAssetExportSession.exportPresets(compatibleWith: asset)
            .contains(AVAssetExportPresetPassthrough)
            ? AVAssetExportPresetPassthrough : AVAssetExportPresetHighestQuality
        guard let export = AVAssetExportSession(asset: asset, presetName: preset),
              export.supportedFileTypes.contains(.mp4) else {
            try? FileManager.default.removeItem(at: location)
            onFailure?(itemID, "The stream downloaded but couldn't be converted to MP4.")
            return
        }
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("dfdm-hls-\(itemID.uuidString).mp4")
        try? FileManager.default.removeItem(at: output)
        export.outputURL = output
        export.outputFileType = .mp4
        tasksLock.lock(); exports[idString] = export; tasksLock.unlock()
        var bgTask = UIBackgroundTaskIdentifier.invalid
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "dfdm-hls-export") {
            export.cancelExport()
        }
        export.exportAsynchronously { [weak self] in
            // The offline .movpkg is deleted either way; it used to
            // leak a second hidden copy of every HLS download.
            try? FileManager.default.removeItem(at: location)
            self?.tasksLock.lock()
            self?.exports.removeValue(forKey: idString)
            self?.tasksLock.unlock()
            if bgTask != .invalid { UIApplication.shared.endBackgroundTask(bgTask) }
            switch export.status {
            case .completed:
                self?.onComplete?(itemID, output)
            case .cancelled:
                try? FileManager.default.removeItem(at: output)
            default:
                try? FileManager.default.removeItem(at: output)
                self?.onFailure?(itemID, export.error?.localizedDescription
                    ?? "The stream downloaded but couldn't be converted to MP4.")
            }
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let handler = backgroundCompletionHandler
        backgroundCompletionHandler = nil
        if let handler { DispatchQueue.main.async { handler() } }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error,
              let idString = task.taskDescription,
              let itemID = UUID(uuidString: idString) else { return }
        setTask(nil, for: idString)
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        onFailure?(itemID, error.localizedDescription)
    }
}
