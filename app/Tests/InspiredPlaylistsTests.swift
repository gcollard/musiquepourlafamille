import Foundation
import Testing
@testable import MusiqueFamille

private let credentials = Credentials(
    serverURL: URL(string: "https://musique.example.com")!, username: "famille", password: "sesame", salt: "c19b2d"
)

private func song(_ id: String, _ title: String, artist: String = "Autre", genre: String? = nil, year: Int? = nil) -> Song {
    Song(id: id, title: title, artist: artist, coverArt: "cover-\(id)", genre: genre, year: year)
}

private func songsJSON(_ ids: [(String, String, String)]) -> String {
    ids.map { #"{"id":"\#($0.0)","title":"\#($0.1)","artist":"\#($0.2)","genre":"Pop","year":1994}"# }.joined(separator: ",")
}

/// Answers by endpoint; an endpoint not in `bodies` fails like a server without Last.fm.
private func client(_ bodies: [String: String], offline: Bool = false, log: URLLog? = nil) -> SubsonicClient {
    SubsonicClient(credentials: credentials) { url in
        log?.add(url)
        if offline { throw URLError(.notConnectedToInternet) }
        let body = bodies[url.lastPathComponent]
            ?? #"{"subsonic-response":{"status":"failed","version":"1.16.1","error":{"code":0,"message":"nope"}}}"#
        return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

private final class URLLog: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    func add(_ url: URL) { lock.withLock { urls.append(url) } }
    func query(_ endpoint: String) -> [String: String] {
        let url = lock.withLock { urls.first { $0.lastPathComponent == endpoint } }
        let items = url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
        return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
    }
}

@Suite struct InspiredPlaylistsTests {
    @Test func theSeedComesFirstAndIsNeverRepeated() throws {
        let seed = song("1", "Lanternes", artist: "Camille")
        let candidates = [
            song("2", "À demain", artist: "Camille"),
            seed,
            // Same recording on another album.
            song("9", "Lanternes (Remastered)", artist: "Camille"),
            song("2", "À demain", artist: "Camille"),
            song("3", "Sous la pluie", artist: "Camille"),
        ]
        let suggestion = try #require(InspiredPlaylists.build(.radio, seed: seed, candidates: candidates))
        #expect(suggestion.songs.map(\.id) == ["1", "2", "3"])
        #expect(suggestion.title == "Radio · Lanternes")
    }

    @Test func theRadioKeepsTheServersOrder() throws {
        let seed = song("0", "Seed")
        let candidates = (1...10).map { song("\($0)", "Titre \($0)") }
        let suggestion = try #require(InspiredPlaylists.build(.radio, seed: seed, candidates: candidates))
        let expected: [String] = ["0"] + (1...10).map { String($0) }
        #expect(suggestion.songs.map(\.id) == expected)
    }

    @Test func aSuggestionIsCappedAtItsSize() throws {
        let seed = song("0", "Seed")
        let candidates = (1...100).map { song("\($0)", "Titre \($0)") }
        let suggestion = try #require(InspiredPlaylists.build(.radio, seed: seed, candidates: candidates))
        #expect(suggestion.songs.count == InspiredPlaylists.size)
    }

    @Test func tooFewSongsMakeNoSuggestion() {
        let seed = song("0", "Seed", artist: "Camille")
        #expect(InspiredPlaylists.build(.radio, seed: seed, candidates: [seed]) == nil)
        // A genre or decade mix needs more than a couple of songs.
        let two = [song("1", "A"), song("2", "B")]
        #expect(InspiredPlaylists.build(.genre, seed: seed, candidates: two) == nil)
        #expect(InspiredPlaylists.build(.decade, seed: seed, candidates: two) == nil)
    }

    @Test func genreAndDecadeMixesPreferOtherArtists() throws {
        let seed = song("0", "Seed", artist: "Camille", genre: "Pop", year: 1994)
        let candidates = [
            song("1", "A", artist: "Camille"),
            song("2", "B", artist: "Céline"), song("3", "C", artist: "Daft Punk"), song("4", "D", artist: "Céline"),
        ]
        let suggestion = try #require(InspiredPlaylists.build(.genre, seed: seed, candidates: candidates))
        #expect(suggestion.songs.first?.id == "0")
        #expect(Set(suggestion.songs.dropFirst().map(\.id)) == ["2", "3", "4"])
        #expect(suggestion.title == "Ambiance Pop")
    }

    @Test func aMixKeepsTheSameArtistWhenNobodyElseIsThere() throws {
        let seed = song("0", "Seed", artist: "Camille", genre: "Pop")
        let candidates = (1...4).map { song("\($0)", "T\($0)", artist: "Camille") }
        let suggestion = try #require(InspiredPlaylists.build(.genre, seed: seed, candidates: candidates))
        #expect(suggestion.songs.count == 5)
    }

    @Test(arguments: [(1994, "Années 90", 1990...1999), (2003, "Années 2000", 2000...2009), (1968, "Années 60", 1960...1969)])
    func namesTheDecade(year: Int, name: String, range: ClosedRange<Int>) {
        #expect(InspiredPlaylists.decadeName(of: year) == name)
        #expect(InspiredPlaylists.decade(of: year) == range)
    }

    @Test func ignoresMissingOrNonsenseYears() {
        #expect(InspiredPlaylists.decade(of: nil) == nil)
        #expect(InspiredPlaylists.decade(of: 0) == nil)
    }

    @Test func listsAtMostThreeArtists() {
        let songs = ["A", "B", "A", "C", "D"].enumerated().map { song("\($0)", "T\($0)", artist: $1) }
        #expect(InspiredPlaylists.artistsLine(songs) == "A, B, C et plus")
        #expect(InspiredPlaylists.artistsLine(Array(songs.prefix(2))) == "A, B")
    }

    // MARK: - With a server

    @Test func buildsEverySuggestionFromTheServer() async throws {
        let log = URLLog()
        let seed = song("0", "Seed", artist: "Camille", genre: "Pop", year: 1994)
        let envelope = { (key: String, songs: String) in
            #"{"subsonic-response":{"status":"ok","version":"1.16.1","\#(key)":{"song":[\#(songs)]}}}"#
        }
        let server = client([
            "getSimilarSongs2": envelope("similarSongs2", songsJSON([("1", "Un", "Zoé"), ("2", "Deux", "Théo")])),
            "search3": envelope("searchResult3", songsJSON([("0", "Seed", "Camille"), ("5", "Cinq", "Camille"), ("6", "Six", "Camille Aubin")])),
            "getRandomSongs": envelope("randomSongs", songsJSON([("7", "Sept", "Zoé"), ("8", "Huit", "Théo"), ("9", "Neuf", "Léa")])),
        ], log: log)

        let suggestions = try await InspiredPlaylists.suggestions(for: seed, client: server)
        // The fake server answers genre and decade with the same songs, so the decade mix is a repeat.
        #expect(suggestions.map(\.kind) == [.radio, .artist, .genre])
        #expect(log.query("getRandomSongs")["size"] == "60")
        // The artist search also matches other artists' names: only the exact artist stays.
        #expect(suggestions[1].songs.map(\.id).sorted() == ["0", "5"])
        #expect(log.query("getSimilarSongs2")["id"] == "0")
    }

    @Test func aSongWithoutTagsOnlyGetsTheRadioAndTheArtist() async throws {
        let log = URLLog()
        let seed = song("0", "Seed", artist: "Camille")
        let server = client([
            "getSimilarSongs2": #"{"subsonic-response":{"status":"ok","version":"1.16.1","similarSongs2":{"song":[{"id":"1","title":"Un","artist":"Zoé"}]}}}"#,
            "search3": #"{"subsonic-response":{"status":"ok","version":"1.16.1","searchResult3":{}}}"#,
        ], log: log)
        let suggestions = try await InspiredPlaylists.suggestions(for: seed, client: server)
        #expect(suggestions.map(\.kind) == [.radio])
        // No genre or year: no random-songs request at all.
        #expect(log.query("getRandomSongs").isEmpty)
    }

    @Test func doesNotOfferTheSameSongsTwice() async throws {
        // Without Last.fm the server's "similar songs" are the artist's own songs.
        let seed = song("0", "Seed", artist: "Camille")
        let same = songsJSON([("1", "Un", "Camille"), ("2", "Deux", "Camille")])
        let server = client([
            "getSimilarSongs2": #"{"subsonic-response":{"status":"ok","version":"1.16.1","similarSongs2":{"song":[\#(same)]}}}"#,
            "search3": #"{"subsonic-response":{"status":"ok","version":"1.16.1","searchResult3":{"song":[\#(same)]}}}"#,
        ])
        let suggestions = try await InspiredPlaylists.suggestions(for: seed, client: server)
        #expect(suggestions.map(\.kind) == [.radio])
    }

    @Test func oneSourceFailingDoesNotHideTheOthers() async throws {
        // No similar-songs data (the server has no Last.fm): the other lists still come.
        let seed = song("0", "Seed", artist: "Camille", genre: "Pop")
        let server = client([
            "getRandomSongs": #"{"subsonic-response":{"status":"ok","version":"1.16.1","randomSongs":{"song":[\#(songsJSON([("1", "A", "Zoé"), ("2", "B", "Théo"), ("3", "C", "Léa")]))]}}}"#,
            "search3": #"{"subsonic-response":{"status":"ok","version":"1.16.1","searchResult3":{}}}"#,
        ])
        let suggestions = try await InspiredPlaylists.suggestions(for: seed, client: server)
        #expect(suggestions.map(\.kind) == [.genre])
    }

    @Test func anEmptyLibraryAnswerIsNotAnError() async throws {
        let seed = song("0", "Seed")
        let server = client([
            "getSimilarSongs2": #"{"subsonic-response":{"status":"ok","version":"1.16.1","similarSongs2":{}}}"#,
            "search3": #"{"subsonic-response":{"status":"ok","version":"1.16.1","searchResult3":{}}}"#,
        ])
        #expect(try await InspiredPlaylists.suggestions(for: seed, client: server).isEmpty)
    }

    @Test func unreachableServerIsReported() async {
        await #expect(throws: SubsonicError.unreachable) {
            try await InspiredPlaylists.suggestions(for: song("0", "Seed"), client: client([:], offline: true))
        }
    }

    @Test func randomSongsAsksForTheGenreAndYears() async throws {
        let log = URLLog()
        let server = client(["getRandomSongs": #"{"subsonic-response":{"status":"ok","version":"1.16.1","randomSongs":{}}}"#], log: log)
        _ = try await server.randomSongs(size: 10, genre: "Rock & Roll", years: 1990...1999)
        let query = log.query("getRandomSongs")
        #expect(query["genre"] == "Rock & Roll")
        #expect(query["fromYear"] == "1990")
        #expect(query["toYear"] == "1999")
        #expect(query["size"] == "10")
    }
}
