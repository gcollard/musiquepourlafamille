import Foundation
import Observation

enum DownloadState: Equatable {
    case none
    case waiting
    /// nil when the size is unknown.
    case downloading(Double?)
    case done
    case failed
}

/// Downloaded songs, albums and playlists: what to fetch, where the files are, and what can play offline.
@MainActor
@Observable
final class DownloadStore {
    let client: SubsonicClient

    private(set) var index: DownloadIndex {
        didSet { if index != oldValue { save() } }
    }
    private(set) var progress: [String: Double?] = [:]
    private(set) var failed: Set<String> = []
    /// A download that could not start, shown in an alert.
    var errorMessage: String?

    @ObservationIgnored private let downloader: any SongDownloader
    @ObservationIgnored private let directory: URL
    @ObservationIgnored private var isSyncing = false

    /// Under Application Support, which is kept until the app is deleted, and left out of iCloud backups.
    nonisolated static func defaultDirectory() -> URL {
        URL.applicationSupportDirectory.appending(path: "Downloads")
    }

    nonisolated static func songsDirectory(in directory: URL = defaultDirectory()) -> URL {
        directory.appending(path: "songs")
    }

    nonisolated static func coversDirectory(in directory: URL = defaultDirectory()) -> URL {
        directory.appending(path: "covers")
    }

    private var songsDirectory: URL { Self.songsDirectory(in: directory) }
    private var indexURL: URL { directory.appending(path: "index.json") }

    init(client: SubsonicClient, directory: URL = DownloadStore.defaultDirectory(), downloader: any SongDownloader = BackgroundDownloader.shared) {
        self.client = client
        self.directory = directory
        self.downloader = downloader
        let saved = (try? Data(contentsOf: directory.appending(path: "index.json")))
            .flatMap { try? JSONDecoder().decode(DownloadIndex.self, from: $0) }
        index = saved ?? DownloadIndex()
        prepareDirectory()
        adoptFilesOnDisk()
        save()
        downloader.events = { [weak self] in self?.handle($0) }
        Task { await startMissing() }
    }

    // MARK: - Reading

    func state(of songID: String) -> DownloadState {
        if index.isDownloaded(songID) { return .done }
        guard index.wanted.contains(songID) else { return .none }
        if failed.contains(songID) { return .failed }
        if let fraction = progress[songID] { return .downloading(fraction) }
        return .waiting
    }

    func collection(_ kind: DownloadedCollection.Kind, _ itemID: String) -> DownloadedCollection? {
        index.collection(kind, itemID)
    }

    /// Songs of the collection already on the phone, and the total.
    func progress(of collection: DownloadedCollection) -> (done: Int, total: Int) {
        (collection.songIDs.filter(index.isDownloaded).count, collection.songIDs.count)
    }

    var pendingCount: Int { index.missing.count - failedCount }
    var failedCount: Int { index.missing.filter(failed.contains).count }

    func localURL(for songID: String) -> URL? {
        guard let name = index.files[songID] else { return nil }
        return songsDirectory.appending(path: name)
    }

    func isSingle(_ songID: String) -> Bool { index.singles.contains(songID) }

    /// Downloaded songs and albums matching the text, for searching with no connection.
    func offlineSearch(_ text: String) -> SearchResult {
        let songs = index.wanted.filter(index.isDownloaded).compactMap { index.songs[$0] }
        let albums = index.collections.filter { $0.kind == .album }.compactMap { offlineAlbum(id: $0.itemID) }
        return SearchModel.offlineResults(text, songs: songs, albums: albums)
    }

    /// The album as saved, for when the server cannot be reached.
    func offlineAlbum(id: String) -> Album? {
        guard let saved = index.collection(.album, id) else { return nil }
        return Album(
            id: id, name: saved.name, artist: saved.artist, coverArt: saved.coverArt, year: saved.year,
            songCount: saved.songIDs.count, song: index.songs(in: saved)
        )
    }

    func offlinePlaylist(id: String) -> Playlist? {
        guard let saved = index.collection(.playlist, id) else { return nil }
        let songs = index.songs(in: saved)
        return Playlist(
            id: id, name: saved.name, owner: saved.artist, songCount: songs.count,
            duration: songs.compactMap(\.duration).reduce(0, +), coverArt: saved.coverArt,
            readonly: !saved.isEditable, entry: songs
        )
    }

