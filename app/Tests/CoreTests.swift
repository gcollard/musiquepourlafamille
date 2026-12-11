import Foundation
import Testing
@testable import MusiqueFamille

private let credentials = Credentials(
    serverURL: URL(string: "https://musique.example.com")!,
    username: "famille",
    password: "sesame",
    salt: "c19b2d"
)

private func client(returning body: String, status: Int = 200) -> SubsonicClient {
    SubsonicClient(credentials: credentials) { url in
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        return (Data(body.utf8), response)
    }
}

private func ok(_ fields: String = "") -> String {
    #"{"subsonic-response":{"status":"ok","version":"1.16.1"\#(fields.isEmpty ? "" : "," + fields)}}"#
}

private func query(_ url: URL) -> [String: String] {
    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
}

@Suite struct ServerAddressTests {
    @Test func addsHTTPSAndDropsTrailingSlashes() throws {
        #expect(try ServerAddress.parse("  musique.example.com// ").absoluteString == "https://musique.example.com")
        #expect(try ServerAddress.parse("https://example.com/navidrome/").absoluteString == "https://example.com/navidrome")
    }

    @Test(arguments: ["http://localhost:4533", "http://127.0.0.1:4533", "http://192.168.1.20:4533", "http://mac.local:4533"])
    func allowsPlainHTTPOnTheLocalNetwork(address: String) throws {
        #expect(try ServerAddress.parse(address).absoluteString == address)
    }

    @Test(arguments: ["http://musique.example.com", "http://172.32.0.1", "http://10.example.com"])
    func refusesPlainHTTPElsewhere(address: String) {
        #expect(throws: ServerAddress.Problem.insecure) { try ServerAddress.parse(address) }
    }

    @Test(arguments: ["", "ftp://example.com", "https://", "https://user:pw@example.com", "https://example.com?a=1"])
    func refusesNonsense(address: String) {
        #expect(throws: ServerAddress.Problem.invalid) { try ServerAddress.parse(address) }
    }
}

@Suite struct SubsonicClientTests {
    @Test func signsRequestsWithoutSendingThePassword() {
        let url = client(returning: "").url("ping")
        #expect(url.path() == "/rest/ping")
        // md5("sesame" + "c19b2d"), the example from the Subsonic API documentation.
        #expect(query(url)["t"] == "26719a1196d2a940705a59634eb18eab")
        #expect(query(url)["s"] == "c19b2d")
        #expect(query(url)["u"] == "famille")
        #expect(!url.absoluteString.contains("sesame"))
    }

    @Test func encodesPlusSigns() {
        let url = client(returning: "").url("search3", ["query": "a+b"])
        #expect(url.absoluteString.contains("query=a%2Bb"))
    }

    @Test func reportsWrongPassword() async {
        let body = #"{"subsonic-response":{"status":"failed","error":{"code":40,"message":"Wrong username or password"}}}"#
        await #expect(throws: SubsonicError.wrongCredentials) { try await client(returning: body).ping() }
    }

    @Test func reportsAWebPageAsNotAMusicServer() async {
        await #expect(throws: SubsonicError.notAMusicServer) { try await client(returning: "<html>").ping() }
        await #expect(throws: SubsonicError.notAMusicServer) { try await client(returning: ok(), status: 404).ping() }
    }

    @Test func reportsNetworkFailureAsUnreachable() async {
        let offline = SubsonicClient(credentials: credentials) { _ in throw URLError(.notConnectedToInternet) }
        await #expect(throws: SubsonicError.unreachable) { try await offline.ping() }
    }

