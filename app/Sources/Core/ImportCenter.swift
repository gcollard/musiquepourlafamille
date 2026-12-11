import Foundation
import Observation
import UIKit

/// Adds YouTube Music songs to the family library from the phone: finds the audio on YouTube,
/// downloads it, then hands the file to a background upload so it reaches the server even if the
/// phone is locked or the app is closed. Lives as long as the login, not the search screen.
@MainActor
@Observable
final class ImportCenter {
    enum State: Equatable {
        /// Finding the audio on YouTube and downloading it.
        case preparing
        /// Sending the file to the server.
        case uploading
        /// On the server; the library song once the scan has found it.
        case done(Song?)
        case failed(String)

        var isUnderWay: Bool {
            switch self {
            case .preparing, .uploading: true
            case .done, .failed: false
            }
        }
    }

    /// A downloaded song waiting for its upload to finish. Saved, so it survives the app being closed.
    struct Pending: Codable, Equatable, Sendable {
        let song: YouTubeSong
        let fileName: String
    }

    struct Services {
        var resolve: @Sendable (String) async throws -> YouTubeStream = { try await YouTubeStreamResolver.shared.resolve(videoID: $0) }
        var download: @Sendable (YouTubeStream) async throws -> URL = { try await $0.download() }
        /// The library song the server made from the upload, once Navidrome has scanned it.
        var findInLibrary: @Sendable (YouTubeSong) async -> Song? = { _ in nil }
        /// Asks iOS for time to finish when the app goes to the background; returns the call that ends it.
        var keepRunning: @MainActor (String) -> () -> Void = ImportCenter.backgroundTask
        /// Between looks for the imported song while the server scans.
        var scanWait: Duration = .seconds(2)
    }

    private(set) var states: [String: State] = [:]
    /// Library songs added from YouTube Music lately, newest first.
    private(set) var recentSongs: [Song] = []
    /// Goes up each time an imported song shows up in the library, so screens can reload.
    private(set) var revision = 0
    /// Called when an imported song is in the library, to swap the preview for it in the queue.
    var onImported: ((YouTubeSong, Song) -> Void)?

