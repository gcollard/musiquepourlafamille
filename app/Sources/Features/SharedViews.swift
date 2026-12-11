import SwiftUI

// MARK: - Navigation

extension View {
    /// Album, artist and playlist screens, for any NavigationStack in the app.
    func libraryDestinations(client: SubsonicClient) -> some View {
        navigationDestination(for: Album.self) { AlbumDetailView(client: client, album: $0) }
            .navigationDestination(for: Artist.self) { ArtistDetailView(client: client, artist: $0) }
            .navigationDestination(for: Playlist.self) { PlaylistDetailView(client: client, playlist: $0) }
    }

    /// Shows changes to playlists or favorites that the server refused.
    func libraryErrorAlert() -> some View {
        modifier(LibraryErrorAlert())
    }
}

private struct LibraryErrorAlert: ViewModifier {
    @Environment(LibraryModel.self) private var library

    func body(content: Content) -> some View {
        content.alert(
            "La modification n’a pas pu être enregistrée",
            isPresented: Binding(get: { library.errorMessage != nil }, set: { if !$0 { library.errorMessage = nil } })
        ) {
            Button("OK") {}
        } message: {
            Text(library.errorMessage ?? "")
        }
    }
}

// MARK: - Album cards

struct AlbumCard: View {
    let client: SubsonicClient
    let album: Album

