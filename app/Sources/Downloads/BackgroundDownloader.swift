import Foundation

enum DownloadEvent: Equatable, Sendable {
    /// `fraction` is nil when the size is unknown (a converted file).
    case progress(songID: String, fraction: Double?)
    /// The file is already in `DownloadStore.songsDirectory`.
    case finished(songID: String, fileName: String)
    case failed(songID: String)
}

/// Fetches song files. Replaced by a fake in tests.
@MainActor
protocol SongDownloader: AnyObject {
    var events: ((DownloadEvent) -> Void)? { get set }
    func start(songID: String, from url: URL, fileName: String)
    func cancel(songIDs: Set<String>)
    func cancelAll()
    /// Songs with a download going on, including ones started before the app was last closed.
    func activeSongIDs() async -> Set<String>
}

/// Downloads with a background URLSession, so they go on when the app is in the background or closed.
@MainActor
final class BackgroundDownloader: NSObject, SongDownloader {
    static let shared = BackgroundDownloader()
    static let sessionIdentifier = "com.codelion.musiquepourlafamille.downloads"

    var events: ((DownloadEvent) -> Void)?
    /// Given by the system when it wakes the app for finished downloads; called once they are handled.
    var backgroundCompletion: (() -> Void)?

    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        configuration.sessionSendsLaunchEvents = true
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    /// Reconnects to downloads from an earlier launch.
    func activate() {
        _ = session
    }

    func start(songID: String, from url: URL, fileName: String) {
        let task = session.downloadTask(with: url)
        task.taskDescription = TaskInfo(songID: songID, fileName: fileName).description
        task.resume()
    }

    func cancel(songIDs: Set<String>) {
        guard !songIDs.isEmpty else { return }
        session.getAllTasks { tasks in
            for task in tasks where TaskInfo(task.taskDescription).map({ songIDs.contains($0.songID) }) == true {
                task.cancel()
            }
        }
    }

    func cancelAll() {
        session.getAllTasks { tasks in tasks.forEach { $0.cancel() } }
    }

    func activeSongIDs() async -> Set<String> {
        let tasks = await session.allTasks
        return Set(tasks.filter { $0.state == .running || $0.state == .suspended }.compactMap { TaskInfo($0.taskDescription)?.songID })
    }

    private nonisolated func send(_ event: DownloadEvent) {
        Task { @MainActor in self.events?(event) }
    }
}

extension BackgroundDownloader: URLSessionDownloadDelegate {
    nonisolated func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        guard let info = TaskInfo(downloadTask.taskDescription) else { return }
        let fraction = totalBytesExpectedToWrite > 0 ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite) : nil
        send(.progress(songID: info.songID, fraction: fraction))
    }

    /// The temporary file is deleted when this returns, so it is moved here, off the main actor.
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let info = TaskInfo(downloadTask.taskDescription) else { return }
        let response = downloadTask.response as? HTTPURLResponse
        // The server answers errors (unknown song, wrong password) with a small JSON or XML body.
        let isAudio = response.map { (200..<300).contains($0.statusCode) } ?? false
            && !(response?.mimeType ?? "").contains("json") && !(response?.mimeType ?? "").contains("xml")
        guard isAudio else { return send(.failed(songID: info.songID)) }
        do {
            let directory = DownloadStore.songsDirectory()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let destination = directory.appending(path: info.fileName)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
            send(.finished(songID: info.songID, fileName: info.fileName))
        } catch {
            send(.failed(songID: info.songID))
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let info = TaskInfo(task.taskDescription) else { return }
        if (error as? URLError)?.code == .cancelled { return }
        send(.failed(songID: info.songID))
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            self.backgroundCompletion?()
            self.backgroundCompletion = nil
        }
    }
}

/// What a task downloads, kept in its `taskDescription` so it survives the app being closed.
private struct TaskInfo {
    let songID: String
    let fileName: String

    init(songID: String, fileName: String) {
        self.songID = songID
        self.fileName = fileName
    }

    init?(_ description: String?) {
        let parts = description?.split(separator: "\n").map(String.init) ?? []
        guard parts.count == 2 else { return nil }
        (songID, fileName) = (parts[0], parts[1])
    }

    var description: String { "\(songID)\n\(fileName)" }
}