    private let importer: ImporterClient
    private let uploader: ImportUploading
    private let services: Services
    private let directory: URL
    private let streams: YouTubeStreamCache
    private var pending: [Pending] = []
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]

    static let maxRecentSongs = 20

    init(
        importer: ImporterClient,
        uploader: ImportUploading = BackgroundUploader.shared,
        services: Services = Services(),
        directory: URL = ImportCenter.defaultDirectory(),
        streams: YouTubeStreamCache = .shared
    ) {
        self.importer = importer
        self.uploader = uploader
        self.services = services
        self.directory = directory
        self.streams = streams
        pending = Self.load([Pending].self, from: directory.appending(path: "pending.json")) ?? []
        recentSongs = Self.load([Song].self, from: directory.appending(path: "recent.json")) ?? []
        uploader.completion = { [weak self] videoID, result in self?.uploadFinished(videoID, result) }
    }

    nonisolated static func defaultDirectory() -> URL {
        URL.applicationSupportDirectory.appending(path: "Imports", directoryHint: .isDirectory)
    }

    func state(of song: YouTubeSong) -> State? { states[song.videoId] }

    // MARK: - Playing before the import ends

    /// The Song the player can play right away: its YouTube stream is found first.
    func previewSong(for song: YouTubeSong) async throws -> Song {
        let preview = ImporterClient.previewSong(song)
        _ = try await stream(for: song)
        return preview
    }

    private func stream(for song: YouTubeSong) async throws -> YouTubeStream {
        let id = ImporterClient.previewSong(song).id
        if let cached = streams.stream(forSongID: id) { return cached }
        do {
            let fresh = try await services.resolve(song.videoId)
            streams.store(fresh, forSongID: id)
            return fresh
        } catch {
            if !(error is CancellationError) { states[song.videoId] = .failed(error.localizedDescription) }
            throw error
        }
    }

    // MARK: - Importing

    /// Downloads the song on the phone and sends it to the server. Nothing happens when it is
    /// already under way or done; after a failed upload the file already downloaded is sent again.
    func importSong(_ song: YouTubeSong) {
        let id = song.videoId
        switch states[id] {
        case .preparing, .uploading, .done: return
        case .failed, nil: break
        }
        if let entry = pending.first(where: { $0.song.videoId == id }), FileManager.default.fileExists(atPath: file(entry).path) {
            return upload(entry)
        }
        states[id] = .preparing
        tasks[id] = Task {
            let end = services.keepRunning("Import de \(song.title)")
            defer {
                end()
                tasks[id] = nil
            }
            do {
                let stream = try await stream(for: song)
                let downloaded = try await services.download(stream)
                let entry = Pending(song: song, fileName: "\(id)-\(UUID().uuidString.prefix(8)).m4a")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: downloaded, to: file(entry))
                forgetPending(id)
                pending.append(entry)
                savePending()
                upload(entry)
            } catch is CancellationError {
                states[id] = nil
            } catch {
                states[id] = .failed(error.localizedDescription)
            }
        }
    }

    private func upload(_ entry: Pending) {
        states[entry.song.videoId] = .uploading
        uploader.start(importer.uploadRequest(for: entry.song), file: file(entry), videoID: entry.song.videoId)
    }

    private func uploadFinished(_ videoID: String, _ result: Result<(Data, URLResponse), Error>) {
        guard let entry = pending.first(where: { $0.song.videoId == videoID }) else { return }
        do {
            let (data, response) = try result.get()
            try importer.checkUpload(data, response)
        } catch {
            // The file is kept: trying again only sends it.
            let message = (error as? ImporterError)?.errorDescription ?? ImporterError.unreachable.errorDescription!
            states[videoID] = .failed(message)
            return
        }
        forgetPending(videoID)
        savePending()
        states[videoID] = .done(nil)
        Task { await locate(entry.song) }
    }

    /// Waits for Navidrome to scan the new file, then remembers the library song.
    private func locate(_ song: YouTubeSong) async {
        for attempt in 0..<8 {
            if attempt > 0 { try? await Task.sleep(for: services.scanWait) }
            guard let found = await services.findInLibrary(song) else { continue }
            guard states[song.videoId] == .done(nil) else { return }
            states[song.videoId] = .done(found)
            recentSongs.removeAll { $0.id == found.id }
            recentSongs.insert(found, at: 0)
            recentSongs = Array(recentSongs.prefix(Self.maxRecentSongs))
            save(recentSongs, to: "recent.json")
            revision += 1
            onImported?(song, found)
            return
        }
    }

    /// Picks up uploads from an earlier launch that had not finished.
    func resume() async {
        let active = await uploader.activeVideoIDs()
        for entry in pending where states[entry.song.videoId] == nil {
            guard FileManager.default.fileExists(atPath: file(entry).path) else {
                forgetPending(entry.song.videoId)
                continue
            }
            if active.contains(entry.song.videoId) {
                states[entry.song.videoId] = .uploading
            } else {
                upload(entry)
            }
        }
        savePending()
    }

    /// Songs deleted from the server can be imported again.
    func forget(librarySongIDs ids: [String]) {
        let ids = Set(ids)
        states = states.filter { _, state in
            if case .done(let song?) = state { return !ids.contains(song.id) }
            return true
        }
        recentSongs.removeAll { ids.contains($0.id) }
        save(recentSongs, to: "recent.json")
    }

    /// On logout: imports belong to the account.
    func removeAll() {
        tasks.values.forEach { $0.cancel() }
        tasks = [:]
        uploader.cancelAll()
        try? FileManager.default.removeItem(at: directory)
        pending = []
        recentSongs = []
        states = [:]
    }

    // MARK: - Files

    private func file(_ entry: Pending) -> URL { directory.appending(path: entry.fileName) }

    private func forgetPending(_ videoID: String) {
        for entry in pending where entry.song.videoId == videoID {
            try? FileManager.default.removeItem(at: file(entry))
        }
        pending.removeAll { $0.song.videoId == videoID }
    }

    private func savePending() { save(pending, to: "pending.json") }

    private func save(_ value: some Encodable, to name: String) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var root = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? root.setResourceValues(values)
        try? JSONEncoder().encode(value).write(to: directory.appending(path: name), options: .atomic)
    }

    private static func load<Value: Decodable>(_ type: Value.Type, from url: URL) -> Value? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    static func backgroundTask(named name: String) -> () -> Void {
        var identifier = UIBackgroundTaskIdentifier.invalid
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) {
            UIApplication.shared.endBackgroundTask(identifier)
            identifier = .invalid
        }
        return {
            guard identifier != .invalid else { return }
            UIApplication.shared.endBackgroundTask(identifier)
            identifier = .invalid
        }
    }
}

