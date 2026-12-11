import Foundation
import Testing
@testable import MusiqueFamille

private func song(_ id: String) -> Song { Song(id: id, title: "Titre \(id)", suffix: "mp3", bitRate: 192) }

private func album(_ id: String, songs: [String]) -> DownloadedCollection {
    DownloadedCollection(kind: .album, itemID: id, name: "Album \(id)", artist: nil, coverArt: nil, year: nil, isEditable: false, songIDs: songs)
}

private func playlist(_ id: String, songs: [String]) -> DownloadedCollection {
    DownloadedCollection(kind: .playlist, itemID: id, name: "Playlist \(id)", artist: nil, coverArt: nil, year: nil, isEditable: true, songIDs: songs)
}

@Suite struct DownloadIndexTests {
    @Test func songsSharedByTwoCollectionsStayUntilBothAreRemoved() {
        var index = DownloadIndex()
        let addedAlbum = index.add(album("a", songs: ["1", "2"]), songs: [song("1"), song("2")])
        let addedPlaylist = index.add(playlist("p", songs: ["2", "3"]), songs: [song("2"), song("3")])
        #expect(addedAlbum.isEmpty && addedPlaylist.isEmpty)
        let finished1 = index.fileFinished(songID: "1", fileName: "1.mp3")
        let finished2 = index.fileFinished(songID: "2", fileName: "2.mp3")
        #expect(finished1 && finished2)

        let removedAlbum = index.removeCollection(id: "album:a")
        #expect(removedAlbum == ["1.mp3"])
        #expect(index.isDownloaded("2"))
        #expect(index.songs["1"] == nil)

        let removedPlaylist = index.removeCollection(id: "playlist:p")
        #expect(removedPlaylist == ["2.mp3"])
        #expect(index.wanted.isEmpty)
        #expect(index.songs.isEmpty)
    }

    @Test func missingSongsKeepTheirOrderWithoutDuplicates() {
        var index = DownloadIndex()
        _ = index.add(album("a", songs: ["1", "2"]), songs: [song("1"), song("2")])
        _ = index.add(playlist("p", songs: ["2", "3"]), songs: [song("2"), song("3")])
        index.add(single: song("1"))
        index.add(single: song("4"))
        _ = index.fileFinished(songID: "3", fileName: "3.mp3")
        // Newest collection first, then singles.
        #expect(index.missing == ["2", "1", "4"])
    }

    @Test func updatingAPlaylistDropsSongsNoLongerInIt() {
        var index = DownloadIndex()
        _ = index.add(playlist("p", songs: ["1", "2"]), songs: [song("1"), song("2")])
        _ = index.fileFinished(songID: "1", fileName: "1.mp3")
        let dropped = index.add(playlist("p", songs: ["2", "3"]), songs: [song("2"), song("3")])
        #expect(dropped == ["1.mp3"])
        #expect(index.collections.count == 1)
        #expect(index.missing == ["2", "3"])
    }

    @Test func aFileForARemovedSongIsRefused() {
        var index = DownloadIndex()
        index.add(single: song("1"))
        _ = index.removeSingle("1")
        let accepted = index.fileFinished(songID: "1", fileName: "1.mp3")
        #expect(!accepted)
        #expect(!index.isDownloaded("1"))
    }

    @Test func survivesBeingSavedAndLoaded() throws {
        var index = DownloadIndex()
        _ = index.add(album("a", songs: ["1"]), songs: [song("1")])
        index.add(single: song("2"))
        _ = index.fileFinished(songID: "1", fileName: "1.mp3")
        let copy = try JSONDecoder().decode(DownloadIndex.self, from: JSONEncoder().encode(index))
        #expect(copy == index)
    }
}

@MainActor
private final class FakeDownloader: SongDownloader {
    var events: ((DownloadEvent) -> Void)?
    var started: [(songID: String, url: URL, fileName: String)] = []
    var cancelled: Set<String> = []
    var active: Set<String> = []

    func start(songID: String, from url: URL, fileName: String) { started.append((songID, url, fileName)) }
    func cancel(songIDs: Set<String>) { cancelled.formUnion(songIDs) }
    func cancelAll() { cancelled.formUnion(started.map(\.songID)) }
    func activeSongIDs() async -> Set<String> { active }

