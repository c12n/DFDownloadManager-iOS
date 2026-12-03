import AVFoundation
import Foundation

// MARK: - HLS downloads

/// AB Download Manager has a separate HLS download job; this is its
/// iOS counterpart. AVFoundation's asset download session fetches
/// the stream (background-capable), and the finished asset is
/// exported to a plain MP4 for the manager to file away.
final class HLSKit: NSObject, AVAssetDownloadDelegate {
    static let shared = HLSKit()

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
        let config = URLSessionConfiguration.background(withIdentifier: "com.c12n.abdm.hls")
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        return AVAssetDownloadURLSession(configuration: config,
                                         assetDownloadDelegate: self,
                                         delegateQueue: queue)
    }()

    func start(itemID: UUID, url: URL, headers: [String: String], title: String) {
        let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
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
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
            onFailure?(itemID, "The stream downloaded but couldn't be converted to MP4.")
            return
        }
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("abdm-hls-\(itemID.uuidString).mp4")
        try? FileManager.default.removeItem(at: output)
        export.outputURL = output
        export.outputFileType = .mp4
        export.exportAsynchronously { [weak self] in
            switch export.status {
            case .completed:
                self?.onComplete?(itemID, output)
            default:
                self?.onFailure?(itemID, export.error?.localizedDescription
                    ?? "The stream downloaded but couldn't be converted to MP4.")
            }
        }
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