    /// Bytes taken by downloaded songs and covers.
    func storageUsed() -> Int64 {
        let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.totalFileAllocatedSizeKey])
        var total: Int64 = 0
        while let url = files?.nextObject() as? URL {
            total += Int64((try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
        }
        return total
    }

    // MARK: - Downloading

    func download(_ song: Song) {
        index.add(single: song)
        failed.remove(song.id)
        saveCover(song.coverArt)
        Task { await startMissing() }
    }

    func download(album: Album) async {
        do {
            let full = album.song == nil ? try await client.album(id: album.id) : album
            add(DownloadedCollection(
                kind: .album, itemID: full.id, name: full.name, artist: full.artist, coverArt: full.coverArt,
                year: full.year, isEditable: false, songIDs: (full.song ?? []).map(\.id)
            ), songs: full.song ?? [])
        } catch {
            report(error)
        }
    }

    func download(playlist: Playlist) async {
        do {
            let full = playlist.entry == nil ? try await client.playlist(id: playlist.id) : playlist
            add(Self.collection(for: full), songs: full.entry ?? [])
        } catch {
            report(error)
        }
    }

    func removeCollection(id: DownloadedCollection.ID) {
        let songIDs = index.collections.first { $0.id == id }?.songIDs ?? []
        delete(index.removeCollection(id: id))
        stopUnwanted(Set(songIDs))
    }

    func removeSingle(_ songID: String) {
        delete(index.removeSingle(songID))
        stopUnwanted([songID])
    }

    func removeAll() {
        downloader.cancelAll()
        _ = index.removeAll()
        progress = [:]
        failed = []
        try? FileManager.default.removeItem(at: directory)
        prepareDirectory()
    }

    /// Picks up changes made on the server (songs added to a playlist), and retries failed downloads.
    func sync() async {
        guard !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }
        for saved in index.collections {
            switch saved.kind {
            case .album:
                guard let album = try? await client.album(id: saved.itemID) else { continue }
                add(DownloadedCollection(
                    kind: .album, itemID: album.id, name: album.name, artist: album.artist, coverArt: album.coverArt,
                    year: album.year, isEditable: false, songIDs: (album.song ?? []).map(\.id)
                ), songs: album.song ?? [], startNow: false)
            case .playlist:
                guard let playlist = try? await client.playlist(id: saved.itemID) else { continue }
                add(Self.collection(for: playlist), songs: playlist.entry ?? [], startNow: false)
            }
        }
        failed = []
        await startMissing()
    }

    private static func collection(for playlist: Playlist) -> DownloadedCollection {
        DownloadedCollection(
            kind: .playlist, itemID: playlist.id, name: playlist.name, artist: playlist.owner, coverArt: playlist.coverArt,
            year: nil, isEditable: playlist.isEditable, songIDs: (playlist.entry ?? []).map(\.id)
        )
    }

    private func add(_ collection: DownloadedCollection, songs: [Song], startNow: Bool = true) {
        let before = Set(index.collection(collection.kind, collection.itemID)?.songIDs ?? [])
        delete(index.add(collection, songs: songs))
        stopUnwanted(before.subtracting(collection.songIDs))
        saveCover(collection.coverArt)
        if startNow { Task { await startMissing() } }
    }

    /// Starts every missing song that is not already downloading.
    private func startMissing() async {
        let active = await downloader.activeSongIDs()
        for songID in index.missing where progress[songID] == nil && !failed.contains(songID) {
            guard let song = index.songs[songID] else { continue }
            progress[songID] = .some(nil)
            guard !active.contains(songID) else { continue }
            let (url, fileExtension) = client.downloadURL(for: song)
            downloader.start(songID: songID, from: url, fileName: Self.fileName(songID: songID, fileExtension: fileExtension))
        }
    }

    private func handle(_ event: DownloadEvent) {
        switch event {
        case let .progress(songID, fraction):
            guard index.wanted.contains(songID), !index.isDownloaded(songID) else { return }
            progress[songID] = .some(fraction)
        case let .finished(songID, fileName):
            progress[songID] = nil
            if !index.fileFinished(songID: songID, fileName: fileName) {
                delete([fileName])
            }
        case let .failed(songID):
            progress[songID] = nil
            if index.wanted.contains(songID) { failed.insert(songID) }
        }
    }

    /// Cancels downloads of songs that were removed and are not wanted elsewhere.
    private func stopUnwanted(_ songIDs: Set<String>) {
        let unwanted = songIDs.subtracting(index.wanted)
        for id in unwanted { progress[id] = nil; failed.remove(id) }
        downloader.cancel(songIDs: unwanted)
    }

    private func report(_ error: Error) {
        guard !(error is CancellationError) else { return }
        errorMessage = error.localizedDescription
    }

    // MARK: - Files

    nonisolated static func fileName(songID: String, fileExtension: String) -> String {
        let safe = songID.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return "\(safe).\(fileExtension)"
    }

    private func save() {
        try? JSONEncoder().encode(index).write(to: indexURL, options: .atomic)
    }

    private func delete(_ fileNames: [String]) {
        for name in fileNames { try? FileManager.default.removeItem(at: songsDirectory.appending(path: name)) }
    }

    private func prepareDirectory() {
        for folder in [songsDirectory, Self.coversDirectory(in: directory)] {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        var root = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? root.setResourceValues(values)
    }

    /// Files that finished while the app was closed are on disk but not in the index yet; files of
    /// removed songs are deleted.
    private func adoptFilesOnDisk() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: songsDirectory.path)) ?? []
        let known = Set(index.files.values)
        // File name without its extension → song id.
        let wanted = Dictionary(index.wanted.map { (String(Self.fileName(songID: $0, fileExtension: "").dropLast()), $0) }) { first, _ in first }
        var unwanted: [String] = []
        for name in names where !known.contains(name) {
            let stem = (name as NSString).deletingPathExtension
            if let songID = wanted[stem], index.fileFinished(songID: songID, fileName: name) { continue }
            unwanted.append(name)
        }
        delete(unwanted)
    }

    /// Keeps the cover so lists look right offline. Small, so a plain request is enough.
    private func saveCover(_ id: String?) {
        guard let id else { return }
        let file = OfflineCovers.fileURL(id: id, in: directory)
        guard !FileManager.default.fileExists(atPath: file.path) else { return }
        let url = client.coverArtURL(id: id, size: 600)
        Task {
            guard let (data, response) = try? await URLSession.shared.data(from: url),
                  (response as? HTTPURLResponse)?.mimeType?.hasPrefix("image") == true
            else { return }
            try? data.write(to: file, options: .atomic)
        }
    }
}

/// Covers saved with downloads, read by `CoverArtView` before asking the server.
enum OfflineCovers {
    nonisolated static func fileURL(id: String, in directory: URL = DownloadStore.defaultDirectory()) -> URL {
        DownloadStore.coversDirectory(in: directory).appending(path: DownloadStore.fileName(songID: id, fileExtension: "img"))
    }
}