    @Test func fetchesEveryPageOfAlbums() async throws {
        let paged = SubsonicClient(credentials: credentials) { url in
            let offset = Int(query(url)["offset"]!)!
            let count = offset == 0 ? SubsonicClient.pageSize : 3
            let albums = (0..<count).map { #"{"id":"\#(offset + $0)","name":"A"}"# }.joined(separator: ",")
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(ok(#""albumList2":{"album":[\#(albums)]}"#).utf8), response)
        }
        let albums = try await paged.albums()
        #expect(albums.count == SubsonicClient.pageSize + 3)
        #expect(Set(albums.map(\.id)).count == albums.count)
    }

    @Test func handlesAnEmptyLibrary() async throws {
        #expect(try await client(returning: ok(#""albumList2":{}"#)).albums().isEmpty)
        #expect(try await client(returning: ok(#""artists":{}"#)).artists().isEmpty)
    }

    @Test func decodesAnAlbumWithItsSongs() async throws {
        let body = ok(#""album":{"id":"1","name":"Été","song":[{"id":"s","title":"Le quai","track":2,"duration":83}]}"#)
        let album = try await client(returning: body).album(id: "1")
        #expect(album.song?.first?.title == "Le quai")
        #expect(album.song?.first?.formattedDuration == "1:23")
    }
}

private final class MemoryStore: CredentialStore, @unchecked Sendable {
    var saved: Credentials?
    func load() -> Credentials? { saved }
    func save(_ credentials: Credentials) { saved = credentials }
    func clear() { saved = nil }
}

@MainActor
@Suite struct AppSessionTests {
    /// Keeps the tests away from the app's own saved queue.
    private func player() -> PlayerModel {
        PlayerModel(store: PlaybackStore(fileURL: URL.temporaryDirectory.appending(path: "playback-\(UUID().uuidString).json")))
    }

    @Test func savesCredentialsOnlyWhenTheServerAcceptsThem() async throws {
        let store = MemoryStore()
        let refused = AppSession(store: store, player: player(), makeClient: { _ in
            client(returning: #"{"subsonic-response":{"status":"failed","error":{"code":40}}}"#)
        }, makeDownloads: { _ in nil }, makeImports: { _ in nil })
        await #expect(throws: SubsonicError.wrongCredentials) {
            try await refused.logIn(address: "example.com", username: "famille", password: "nope")
        }
        #expect(store.saved == nil)
        #expect(refused.client == nil)

        let accepted = AppSession(store: store, player: player(), makeClient: { _ in client(returning: ok()) }, makeDownloads: { _ in nil }, makeImports: { _ in nil })
        try await accepted.logIn(address: "example.com", username: " famille ", password: "sesame")
        #expect(store.saved?.username == "famille")
        #expect(accepted.client != nil)

        accepted.logOut()
        #expect(store.saved == nil)
        #expect(accepted.client == nil)
    }
}

@Suite struct KeychainTests {
    @Test func roundTrips() throws {
        let store = KeychainCredentialStore(service: "tests.\(UUID().uuidString)")
        defer { store.clear() }
        #expect(store.load() == nil)
        try store.save(credentials)
        #expect(store.load() == credentials)
    }
}

/// Runs only when the local test server is up (see server/docker-compose.dev.yml).
@Suite(.enabled("local Navidrome is not running") { await LocalServer.isRunning })
struct LocalServerTests {
    @Test func browsesTheTestLibrary() async throws {
        let client = SubsonicClient(credentials: LocalServer.credentials)
        try await client.ping()

        let albums = try await client.albums()
        let summer = try #require(albums.first { $0.name == "Été indien" })
        #expect(try await client.album(id: summer.id).song?.count == 3)

        let artists = try await client.artists().flatMap(\.artist)
        let maples = try #require(artists.first { $0.name == "Les Érables" })
        #expect(try await client.artist(id: maples.id).album?.count == 2)

        let (cover, _) = try await URLSession.shared.data(from: client.coverArtURL(id: summer.coverArt!, size: 100))
        #expect(cover.count > 100)
    }
}

private enum LocalServer {
    static let url = URL(string: "http://localhost:4533")!
    /// The throwaway account from server/dev.env.
    static let credentials = Credentials(serverURL: url, username: "admin", password: "local-test-only-4533")

    static var isRunning: Bool {
        get async { (try? await SubsonicClient(credentials: credentials).ping()) != nil }
    }
}
