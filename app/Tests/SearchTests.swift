import Foundation
import Testing
@testable import MusiqueFamille

private func youtube(_ title: String, artist: String = "Daft Punk", duration: Int? = 175, id: String = "vid1") -> YouTubeSong {
    YouTubeSong(videoId: id, title: title, artist: artist, album: "TRON", durationSeconds: duration, thumbnailUrl: nil)
}

// MARK: - Matching

@Suite struct SongMatcherTests {
    @Test func normalizesAwayAccentsPunctuationAndExtras() {
        #expect(SongMatcher.normalized(#"Outlands (From "TRON: Legacy")"#) == "outlands")
        #expect(SongMatcher.normalized("Été  Indien [Remastered]") == "ete indien")
        #expect(SongMatcher.normalized("Get Lucky feat. Pharrell") == "get lucky")
        #expect(SongMatcher.normalized("Imagine - Remastered 2010") == "imagine")
        #expect(SongMatcher.normalized("L'amour, toujours!") == "l amour toujours")
    }

    @Test func findsTheSameRecordingInTheLibrary() {
        let library = [
            Song(id: "1", title: "Outlands", artist: "Daft Punk", duration: 260),
            Song(id: "2", title: "Outlands", artist: "Daft Punk", duration: 174),
        ]
        #expect(SongMatcher.match(youtube(#"Outlands (From "TRON: Legacy")"#), in: library)?.id == "2")
    }

    @Test func refusesAnotherArtistOrVersion() {
        #expect(!SongMatcher.matches(youtube("Outlands", artist: "Someone"), Song(id: "1", title: "Outlands", artist: "Daft Punk", duration: 175)))
        #expect(!SongMatcher.matches(youtube("Outlands", duration: 400), Song(id: "1", title: "Outlands", artist: "Daft Punk", duration: 175)))
        #expect(SongMatcher.matches(youtube("Outlands", artist: "Daft Punk & Friends"), Song(id: "1", title: "Outlands", artist: "Daft Punk", duration: 177)))
    }

    @Test func ignoresPreviews() {
        let preview = ImporterClient.previewSong(youtube("Outlands"))
        #expect(SongMatcher.match(youtube("Outlands"), in: [preview]) == nil)
    }
}

// MARK: - Search screen

/// Lets a test hold an answer back until it says so.
private actor Gate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

private final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var _youtube: [String] = []
    private var _scopes: [SearchModel.Scope] = []
    var youtube: [String] { lock.withLock { _youtube } }
    var scopes: [SearchModel.Scope] { lock.withLock { _scopes } }
    func searchedYouTube(_ query: String) { lock.withLock { _youtube.append(query) } }
    func searchedLibrary(_ scope: SearchModel.Scope) { lock.withLock { _scopes.append(scope) } }
}

@MainActor
@Suite struct SearchModelTests {
    private func model(
        library: @escaping @Sendable (String, SearchModel.Scope) async throws -> SearchResult = { _, _ in SearchResult() },
        youtube: @escaping @Sendable (String) async throws -> [YouTubeSong] = { _ in [] },
        offline: @escaping @MainActor (String) -> SearchResult = { _ in SearchResult() }
    ) -> SearchModel {
        SearchModel(services: .init(library: library, youtube: youtube, offline: offline, debounce: .zero))
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<500 where !condition() { await Task.yield() }
    }

    @Test func neverShowsAnEarlierSearchsYouTubeSongsAsCurrent() async {
        let gate = Gate()
        let search = model(
            library: { _, _ in SearchResult() },
            youtube: { query in
                if query == "b" { await gate.wait() }
                return [youtube(query, id: query)]
            }
        )
        await search.search("a")
        #expect(search.youtube?.map(\.videoId) == ["a"])

        let running = Task { await search.search("b") }
        await waitUntil { search.query == "b" && search.libraryIsCurrent }
        // The library has answered "b"; YouTube has not: its old songs are not current, and
        // "nothing found" is not shown while YouTube may still find something.
        #expect(search.query == "b")
        #expect(!search.youtubeIsCurrent)
        #expect(!search.foundNothing)
        #expect(search.isLoading)

        await gate.open()
        await running.value
        #expect(search.youtube?.map(\.videoId) == ["b"])
        #expect(search.youtubeIsCurrent)
        #expect(!search.isLoading)
    }