// MARK: - Background uploads

/// Sends files to the server. Replaced by a fake in tests.
@MainActor
protocol ImportUploading: AnyObject {
    /// The video id and the server's answer, or the error.
    var completion: ((String, Result<(Data, URLResponse), Error>) -> Void)? { get set }
    func start(_ request: URLRequest, file: URL, videoID: String)
    /// Uploads going on, including ones started before the app was last closed.
    func activeVideoIDs() async -> Set<String>
    func cancelAll()
}

/// Uploads with a background URLSession, so they finish when the phone is locked or the app is closed.
@MainActor
final class BackgroundUploader: NSObject, ImportUploading {
    static let shared = BackgroundUploader()
    static let sessionIdentifier = "com.codelion.musiquepourlafamille.imports"

    var completion: ((String, Result<(Data, URLResponse), Error>) -> Void)? {
        didSet { deliverWaiting() }
    }
    /// Given by the system when it wakes the app for finished uploads; called once they are handled.
    var backgroundCompletion: (() -> Void)?

    /// Answers that came before anyone listened (the app relaunched in the background).
    private var waiting: [(String, Result<(Data, URLResponse), Error>)] = []
    private nonisolated let bodies = ResponseBodies()

    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    func activate() { _ = session }

    func start(_ request: URLRequest, file: URL, videoID: String) {
        let task = session.uploadTask(with: request, fromFile: file)
        task.taskDescription = videoID
        task.resume()
    }

    func activeVideoIDs() async -> Set<String> {
        let tasks = await session.allTasks
        return Set(tasks.filter { $0.state == .running || $0.state == .suspended }.compactMap(\.taskDescription))
    }

    func cancelAll() {
        session.getAllTasks { tasks in tasks.forEach { $0.cancel() } }
    }

    private func deliver(_ videoID: String, _ result: Result<(Data, URLResponse), Error>) {
        if let completion {
            completion(videoID, result)
        } else {
            waiting.append((videoID, result))
        }
    }

    private func deliverWaiting() {
        guard let completion, !waiting.isEmpty else { return }
        let answers = waiting
        waiting = []
        for (videoID, result) in answers { completion(videoID, result) }
    }
}

extension BackgroundUploader: URLSessionDataDelegate {
    nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        bodies.append(data, for: dataTask.taskIdentifier)
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let body = bodies.take(task.taskIdentifier)
        guard let videoID = task.taskDescription else { return }
        let result: Result<(Data, URLResponse), Error>
        if let error {
            result = .failure(error)
        } else if let response = task.response {
            result = .success((body, response))
        } else {
            result = .failure(URLError(.badServerResponse))
        }
        Task { @MainActor in self.deliver(videoID, result) }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            self.backgroundCompletion?()
            self.backgroundCompletion = nil
        }
    }
}

/// The server's answers, gathered piece by piece off the main thread.
private final class ResponseBodies: @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [Int: Data] = [:]

    func append(_ data: Data, for task: Int) {
        lock.withLock { bodies[task, default: Data()].append(data) }
    }

    func take(_ task: Int) -> Data {
        lock.withLock { bodies.removeValue(forKey: task) ?? Data() }
    }
}