    /// Writes the file where the real downloader would, then reports it.
    func finish(_ songID: String, in directory: URL) throws {
        let name = try #require(started.last { $0.songID == songID }).fileName
        try Data("audio".utf8).write(to: DownloadStore.songsDirectory(in: directory).appending(path: name))
        events?(.finished(songID: songID, fileName: name))
    }
}

/// Answers every request with `body`, or fails as if offline.
private final class Server: @unchecked Sendable {
    private let lock = NSLock()
    private var _body: String
    private var _offline = false

    init(_ body: String = #"{"subsonic-response":{"status":"ok"}}"#) { _body = body }

    var body: String {
        get { lock.withLock { _body } }
        set { lock.withLock { _body = newValue } }
    }

    var offline: Bool {
        get { lock.withLock { _offline } }
        set { lock.withLock { _offline = newValue } }
    }

    var client: SubsonicClient {
        SubsonicClient(credentials: Credentials(
            serverURL: URL(string: "https://musique.example.com")!, username: "famille", password: "sesame", salt: "c19b2d"
        )) { [self] url in
            if offline { throw URLError(.notConnectedToInternet) }
            if url.lastPathComponent == "getCoverArt" { throw URLError(.fileDoesNotExist) }
            return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }
}

private func playlistResponse(_ ids: [String]) -> String {
    let entries = ids.map { #"{"id":"\#($0)","title":"Titre \#($0)","suffix":"mp3"}"# }.joined(separator: ",")
    return #"{"subsonic-response":{"status":"ok","playlist":{"id":"p","name":"Route","readonly":false,"entry":[\#(entries)]}}}"#
}

/// Lets the store's background tasks run.
@MainActor
private func waitUntil(_ condition: () -> Bool) async {
    for _ in 0..<200 where !condition() { await Task.yield() }
}

@MainActor
@Suite struct DownloadStoreTests {
    let directory = URL.temporaryDirectory.appending(path: "downloads-\(UUID().uuidString)")
    fileprivate let downloader = FakeDownloader()
    fileprivate let server = Server()

    private func makeStore() -> DownloadStore {
        DownloadStore(client: server.client, directory: directory, downloader: downloader)
    }

    @Test func downloadsAnAlbumAndPlaysItFromTheFile() async throws {
        let store = makeStore()
        let full = Album(id: "a", name: "Été indien", artist: "Les Cousins", coverArt: nil, year: 2020, songCount: 2, song: [song("1"), song("2")])
        await store.download(album: full)
        await waitUntil { downloader.started.count == 2 }

        #expect(downloader.started.map(\.songID) == ["1", "2"])
        #expect(downloader.started[0].url.query()?.contains("format=raw") == true)
        #expect(store.state(of: "1") == .downloading(nil))
        #expect(store.progress(of: try #require(store.collection(.album, "a"))) == (0, 2))

        try downloader.finish("1", in: directory)
        #expect(store.state(of: "1") == .done)
        let file = try #require(store.localURL(for: "1"))
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(store.localURL(for: "2") == nil)
        #expect(store.pendingCount == 1)

        let offline = try #require(store.offlineAlbum(id: "a"))
        #expect(offline.name == "Été indien")
        #expect(offline.song?.map(\.id) == ["1", "2"])
    }

    @Test func removingAnAlbumDeletesFilesAndStopsDownloads() async throws {
        let store = makeStore()
        await store.download(album: Album(id: "a", name: "A", artist: nil, coverArt: nil, year: nil, songCount: 2, song: [song("1"), song("2")]))
        await waitUntil { downloader.started.count == 2 }
        try downloader.finish("1", in: directory)
        let file = try #require(store.localURL(for: "1"))

        store.removeCollection(id: "album:a")
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(downloader.cancelled == ["1", "2"])
        #expect(store.state(of: "2") == .none)
        #expect(store.collection(.album, "a") == nil)
    }

    @Test func aFailedDownloadIsRetriedAtTheNextSync() async throws {
        let store = makeStore()
        store.download(song("1"))
        await waitUntil { downloader.started.count == 1 }
        downloader.events?(.failed(songID: "1"))
        #expect(store.state(of: "1") == .failed)
        #expect(store.failedCount == 1)

        await store.sync()
        #expect(downloader.started.count == 2)
        #expect(store.state(of: "1") == .downloading(nil))
    }

    @Test func aDownloadedPlaylistPicksUpNewSongsAtTheNextSync() async throws {
        server.body = playlistResponse(["1"])
        let store = makeStore()
        await store.download(playlist: Playlist(id: "p", name: "Route", owner: nil, songCount: 1, duration: nil, coverArt: nil, readonly: false, entry: nil))
        await waitUntil { downloader.started.count == 1 }
        try downloader.finish("1", in: directory)

        server.body = playlistResponse(["1", "2"])
        await store.sync()
        #expect(store.collection(.playlist, "p")?.songIDs == ["1", "2"])
        #expect(downloader.started.map(\.songID) == ["1", "2"])
        #expect(store.state(of: "1") == .done)
    }

    @Test func aSongAlreadyDownloadingIsNotStartedTwice() async {
        downloader.active = ["1"]
        let store = makeStore()
        store.download(song("1"))
        await waitUntil { store.state(of: "1") != .waiting }
        #expect(downloader.started.isEmpty)
        #expect(store.state(of: "1") == .downloading(nil))
    }

    @Test func picksUpFilesThatFinishedWhileTheAppWasClosed() async throws {
        let first = makeStore()
        first.download(song("1"))
        await waitUntil { downloader.started.count == 1 }
        // The app is closed; the background session finishes the file.
        let name = try #require(downloader.started.first).fileName
        try Data("audio".utf8).write(to: DownloadStore.songsDirectory(in: directory).appending(path: name))
        // A file nobody wants any more.
        try Data("old".utf8).write(to: DownloadStore.songsDirectory(in: directory).appending(path: "gone.mp3"))

        let reopened = makeStore()
        #expect(reopened.state(of: "1") == .done)
        #expect(reopened.isSingle("1"))
        #expect(!FileManager.default.fileExists(atPath: DownloadStore.songsDirectory(in: directory).appending(path: "gone.mp3").path))
    }

    @Test func removeAllEmptiesEverything() async throws {
        let store = makeStore()
        store.download(song("1"))
        await waitUntil { downloader.started.count == 1 }
        try downloader.finish("1", in: directory)
        #expect(store.storageUsed() > 0)

        store.removeAll()
        #expect(store.state(of: "1") == .none)
        #expect(store.localURL(for: "1") == nil)
        #expect(store.storageUsed() == 0)
        #expect(makeStore().index == DownloadIndex())
    }

    @Test func downloadedAlbumsAreReachableOffline() async throws {
        let store = makeStore()
        await store.download(album: Album(id: "a", name: "A", artist: nil, coverArt: nil, year: nil, songCount: 1, song: [song("1")]))
        server.offline = true
        await #expect(throws: SubsonicError.unreachable) { try await server.client.album(id: "a") }
        #expect(store.offlineAlbum(id: "a")?.song?.first?.id == "1")
        #expect(store.offlineAlbum(id: "other") == nil)
    }

    @Test func fileNamesAreSafe() {
        #expect(DownloadStore.fileName(songID: "../a b/c", fileExtension: "flac") == "abc.flac")
    }
}

@Suite struct DownloadURLTests {
    private let client = SubsonicClient(credentials: Credentials(
        serverURL: URL(string: "https://musique.example.com")!, username: "famille", password: "sesame", salt: "c19b2d"
    ))

    @Test func keepsTheOriginalFileWhenTheIPhoneCanPlayIt() {
        let (url, fileExtension) = client.downloadURL(for: Song(id: "1", title: "x", suffix: "FLAC", bitRate: 900))
        #expect(fileExtension == "flac")
        #expect(url.query()?.contains("format=raw") == true)
    }

    @Test func convertsOtherFormatsToMP3() {
        let (url, fileExtension) = client.downloadURL(for: Song(id: "1", title: "x", suffix: "ogg", bitRate: 200))
        #expect(fileExtension == "mp3")
        #expect(url.query()?.contains("format=mp3") == true)
    }
}