    @Test func searchesDownloadsWhenTheServerIsUnreachable() async {
        let search = model(
            library: { _, _ in throw SubsonicError.unreachable },
            youtube: { _ in [youtube("x")] },
            offline: { _ in SearchResult(artist: nil, album: nil, song: [Song(id: "local", title: "Hors ligne")]) }
        )
        await search.search("hors")
        #expect(search.isOffline)
        #expect(search.library?.song?.map(\.id) == ["local"])
        // YouTube Music still answers: it does not need the family server.
        #expect(search.youtube?.count == 1)
    }

    @Test func saysNothingWasFoundOnlyWhenEverythingAnswered() async {
        let search = model()
        await search.search("zzz")
        #expect(search.foundNothing)
    }

    @Test func aFilteredSearchAsksForMoreAndSkipsYouTubeForAlbums() async {
        let calls = Calls()
        let search = model(
            library: { _, scope in calls.searchedLibrary(scope); return SearchResult() },
            youtube: { query in calls.searchedYouTube(query); return [] }
        )
        search.scope = .albums
        await search.search("daft")
        search.scope = .songs
        await search.search("daft")
        #expect(calls.scopes == [.albums, .songs])
        #expect(calls.youtube == ["daft"])
        #expect(SearchModel.Scope.songs.counts.songs > SearchModel.Scope.all.counts.songs)
    }

    @Test func picksAnExactMatchAsTheTopResult() async {
        let artist = Artist(id: "ar", name: "Daft Punk", albumCount: 4, coverArt: nil, album: nil)
        let search = model(library: { _, _ in
            SearchResult(artist: [artist], album: nil, song: [Song(id: "s", title: "Daft Punk Is Playing")])
        })
        await search.search("daft punk")
        #expect(search.topResult == .artist(artist))
        await search.search("daft")
        #expect(search.topResult == nil)
    }

    @Test func refreshesOnlyTheLibraryAfterAnImport() async {
        let calls = Calls()
        let search = model(
            library: { _, scope in calls.searchedLibrary(scope); return SearchResult() },
            youtube: { query in calls.searchedYouTube(query); return [youtube(query)] }
        )
        await search.search("daft")
        await search.refreshLibrary()
        #expect(calls.scopes == [.all, .all])
        #expect(calls.youtube == ["daft"])
        #expect(search.libraryIsCurrent && search.youtubeIsCurrent)
    }

    @Test func clearsWhenTheFieldIsEmptied() async {
        let search = model(youtube: { _ in [youtube("x")] })
        await search.search("x")
        await search.search("  ")
        #expect(search.query.isEmpty)
        #expect(search.youtube == nil)
        #expect(search.library == nil)
    }

    @Test func findsDownloadedSongsByAnyWords() {
        let songs = [
            Song(id: "1", title: "Été indien", artist: "Joe Dassin", album: "Le Jardin"),
            Song(id: "2", title: "Autre", artist: "Quelqu’un"),
        ]
        let found = SearchModel.offlineResults("dassin ete", songs: songs, albums: [])
        #expect(found.song?.map(\.id) == ["1"])
        #expect(SearchModel.offlineResults("", songs: songs, albums: []).isEmpty)
    }
}

@Suite struct RecentSearchesTests {
    @Test func keepsTheLatestTenWithoutDuplicates() throws {
        let defaults = try #require(UserDefaults(suiteName: "RecentSearchesTests-\(UUID().uuidString)"))
        let recent = RecentSearches(defaults: defaults)
        for index in 0..<12 { recent.add("q\(index)") }
        recent.add("Q11")
        recent.add("  ")
        #expect(recent.all.count == 10)
        #expect(recent.all.first == "Q11")
        #expect(!recent.all.contains("q11"))
        recent.remove("Q11")
        #expect(recent.all.first == "q10")
        recent.clear()
        #expect(recent.all.isEmpty)
    }
}

