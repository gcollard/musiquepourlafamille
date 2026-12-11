import Foundation
import Testing
@testable import MusiqueFamille

private let credentials = Credentials(
    serverURL: URL(string: "http://localhost:4533")!,
    username: "famille",
    password: "sesame",
    salt: "c19b2d"
)

/// Remembers the last request so a test can check the URL, method and body.
private final class RequestBox: @unchecked Sendable {
    var request: URLRequest?
}

private func client(returning body: String, status: Int = 200, box: RequestBox = RequestBox()) -> ImporterClient {
    ImporterClient(credentials: credentials) { request in
        box.request = request
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        return (Data(body.utf8), response)
    }
}

private func query(_ url: URL) -> [String: String] {
    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
}

@Suite struct ImporterClientTests {
    @Test func talksToTheImporterPortWithTheSameTokenAsNavidrome() async throws {
        let box = RequestBox()
        _ = try await client(returning: #"{"results":[]}"#, box: box).search("café")
        let url = try #require(box.request?.url)
        #expect(url.scheme == "http")
        #expect(url.host == "localhost")
        #expect(url.port == ImporterClient.port)
        #expect(url.path == "/api/search")
        let fields = query(url)
        #expect(fields["u"] == "famille")
        // md5("sesame" + "c19b2d"), the example from the Subsonic API documentation.
        #expect(fields["t"] == "26719a1196d2a940705a59634eb18eab")
        #expect(fields["s"] == "c19b2d")
        #expect(fields["q"] == "café")
        #expect(!url.absoluteString.contains("sesame"))
    }

    @Test func dropsTheServerPath() {
        let underPath = ImporterClient(credentials: Credentials(
            serverURL: URL(string: "https://musique.example.com/navidrome")!,
            username: "famille", password: "sesame", salt: "c19b2d"
        ))
        // Over HTTPS the service sits behind the same address, under /import.
        #expect(underPath.baseURL.absoluteString == "https://musique.example.com/import")
    }

    @Test func usesTheNextPortWithoutStandardHTTPS() {
        let custom = ImporterClient(credentials: Credentials(
            serverURL: URL(string: "https://musique.example.com:4533/navidrome")!,
            username: "famille", password: "sesame", salt: "c19b2d"
        ))
        #expect(custom.baseURL.absoluteString == "https://musique.example.com:4534")
    }

    @Test func buildsRequestsUnderImport() {
        let client = ImporterClient(credentials: Credentials(
            serverURL: URL(string: "https://musique.example.com")!,
            username: "famille", password: "sesame", salt: "c19b2d"
        ))
        #expect(client.baseURL.appending(path: "api/search").path == "/import/api/search")
    }

    @Test func decodesSearchResults() async throws {
        let body = """
        {"results":[{"videoId":"abc123","title":"La vague","artist":"Les Érables","album":"Été indien",
        "durationSeconds":204,"thumbnailUrl":"https://i.ytimg.com/vi/abc123/hq.jpg"}]}
        """
        let songs = try await client(returning: body).search("vague")
        #expect(songs.count == 1)
        #expect(songs[0].id == "abc123")
        #expect(songs[0].title == "La vague")
        #expect(songs[0].artist == "Les Érables")
        #expect(songs[0].album == "Été indien")
        #expect(songs[0].formattedDuration == "3:24")
        #expect(songs[0].subtitle == "Les Érables · Été indien")
    }

    @Test func postsTheSongToImport() async throws {
        let song = YouTubeSong(
            videoId: "abc123", title: "La vague", artist: "Les Érables", album: "Été indien",
            durationSeconds: 204, thumbnailUrl: "https://i.ytimg.com/vi/abc123/hq.jpg"
        )
        let box = RequestBox()
        _ = try await client(returning: #"{"jobId":"job1"}"#, box: box).importSong(song)
        let request = try #require(box.request)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.path == "/api/import")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let sent = try #require(request.httpBody)
        let sentSong = try JSONDecoder().decode(YouTubeSong.self, from: sent)
        #expect(sentSong == song)
        #expect(try JSONDecoder().decode(ImportJob.self, from: Data(#"{"state":"downloading","error":null}"#.utf8)).state == .downloading)
        #expect(try JSONDecoder().decode(ImportJob.self, from: Data(#"{"state":"failed","error":"yt-dlp n’a produit aucun fichier."}"#.utf8)).error == "yt-dlp n’a produit aucun fichier.")
    }

    @Test func buildsAPreviewSongThatStreamsThroughTheService() throws {
        let song = YouTubeSong(
            videoId: "abc123", title: "La vague", artist: "Les Érables", album: "Été indien",
            durationSeconds: 204, thumbnailUrl: "https://i.ytimg.com/vi/abc123/hq.jpg"
        )
        let preview = ImporterClient.previewSong(song)
        #expect(preview.id == "yt-abc123")
        #expect(preview.title == "La vague")
        #expect(preview.artist == "Les Érables")
        #expect(preview.album == "Été indien")
        #expect(preview.duration == 204)
        #expect(preview.coverArt == "https://i.ytimg.com/vi/abc123/hq.jpg")
        #expect(ImporterClient.isPreviewID(preview.id))
        #expect(!ImporterClient.isPreviewID("al-1"))

        let importer = client(returning: "{}")
        #expect(importer.streamURL(for: preview)?.path == "/api/stream/abc123")
        #expect(importer.streamURL(for: Song(id: "s1", title: "Quoi")) == nil)
    }

    @Test func treatsAWebAddressAsItsOwnCover() {
        // The thumbnails of YouTube Music previews load straight from the web,
        // including the now playing background art.
        let subsonic = SubsonicClient(credentials: credentials)
        #expect(subsonic.coverImageURL(id: "https://i.ytimg.com/a.jpg", size: 100)?.absoluteString == "https://i.ytimg.com/a.jpg")
        #expect(subsonic.coverImageURL(id: "al-1", size: 100)?.path == "/rest/getCoverArt")
        #expect(subsonic.coverImageURL(id: nil, size: 100) == nil)
    }

    @Test func reportsWrongCredentials() async {
        await #expect(throws: ImporterError.wrongCredentials) { try await client(returning: "{}", status: 401).search("x") }
    }

    @Test func reportsNetworkFailureAsUnreachable() async {
        let offline = ImporterClient(credentials: credentials) { _ in throw URLError(.notConnectedToInternet) }
        await #expect(throws: ImporterError.unreachable) { try await offline.search("x") }
    }

    @Test func reportsAWebPageAsAnInvalidResponse() async {
        let html = ImporterClient(credentials: credentials) { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data("<html>".utf8), response)
        }
        await #expect(throws: ImporterError.invalidResponse) { try await html.search("x") }
    }

    @Test func reportsAnUnknownJobAsAServerError() async {
        await #expect(throws: ImporterError.server("Tâche inconnue.")) {
            try await client(returning: #"{"detail":"Tâche inconnue."}"#, status: 404).job(id: "gone")
        }
    }
}
