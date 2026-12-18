import Combine
import CryptoKit
import Foundation

struct E5File: Sendable {
    static let revision = "761b726dd34fb83930e26aab4e9ac3899aa1fa78"
    static let tokenizer = E5File(
        path: "sentencepiece.bpe.model", size: 5_069_051,
        sha256: "cfc8146abe2a0488e9e2a0c56de7952f7c11ab059eca145a0a727afce0db2865")
    static let weights = E5File(
        path: "onnx/model_int8.onnx", size: 118_054_593,
        sha256: "4d24e2bc01a447951524466ef533e52944bf48509e6552810bcee1a2711cb02c")
    static let files = [tokenizer, weights]

    let path: String
    let size: Int64
    let sha256: String

    private var filename: String { (path as NSString).lastPathComponent }

    var source: URL {
        let tag = "e5-small-int8-\(Self.revision.prefix(12))"
        return URL(string: "https://github.com/alkalim/Knopo/releases/download/\(tag)/\(filename)")!
    }

    var fallback: URL {
        URL(string: "https://huggingface.co/Xenova/multilingual-e5-small/resolve/\(Self.revision)/\(path)")!
    }

    func matches(_ url: URL?) -> Bool {
        url == source || url == fallback
    }

    func destination(in directory: URL) -> URL {
        directory.appendingPathComponent(filename)
    }

    private func hasExpectedSize(at url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == Int(size)
    }

    private func verifiedData(at url: URL) throws -> Data {
        guard hasExpectedSize(at: url) else {
            throw URLError(.cannotDecodeContentData)
        }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == sha256 else { throw URLError(.cannotDecodeContentData) }
        return data
    }

    func installed(in directory: URL) -> Bool {
        (try? verifiedData(at: destination(in: directory))) != nil
    }

    func install(from temporary: URL, response: URLResponse?, in directory: URL) throws {
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        let data = try verifiedData(at: temporary)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: destination(in: directory), options: .atomic)
    }
}

/// One transfer for all windows. Only the delegate queue touches the session
/// and its tasks. File verification also runs there, away from the editor.
final class E5Download: NSObject, ObservableObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private static let modelDirectory = URL.applicationSupportDirectory
        .appending(path: "Knopo/Models/multilingual-e5-small/\(E5File.revision)")
    static let shared = E5Download(directory: modelDirectory)
    private static let cancelledKey = "e5DownloadCancelled"

    let encoder: E5Encoder

    enum State: Equatable {
        case checking, missing, downloading(Double), installed, failed
    }

    @MainActor @Published private(set) var state = State.checking
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
        return queue
    }()
    private let directory: URL
    private let files: [E5File]
    private let defaults: UserDefaults
    private let configuration: URLSessionConfiguration
    private lazy var session = URLSession(
        configuration: configuration, delegate: self, delegateQueue: queue)
    private var active: URLSessionDownloadTask?
    private var remaining: [E5File] = []
    private var lastPercent = -1
    private var restoring = false

    init(directory: URL, files: [E5File] = E5File.files,
         configuration: URLSessionConfiguration? = nil, defaults: UserDefaults = .standard) {
        self.encoder = E5Encoder(directory: directory)
        self.directory = directory
        self.files = files
        self.defaults = defaults
        if let configuration {
            self.configuration = configuration
        } else if let id = Bundle.main.bundleIdentifier {
            self.configuration = .background(withIdentifier: id + ".e5." + E5File.revision)
        } else {
            // A bare SwiftPM executable has no bundle ID for background sessions.
            self.configuration = .ephemeral
        }
        super.init()
        queue.addOperation { self.restore() }
    }

    private func publish(_ value: State) {
        DispatchQueue.main.async { self.state = value }
    }

    private func restore() {
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.allowsConstrainedNetworkAccess = false
        remaining = files.filter { !$0.installed(in: directory) }
        guard !remaining.isEmpty, !defaults.bool(forKey: Self.cancelledKey) else {
            publish(remaining.isEmpty ? .installed : .missing)
            return
        }
        restoring = true
        session.getAllTasks { tasks in
            guard self.restoring else { return }
            for case let task as URLSessionDownloadTask in tasks {
                guard let next = self.remaining.first, next.matches(task.originalRequest?.url),
                      self.active == nil, task.state != .canceling else {
                    task.cancel()
                    continue
                }
                self.active = task
                self.progress(task.countOfBytesReceived)
                task.resume()
            }
            if self.active == nil {
                self.restoring = false
                self.startNext()
            }
        }
    }

    func start() {
        queue.addOperation {
            self.defaults.removeObject(forKey: Self.cancelledKey)
            self.startNext()
        }
    }

    private func startNext(useFallback: Bool = false) {
        guard active == nil, !restoring else { return }
        guard let file = remaining.first else {
            publish(.installed)
            return
        }
        let task = session.downloadTask(with: useFallback ? file.fallback : file.source)
        active = task
        lastPercent = -1
        progress(0)
        task.resume()
    }

    func cancel() {
        queue.addOperation {
            guard let task = self.active else { return }
            self.defaults.set(true, forKey: Self.cancelledKey)
            self.active = nil
            self.restoring = false
            task.cancel()
            self.publish(.missing)
        }
    }

    private func progress(_ bytes: Int64) {
        let total = files.reduce(0) { $0 + $1.size }
        let pending = remaining.reduce(0) { $0 + $1.size }
        let percent = min(99, Int((total - pending + bytes) * 100 / total))
        if lastPercent != percent {
            lastPercent = percent
            publish(.downloading(Double(percent) / 100))
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        if downloadTask === active { progress(totalBytesWritten) }
    }

    // macOS may deliver a result before getAllTasks returns.
    private func accepts(_ task: URLSessionTask) -> Bool {
        if let active { return task === active }
        return restoring && remaining.first?.matches(task.originalRequest?.url) == true
    }

    private func transferFailed(_ task: URLSessionTask) {
        active = nil
        let wasRestored = restoring
        restoring = false
        if task.originalRequest?.url == remaining.first?.source {
            startNext(useFallback: true)
        } else if wasRestored {
            // A fallback left over from a previous launch gets a fresh attempt.
            startNext()
        } else {
            publish(.failed)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard accepts(downloadTask), let file = remaining.first else { return }
        do {
            try file.install(from: location, response: downloadTask.response, in: directory)
            restoring = false
            active = nil
            remaining.removeFirst()
            startNext()
        } catch is URLError {
            transferFailed(downloadTask)
        } catch {
            // A second host cannot fix a local file system error.
            active = nil
            restoring = false
            publish(.failed)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        if accepts(task) { transferFailed(task) }
    }
}