    var body: some View {
        NavigationLink(value: album) {
            VStack(alignment: .leading, spacing: 4) {
                CoverArtView(client: client, id: album.coverArt)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                Text(album.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(album.artist ?? "")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .buttonStyle(.plain)
        .contextMenu { ItemMenu(client: client, item: .album(album)) }
    }
}

// MARK: - Play and shuffle

/// The two big buttons under an album or playlist cover.
struct PlayButtons: View {
    let songs: [Song]

    @Environment(PlayerModel.self) private var player

    var body: some View {
        HStack(spacing: 12) {
            Button { player.play(songs) } label: {
                // Dark text: white on the salmon accent is hard to read.
                Label("Lecture", systemImage: "play.fill")
                    .font(.headline)
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(Theme.accent, in: RoundedRectangle(cornerRadius: 12))
            }
            .buttonStyle(.plain)
            Button { player.play(songs, shuffled: true) } label: {
                Label("Aléatoire", systemImage: "shuffle").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        }
        .disabled(songs.isEmpty)
        .opacity(songs.isEmpty ? 0.5 : 1)
    }
}

// MARK: - Long-press menu

/// Queue, playlist and favorite actions for a song, an album or a list of songs.
struct ItemMenu: View {
    enum Item {
        case song(Song)
        case album(Album)
    }

    let client: SubsonicClient
    let item: Item

    @Environment(PlayerModel.self) private var player
    @Environment(LibraryModel.self) private var library
    @Environment(DownloadStore.self) private var downloads

    private var songs: @Sendable () async throws -> [Song] {
        switch item {
        case .song(let song): { [song] }
        case .album(let album):
            { [client, id = album.id, offline = downloads.offlineAlbum(id: album.id)] in
                do {
                    return try await client.album(id: id).song ?? []
                } catch {
                    guard let songs = offline?.song else { throw error }
                    return songs
                }
            }
        }
    }

    var body: some View {
        Button("Lire ensuite", systemImage: "text.line.first.and.arrowtriangle.forward") {
            Task { if let list = try? await songs() { player.playNext(list) } }
        }
        Button("Ajouter à la file d’attente", systemImage: "text.line.last.and.arrowtriangle.forward") {
            Task { if let list = try? await songs() { player.addToQueue(list) } }
        }
        Button("Ajouter à une playlist…", systemImage: "music.note.list") {
            library.pendingAddition = .init(songs: songs)
        }
        switch item {
        case .song(let song):
            FavoriteButton(isFavorite: library.isFavorite(song)) { await library.toggleFavorite(song) }
            if !ImporterClient.isPreviewID(song.id) {
                Button("Playlists inspirées de ce titre", systemImage: "sparkles") { library.pendingInspiration = song }
            }
            if downloads.isSingle(song.id) {
                Button("Supprimer le téléchargement", systemImage: "trash") { downloads.removeSingle(song.id) }
            } else if downloads.state(of: song.id) == .none {
                Button("Télécharger", systemImage: "arrow.down.circle") { downloads.download(song) }
            }
            Button("Supprimer du serveur…", systemImage: "trash.slash", role: .destructive) {
                library.pendingDeletion = .init(title: song.title, songs: songs)
            }
        case .album(let album):
            FavoriteButton(isFavorite: library.isFavorite(album)) { await library.toggleFavorite(album) }
            if let saved = downloads.collection(.album, album.id) {
                Button("Supprimer le téléchargement", systemImage: "trash") { downloads.removeCollection(id: saved.id) }
            } else {
                Button("Télécharger l’album", systemImage: "arrow.down.circle") {
                    Task { await downloads.download(album: album) }
                }
            }
            Button("Supprimer du serveur…", systemImage: "trash.slash", role: .destructive) {
                library.pendingDeletion = .init(title: album.name, songs: songs)
            }
        }
    }
}

struct FavoriteButton: View {
    let isFavorite: Bool
    let toggle: () async -> Void

    var body: some View {
        Button(isFavorite ? "Retirer des favoris" : "Ajouter aux favoris", systemImage: isFavorite ? "heart.slash" : "heart") {
            Task { await toggle() }
        }
    }
}

// MARK: - Add to a playlist

struct AddToPlaylistSheet: View {
    let songs: @Sendable () async throws -> [Song]

    @Environment(LibraryModel.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var isNaming = false
    @State private var newName = ""
    @State private var isSaving = false

    var body: some View {
        NavigationStack {
            List {
                Button("Nouvelle playlist…", systemImage: "plus") { isNaming = true }
                Section("Mes playlists") {
                    if library.playlists == nil {
                        ProgressView()
                    } else if library.editablePlaylists.isEmpty {
                        Text("Aucune playlist pour l’instant.").foregroundStyle(.secondary)
                    }
                    ForEach(library.editablePlaylists) { playlist in
                        Button { save { await library.add($0, to: playlist) } } label: {
                            PlaylistRow(client: library.client, playlist: playlist)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .disabled(isSaving)
            .overlay { if isSaving { ProgressView() } }
            .navigationTitle("Ajouter à une playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Annuler") { dismiss() } }
            }
            .playlistNameAlert("Nouvelle playlist", isPresented: $isNaming, name: $newName, action: "Créer") { name in
                save { await library.createPlaylist(name: name, songs: $0) != nil }
            }
            .libraryErrorAlert()
            .task { if library.playlists == nil { try? await library.loadPlaylists() } }
        }
    }

    /// Loads the songs, saves them, and closes the sheet if it worked.
    private func save(_ operation: @escaping ([Song]) async -> Bool) {
        isSaving = true
        Task {
            defer { isSaving = false }
            do {
                if await operation(try await songs()) { dismiss() }
            } catch {
                library.errorMessage = error.localizedDescription
            }
        }
    }
}

extension View {
    /// An alert with a text field for a playlist name. Empty names are ignored.
    func playlistNameAlert(
        _ title: String, isPresented: Binding<Bool>, name: Binding<String>, action: String,
        perform: @escaping (String) -> Void
    ) -> some View {
        alert(title, isPresented: isPresented) {
            // Names are often proper nouns ("Les chansons de Zoé"); don't let autocorrect change them.
            TextField("Nom", text: name)
                .autocorrectionDisabled()
            Button("Annuler", role: .cancel) {}
            Button(action) {
                let trimmed = name.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { perform(trimmed) }
            }
        }
    }
}

// MARK: - Rows

struct PlaylistRow: View {
    let client: SubsonicClient
    let playlist: Playlist

    var body: some View {
        HStack(spacing: 12) {
            CoverArtView(client: client, id: playlist.coverArt, size: 150, placeholder: "music.note.list")
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 2) {
                Text(playlist.name).lineLimit(1)
                Text(playlist.isEditable ? playlist.summary : "\(playlist.summary) · \(playlist.owner ?? "")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }
}

/// A song with its cover and artist, for lists that mix albums (playlists, search, favorites).
struct SongRow: View {
    let client: SubsonicClient
    let song: Song
    let isCurrent: Bool
    var showsDuration = false

    var body: some View {
        HStack(spacing: 12) {
            CoverArtView(client: client, id: song.coverArt, size: 150)
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 4))
            VStack(alignment: .leading, spacing: 2) {
                Text(song.title)
                    .foregroundStyle(isCurrent ? Theme.accent : .primary)
                    .lineLimit(1)
                Text(song.artist ?? "")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            DownloadBadge(songID: song.id)
            if showsDuration {
                Text(song.formattedDuration)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
    }
}

/// Error with a retry button, for screens that load from the server.
struct LoadFailedView: View {
    let message: String
    let retry: () async -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Chargement impossible", systemImage: "wifi.exclamationmark")
        } description: {
            if message == SubsonicError.unreachable.errorDescription {
                Text("\(message)\n\nVos téléchargements restent disponibles dans Bibliothèque › Téléchargés.")
            } else {
                Text(message)
            }
        } actions: {
            Button("Réessayer") { Task { await retry() } }
                .buttonStyle(.borderedProminent)
        }
    }
}
