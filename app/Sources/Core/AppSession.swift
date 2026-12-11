import Foundation
import Observation

/// Who is logged in. `client` is nil until a server has accepted the credentials.
@MainActor
@Observable
final class AppSession {
    private(set) var client: SubsonicClient?
    /// Set with `client`.
    private(set) var downloads: DownloadStore?
    let player: PlayerModel

    private let store: any CredentialStore
    private let makeClient: (Credentials) -> SubsonicClient
    private let makeDownloads: (SubsonicClient) -> DownloadStore?

    init(
        store: any CredentialStore = KeychainCredentialStore(),
        player: PlayerModel = PlayerModel(),
        makeClient: @escaping (Credentials) -> SubsonicClient = { SubsonicClient(credentials: $0) },
        makeDownloads: @escaping (SubsonicClient) -> DownloadStore? = { DownloadStore(client: $0) }
    ) {
        self.store = store
        self.player = player
        self.makeClient = makeClient
        self.makeDownloads = makeDownloads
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
        store.clear()
        client = nil
        CoverArtCache.shared.removeAll()
    }

    private func connect(_ client: SubsonicClient) {
        player.client = client
        // YouTube Music previews play from the import service's stream while the import runs.
        let importer = ImporterClient(credentials: client.credentials)
        player.previewStream = { song in importer.streamURL(for: song) }
        let downloads = makeDownloads(client)
        self.downloads = downloads
        player.localFile = { [weak downloads] song in downloads?.localURL(for: song.id) }
    }
}