// MARK: - Imports

@MainActor
private final class FakeUploader: ImportUploading {
    var completion: ((String, Result<(Data, URLResponse), Error>) -> Void)?
    var started: [(request: URLRequest, file: URL, videoID: String)] = []
    var active: Set<String> = []
    var cancelled = false

    func start(_ request: URLRequest, file: URL, videoID: String) {
        started.append((request, file, videoID))
    }

    func activeVideoIDs() async -> Set<String> { active }
    func cancelAll() { cancelled = true }

    func finish(_ videoID: String, status: Int, body: String = #"{"state":"done"}"#) {
        let url = URL(string: "https://musique.example.com/import/api/upload")!
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        completion?(videoID, .success((Data(body.utf8), response)))
    }

    func fail(_ videoID: String) {
        completion?(videoID, .failure(URLError(.networkConnectionLost)))
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func increment() { lock.withLock { value += 1 } }
}

@MainActor
@Suite struct ImportCenterTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "imports-\(UUID().uuidString)")
    fileprivate let uploader = FakeUploader()
    fileprivate let downloads = Counter()
    let song = youtube("Outlands")
    let librarySong = Song(id: "lib1", title: "Outlands", artist: "Daft Punk", duration: 175)

    private func center(found: Song? = nil, resolveFails: Bool = false) -> ImportCenter {
        var services = ImportCenter.Services()
        services.resolve = { _ in
            if resolveFails { throw YouTubeStreamError.refused("bot") }
            return YouTubeStream(url: URL(string: "https://rr.example.com/a")!, contentLength: 3, userAgent: "UA")
        }
        services.download = { [downloads] _ in
            downloads.increment()
            let file = FileManager.default.temporaryDirectory.appending(path: "dl-\(UUID().uuidString).m4a")
            try Data("abc".utf8).write(to: file)
            return file
        }
        services.findInLibrary = { _ in found }
        services.keepRunning = { _ in {} }
        services.scanWait = .zero
        let importer = ImporterClient(credentials: Credentials(
            serverURL: URL(string: "https://musique.example.com")!, username: "famille", password: "x", salt: "abc"
        ))
        return ImportCenter(importer: importer, uploader: uploader, services: services, directory: directory,
                            streams: YouTubeStreamCache())
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<500 where !condition() { await Task.yield() }
    }

    @Test func downloadsThenUploadsInTheBackgroundAndFindsTheLibrarySong() async throws {
        let imports = center(found: librarySong)
        var swapped: (YouTubeSong, Song)?
        imports.onImported = { swapped = ($0, $1) }

        imports.importSong(song)
        #expect(imports.state(of: song) == .preparing)
        await waitUntil { !uploader.started.isEmpty }
        let upload = try #require(uploader.started.first)
        #expect(upload.request.url?.path == "/import/api/upload")
        #expect(FileManager.default.fileExists(atPath: upload.file.path))
        #expect(imports.state(of: song) == .uploading)

        // Tapping again while it runs does nothing.
        imports.importSong(song)
        #expect(uploader.started.count == 1)

        uploader.finish(song.videoId, status: 200)
        await waitUntil { imports.state(of: song) == .done(librarySong) }
        #expect(imports.state(of: song) == .done(librarySong))
        #expect(imports.recentSongs == [librarySong])
        #expect(imports.revision == 1)
        #expect(swapped?.1 == librarySong)
        #expect(!FileManager.default.fileExists(atPath: upload.file.path))
    }

    @Test func aFailedUploadIsRetriedWithoutDownloadingAgain() async throws {
        let imports = center()
        imports.importSong(song)
        await waitUntil { !uploader.started.isEmpty }
        uploader.fail(song.videoId)
        #expect(imports.state(of: song) == .failed(ImporterError.unreachable.errorDescription!))

        imports.importSong(song)
        #expect(uploader.started.count == 2)
        #expect(downloads.count == 1)

        uploader.finish(song.videoId, status: 500, body: #"{"detail":"Conversion impossible."}"#)
        #expect(imports.state(of: song) == .failed("Erreur d’import : Conversion impossible."))
    }

    @Test func resumesUploadsAfterTheAppWasClosed() async throws {
        let first = center()
        first.importSong(song)
        await waitUntil { !uploader.started.isEmpty }

        // A new launch: the system lost the upload.
        uploader.started = []
        let relaunched = center()
        await relaunched.resume()
        #expect(uploader.started.map(\.videoID) == [song.videoId])
        #expect(relaunched.state(of: song) == .uploading)

        // Or it is still going on: it is not sent twice.
        uploader.started = []
        uploader.active = [song.videoId]
        let again = center()
        await again.resume()
        #expect(uploader.started.isEmpty)
        #expect(again.state(of: song) == .uploading)
    }

    @Test func reportsWhenYouTubeRefuses() async {
        let imports = center(resolveFails: true)
        await #expect(throws: YouTubeStreamError.self) { try await imports.previewSong(for: song) }
        #expect(imports.state(of: song) == .failed(YouTubeStreamError.refused("bot").errorDescription!))
    }

    @Test func forgetsSongsDeletedFromTheServer() async {
        let imports = center(found: librarySong)
        imports.importSong(song)
        await waitUntil { !uploader.started.isEmpty }
        uploader.finish(song.videoId, status: 200)
        await waitUntil { imports.recentSongs.count == 1 }

        imports.forget(librarySongIDs: ["lib1"])
        #expect(imports.state(of: song) == nil)
        #expect(imports.recentSongs.isEmpty)
        // Remembered across launches too.
        #expect(center().recentSongs.isEmpty)
    }

    @Test func logoutDeletesEverything() async {
        let imports = center()
        imports.importSong(song)
        await waitUntil { !uploader.started.isEmpty }
        imports.removeAll()
        #expect(uploader.cancelled)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        #expect(imports.state(of: song) == nil)
    }
}

