import Foundation
import Observation

/// Who is logged in. `client` is nil until a server has accepted the credentials.
@MainActor
@Observable
final class AppSession {
    private(set) var client: SubsonicClient?
    /// Set with `client`.
    private(set) var downloads: DownloadStore?
    /// Set with `client`: songs being added from YouTube Music.
    private(set) var imports: ImportCenter?
    let player: PlayerModel

    private let store: any CredentialStore
    private let makeClient: (Credentials) -> SubsonicClient
    private let makeDownloads: (SubsonicClient) -> DownloadStore?
    private let makeImports: (SubsonicClient) -> ImportCenter?

    init(
        store: any CredentialStore = KeychainCredentialStore(),
        player: PlayerModel = PlayerModel(),
        makeClient: @escaping (Credentials) -> SubsonicClient = { SubsonicClient(credentials: $0) },
        makeDownloads: @escaping (SubsonicClient) -> DownloadStore? = { DownloadStore(client: $0) },
        makeImports: @escaping (SubsonicClient) -> ImportCenter? = { AppSession.importCenter(for: $0) }
    ) {
        self.store = store
        self.player = player
        self.makeClient = makeClient
        self.makeDownloads = makeDownloads
        self.makeImports = makeImports
        client = store.load().map(makeClient)
        if let client {
            connect(client)
            player.restore()
        }
    }

    func logIn(address: String, username: String, password: String) async throws {
        let credentials = Credentials(
            serverURL: try ServerAddress.parse(address),
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            password: password
        )
        let candidate = makeClient(credentials)
        try await candidate.ping()
        try store.save(credentials)
        connect(candidate)
        client = candidate
    }

    /// Downloads are deleted too: they belong to this server and account.
    func logOut() {
        player.reset()
        player.client = nil
        player.localFile = nil
        downloads?.removeAll()
        downloads = nil
        imports?.removeAll()
        imports = nil
        store.clear()
        client = nil
        CoverArtCache.shared.removeAll()
    }

    private func connect(_ client: SubsonicClient) {
        player.client = client
        // YouTube Music previews play the stream the phone found itself while the import runs.
        player.previewStream = { song in YouTubeStreamCache.shared.stream(forSongID: song.id) }
        let downloads = makeDownloads(client)
        self.downloads = downloads
        player.localFile = { [weak downloads] song in downloads?.localURL(for: song.id) }
        let imports = makeImports(client)
        imports?.onImported = { [weak player] youtube, song in
            player?.replaceSong(id: ImporterClient.previewSong(youtube).id, with: song)
        }
        self.imports = imports
        Task { await imports?.resume() }
    }

    static func importCenter(for client: SubsonicClient) -> ImportCenter? {
        var services = ImportCenter.Services()
        services.findInLibrary = { song in
            // The server tags the file with what YouTube Music showed, so the title finds it.
            let words = SongMatcher.normalized(song.title)
            let found = try? await client.search(words.isEmpty ? song.title : words, artistCount: 0, albumCount: 0, songCount: 40)
            return SongMatcher.match(song, in: found?.song ?? [])
        }
        return ImportCenter(importer: ImporterClient(credentials: client.credentials), services: services)
    }
}
