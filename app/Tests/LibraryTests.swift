import Foundation
import Testing
@testable import MusiqueFamille

/// Answers every request with `body` (or fails), and remembers the URLs.
private final class FakeServer: @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [URL] = []
    var body: String
    var fails = false

    init(body: String = #"{"subsonic-response":{"status":"ok","version":"1.16.1"}}"#) {
        self.body = body
    }

    var requests: [URL] { lock.withLock { _requests } }

    var client: SubsonicClient {
        SubsonicClient(credentials: Credentials(
            serverURL: URL(string: "https://musique.example.com")!, username: "famille", password: "sesame", salt: "c19b2d"
        )) { [self] url in
            let (body, fails) = lock.withLock {
                _requests.append(url)
                return (self.body, self.fails)
            }
            if fails { throw URLError(.notConnectedToInternet) }
            return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }
}

private func endpoint(_ url: URL) -> String { url.lastPathComponent }

private func values(_ name: String, in url: URL) -> [String] {
    (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).filter { $0.name == name }.compactMap(\.value)
}

@Suite struct LibraryClientTests {
    @Test func createsAPlaylistEveryoneCanSee() async throws {
        let server = FakeServer(body: #"{"subsonic-response":{"status":"ok","playlist":{"id":"p1","name":"Route","readonly":false}}}"#)
        let playlist = try await server.client.createPlaylist(name: "Route", songIDs: ["a", "b"])
        #expect(playlist.id == "p1")
        #expect(playlist.isEditable)

        let (create, publish) = (server.requests[0], server.requests[1])
        #expect(endpoint(create) == "createPlaylist")
        #expect(values("songId", in: create) == ["a", "b"])
        #expect(endpoint(publish) == "updatePlaylist")
        #expect(values("playlistId", in: publish) == ["p1"])
        #expect(values("public", in: publish) == ["true"])
    }

    @Test func sendsEachSongToAddAndIndexToRemove() async throws {
        let server = FakeServer()
        try await server.client.updatePlaylist(id: "p1", adding: ["a", "a"], removingIndexes: [0, 3])
        let url = try #require(server.requests.first)
        #expect(values("songIdToAdd", in: url) == ["a", "a"])
        #expect(values("songIndexToRemove", in: url) == ["0", "3"])
        #expect(values("name", in: url).isEmpty)
    }

    @Test func reordersByReplacingTheSongs() async throws {
        let server = FakeServer()
        try await server.client.reorderPlaylist(id: "p1", songIDs: ["c", "a", "b"])
        let url = try #require(server.requests.first)
        #expect(endpoint(url) == "createPlaylist")
        #expect(values("playlistId", in: url) == ["p1"])
        #expect(values("songId", in: url) == ["c", "a", "b"])
    }

    @Test func starsSongsAndAlbums() async throws {
        let server = FakeServer()
        try await server.client.setFavorite(.song("s1"), true)
        try await server.client.setFavorite(.album("al1"), false)
        #expect(endpoint(server.requests[0]) == "star")
        #expect(values("id", in: server.requests[0]) == ["s1"])
        #expect(endpoint(server.requests[1]) == "unstar")
        #expect(values("albumId", in: server.requests[1]) == ["al1"])
    }

    @Test func decodesSomeoneElsesPlaylist() async throws {
        let server = FakeServer(body: #"{"subsonic-response":{"status":"ok","playlists":{"playlist":[{"id":"p","name":"À Lucie","owner":"lucie","songCount":1,"readonly":true}]}}}"#)
        let playlist = try #require(try await server.client.playlists().first)
        #expect(!playlist.isEditable)
        #expect(playlist.summary == "1 titre")
    }

    @Test func handlesEmptyAnswers() async throws {
        let server = FakeServer(body: #"{"subsonic-response":{"status":"ok","playlists":{},"searchResult3":{},"starred2":{},"albumList2":{}}}"#)
        #expect(try await server.client.playlists().isEmpty)
        #expect(try await server.client.search("x").isEmpty)
        #expect(try await server.client.starred().song == nil)
        #expect(try await server.client.albums(.recent).isEmpty)
    }
}

@MainActor
@Suite struct LibraryModelTests {
    @Test func favoriteShowsAtOnceAndIsUndoneIfTheServerFails() async {
        let server = FakeServer(body: #"{"subsonic-response":{"status":"ok","starred2":{"song":[{"id":"s1","title":"x"}]}}}"#)
        let library = LibraryModel(client: server.client)
        let song = Song(id: "s1", title: "x")

        await library.toggleFavorite(song)
        #expect(library.isFavorite(song))
        #expect(library.starred?.song?.map(\.id) == ["s1"])

        server.fails = true
        await library.toggleFavorite(song)
        #expect(library.isFavorite(song))
        #expect(library.errorMessage != nil)
    }

    @Test func unfavoritedSongComesBackInTheListIfTheServerFails() async throws {
        let server = FakeServer(body: #"{"subsonic-response":{"status":"ok","starred2":{"song":[{"id":"s1","title":"x"}]}}}"#)
        let library = LibraryModel(client: server.client)
        try await library.loadFavorites()
        let song = Song(id: "s1", title: "x")

        server.fails = true
        await library.toggleFavorite(song)
        #expect(library.starred?.song?.map(\.id) == ["s1"])
        #expect(library.isFavorite(song))
    }

    @Test func failedChangesAreReported() async {
        let server = FakeServer()
        server.fails = true
        let library = LibraryModel(client: server.client)
        #expect(await library.createPlaylist(name: "Route") == nil)
        #expect(library.errorMessage == SubsonicError.unreachable.errorDescription)
    }

    private func importer(status: Int = 200, body: String, sent: SentBody = SentBody()) -> ImporterClient {
        ImporterClient(credentials: Credentials(
            serverURL: URL(string: "https://musique.example.com")!, username: "admin", password: "x", salt: "abc"
        )) { request in
            sent.request = request
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (Data(body.utf8), response)
        }
    }

    @Test func deletesTheSongsFilesFromTheServer() async {
        let library = LibraryModel(client: FakeServer().client)
        let sent = SentBody()
        let deletion = LibraryModel.PendingDeletion(title: "x") { [Song(id: "a", title: "A"), Song(id: "b", title: "B")] }

        let removed = await library.deleteFromServer(
            deletion, importer: importer(body: #"{"deleted":["a","b"],"missing":[]}"#, sent: sent)
        )
        #expect(removed == ["a", "b"])
        #expect(library.errorMessage == nil)
        #expect(library.serverRevision == 1)
        #expect(sent.request?.url?.path == "/import/api/delete")
        #expect(sent.request?.httpMethod == "POST")
        #expect(sent.request?.httpBody == Data(#"{"ids":["a","b"]}"#.utf8))
    }

    @Test func tellsWhenAFileCouldNotBeFound() async {
        let library = LibraryModel(client: FakeServer().client)
        let deletion = LibraryModel.PendingDeletion(title: "x") { [Song(id: "a", title: "A")] }
        let removed = await library.deleteFromServer(deletion, importer: importer(body: #"{"deleted":[],"missing":["a"]}"#))
        #expect(removed.isEmpty)
        #expect(library.serverRevision == 0)
        #expect(library.errorMessage?.contains("introuvable") == true)
    }

    @Test func reportsThatOnlyAdministratorsMayDelete() async {
        let library = LibraryModel(client: FakeServer().client)
        let deletion = LibraryModel.PendingDeletion(title: "x") { [Song(id: "a", title: "A")] }
        let removed = await library.deleteFromServer(
            deletion, importer: importer(status: 403, body: #"{"detail":"Seul un administrateur peut supprimer des fichiers du serveur."}"#)
        )
        #expect(removed.isEmpty)
        #expect(library.errorMessage?.contains("administrateur") == true)
    }
}

private final class SentBody: @unchecked Sendable {
    var request: URLRequest?
}

/// Runs only when the local test server is up (see server/docker-compose.dev.yml).
@Suite(.enabled("local Navidrome is not running") {
    await (try? SubsonicClient(credentials: localAdmin).ping()) != nil
})
struct LocalLibraryTests {
    private let client = SubsonicClient(credentials: localAdmin)

    @Test func findsSongsAlbumsAndArtists() async throws {
        let results = try await client.search("lu")
        #expect(results.album?.contains { $0.name == "Petites lumières" } == true)
        #expect(results.song?.contains { $0.title == "La lune ronde" } == true)
        #expect(try await client.search("Érables").artist?.first?.name == "Les Érables")
        #expect(try await client.search("zzzzzz").isEmpty)
    }

    @Test func loadsTheHomeScreen() async throws {
        let shelves = try await HomeView.shelves(client)
        #expect(shelves.contains { $0.title == "Ajoutés récemment" })
        #expect(shelves.allSatisfy { !$0.albums.isEmpty })
    }

    @Test func editsAPlaylist() async throws {
        let songs = try #require(try await client.search("lu").song).prefix(3).map(\.id)
        try #require(songs.count == 3)
        let created = try await client.createPlaylist(name: "Essai \(UUID().uuidString.prefix(6))", songIDs: [songs[0], songs[1]])

        do {
            try await client.updatePlaylist(id: created.id, name: "Essai renommé", adding: [songs[2]])
            try await client.reorderPlaylist(id: created.id, songIDs: [songs[2], songs[0], songs[1]])
            try await client.updatePlaylist(id: created.id, removingIndexes: [1])
            let playlist = try await client.playlist(id: created.id)
            #expect(playlist.name == "Essai renommé")
            #expect(playlist.entry?.map(\.id) == [songs[2], songs[1]])
            #expect(playlist.isEditable)

            try await client.updatePlaylist(id: created.id, removingIndexes: [0, 1])
            #expect(try await client.playlist(id: created.id).entry ?? [] == [])
        } catch {
            try? await client.deletePlaylist(id: created.id)
            throw error
        }
        try await client.deletePlaylist(id: created.id)
        #expect(try await client.playlists().contains { $0.id == created.id } == false)
    }

    @Test func starsAndUnstars() async throws {
        let song = try #require(try await client.search("Lanternes").song?.first)
        try await client.setFavorite(.song(song.id), true)
        #expect(try await client.starred().song?.contains { $0.id == song.id } == true)
        try await client.setFavorite(.song(song.id), false)
        #expect(try await client.starred().song?.contains { $0.id == song.id } != true)
    }
}

private let localAdmin = Credentials(
    serverURL: URL(string: "http://localhost:4533")!, username: "admin", password: "local-test-only-4533"
)
