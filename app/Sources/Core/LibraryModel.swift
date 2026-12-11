import Foundation
import Observation

/// Playlists and favorites, shared by every screen so a change shows up everywhere at once.
@MainActor
@Observable
final class LibraryModel {
    /// Songs waiting for the user to pick a playlist (shows the "Ajouter à une playlist" sheet).
    struct PendingAddition: Identifiable {
        let id = UUID()
        let songs: @Sendable () async throws -> [Song]
    }

    /// Songs waiting for the user to confirm deleting their files from the server.
    struct PendingDeletion: Identifiable {
        let id = UUID()
        let title: String
        let songs: @Sendable () async throws -> [Song]
    }

    let client: SubsonicClient

    /// Nil until loaded.
    private(set) var playlists: [Playlist]?
    private(set) var starred: Starred?
    private(set) var favoriteSongIDs: Set<String> = []
    private(set) var favoriteAlbumIDs: Set<String> = []

    var pendingAddition: PendingAddition?
    var pendingDeletion: PendingDeletion?
    /// The song whose "inspired by" playlists are being shown.
    var pendingInspiration: Song?
    /// Goes up each time files are deleted from the server, so screens showing the library can reload.
    private(set) var serverRevision = 0
    /// A failed change, shown in an alert.
    var errorMessage: String?

    init(client: SubsonicClient) {
        self.client = client
    }

    var editablePlaylists: [Playlist] { (playlists ?? []).filter(\.isEditable) }

    // MARK: - Loading

    func loadPlaylists() async throws {
        playlists = try await client.playlists()
    }

    func loadFavorites() async throws {
        let starred = try await client.starred()
        self.starred = starred
        favoriteSongIDs = Set((starred.song ?? []).map(\.id))
        favoriteAlbumIDs = Set((starred.album ?? []).map(\.id))
    }

    // MARK: - Favorites

    func isFavorite(_ song: Song) -> Bool { favoriteSongIDs.contains(song.id) }
    func isFavorite(_ album: Album) -> Bool { favoriteAlbumIDs.contains(album.id) }

    func toggleFavorite(_ song: Song) async {
        let isFavorite = !favoriteSongIDs.contains(song.id)
        let previous = starred
        // Change the heart (and the Favoris list) right away, and undo it if the server refuses.
        favoriteSongIDs.formSymmetricDifference([song.id])
        if !isFavorite { starred?.song?.removeAll { $0.id == song.id } }
        await setFavorite(.song(song.id), isFavorite) {
            self.favoriteSongIDs.formSymmetricDifference([song.id])
            self.starred = previous
        }
    }

    func toggleFavorite(_ album: Album) async {
        let isFavorite = !favoriteAlbumIDs.contains(album.id)
        let previous = starred
        favoriteAlbumIDs.formSymmetricDifference([album.id])
        if !isFavorite { starred?.album?.removeAll { $0.id == album.id } }
        await setFavorite(.album(album.id), isFavorite) {
            self.favoriteAlbumIDs.formSymmetricDifference([album.id])
            self.starred = previous
        }
    }

    private func setFavorite(_ item: SubsonicClient.FavoriteItem, _ isFavorite: Bool, undo: () -> Void) async {
        do {
            try await client.setFavorite(item, isFavorite)
        } catch {
            undo()
            report(error)
            return
        }
        try? await loadFavorites()
    }

    // MARK: - Playlists

    /// - Returns: the new playlist, or nil if it failed (the error is reported).
    @discardableResult
    func createPlaylist(name: String, songs: [Song] = []) async -> Playlist? {
        await change { try await self.client.createPlaylist(name: name, songIDs: songs.map(\.id)) }
    }

    func add(_ songs: [Song], to playlist: Playlist) async -> Bool {
        await change { try await self.client.updatePlaylist(id: playlist.id, adding: songs.map(\.id)) } != nil
    }

    func rename(_ playlist: Playlist, to name: String) async -> Bool {
        await change { try await self.client.updatePlaylist(id: playlist.id, name: name) } != nil
    }

    func remove(songsAt offsets: IndexSet, from playlist: Playlist) async -> Bool {
        await change { try await self.client.updatePlaylist(id: playlist.id, removingIndexes: Array(offsets)) } != nil
    }

    func reorder(_ playlist: Playlist, to songs: [Song]) async -> Bool {
        await change { try await self.client.reorderPlaylist(id: playlist.id, songIDs: songs.map(\.id)) } != nil
    }

    func delete(_ playlist: Playlist) async -> Bool {
        await change { try await self.client.deletePlaylist(id: playlist.id) } != nil
    }

    /// Deletes the files from the server's music folder (administrators only). Returns the ids that are gone.
    func deleteFromServer(_ deletion: PendingDeletion, importer: ImporterClient? = nil) async -> [String] {
        do {
            let ids = try await deletion.songs().map(\.id)
            let importer = importer ?? ImporterClient(credentials: client.credentials)
            let result = try await importer.deleteSongs(ids: ids)
            if !result.missing.isEmpty {
                errorMessage = result.deleted.isEmpty
                    ? "Le fichier est introuvable sur le serveur : il a peut-être déjà été supprimé."
                    : "\(result.missing.count) titre(s) introuvable(s) sur le serveur."
            }
            if !result.deleted.isEmpty { serverRevision += 1 }
            try? await loadPlaylists()
            try? await loadFavorites()
            return result.deleted
        } catch {
            report(error)
            return []
        }
    }

    /// Runs a change on the server, then reloads the playlists so counts and covers are current.
    private func change<Result>(_ operation: () async throws -> Result) async -> Result? {
        do {
            let result = try await operation()
            try? await loadPlaylists()
            return result
        } catch {
            report(error)
            return nil
        }
    }

    private func report(_ error: Error) {
        guard !(error is CancellationError) else { return }
        errorMessage = error.localizedDescription
    }
}