@Suite struct YouTubeStreamCacheTests {
    @Test func forgetsLinksOlderThanYouTubeKeepsThem() {
        let clock = Clock()
        let cache = YouTubeStreamCache(now: { clock.now })
        let stream = YouTubeStream(url: URL(string: "https://rr.example.com/a")!, contentLength: 1, userAgent: "UA")
        cache.store(stream, forSongID: "yt-a")
        #expect(cache.stream(forSongID: "yt-a") == stream)
        clock.now += YouTubeStreamCache.lifetime + 1
        #expect(cache.stream(forSongID: "yt-a") == nil)
    }

    private final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_000_000)
    }
}

// MARK: - Queue

@Suite struct PlayNowTests {
    private func songs(_ ids: String...) -> [Song] { ids.map { Song(id: $0, title: $0) } }

    @Test func playsNowAndKeepsWhatWasQueued() {
        var queue = PlayerQueue()
        queue.replace(with: songs("a", "b", "c"))
        queue.playNow(Song(id: "yt", title: "yt"))
        #expect(queue.current?.song.id == "yt")
        #expect(queue.upNext.map(\.song.id) == ["b", "c"])
        #expect(queue.items.map(\.song.id) == ["a", "yt", "b", "c"])

        var empty = PlayerQueue()
        empty.playNow(Song(id: "yt", title: "yt"))
        #expect(empty.current?.song.id == "yt")
    }

    @Test func swapsAPreviewForTheLibrarySongInPlace() {
        var queue = PlayerQueue()
        queue.replace(with: songs("a", "yt-1", "b"), startingAt: 1)
        let playing = queue.current?.id
        queue.replaceSong(id: "yt-1", with: Song(id: "lib", title: "Lib"))
        #expect(queue.current?.id == playing)
        #expect(queue.current?.song.id == "lib")
        #expect(queue.items.map(\.song.id) == ["a", "lib", "b"])
    }
}
