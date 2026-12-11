import SwiftUI

/// The Playlists section of the library.
struct PlaylistList: View {
    let client: SubsonicClient

    @Environment(LibraryModel.self) private var library
    @State private var errorMessage: String?
    @State private var deleting: Playlist?

    var body: some View {
        Group {
            if let playlists = library.playlists {
                if playlists.isEmpty {
                    ContentUnavailableView(
                        "Aucune playlist",
                        systemImage: "music.note.list",
                        description: Text("Touchez + pour en créer une. Toute la famille la verra.")
                    )
                } else {
                    List {
                        ForEach(playlists) { playlist in
                            NavigationLink(value: playlist) {
                                PlaylistRow(client: client, playlist: playlist)
                            }
                            // No .destructive role: the row must stay if the confirmation is cancelled.
                            .swipeActions(allowsFullSwipe: false) {
                                if playlist.isEditable {
                                    Button("Supprimer", systemImage: "trash") { deleting = playlist }
                                        .tint(.red)
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            } else if let errorMessage {
                LoadFailedView(message: errorMessage, retry: load)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .refreshable { await load() }
        .task { await load() }
        .confirmDeletion(of: $deleting)
    }

    private func load() async {
        do {
            try await library.loadPlaylists()
            errorMessage = nil
        } catch is CancellationError {
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

struct PlaylistDetailView: View {
    let client: SubsonicClient
    let playlist: Playlist

    @Environment(PlayerModel.self) private var player
    @Environment(LibraryModel.self) private var library
    @Environment(DownloadStore.self) private var downloads
    @Environment(\.dismiss) private var dismiss
    @State private var songs: [Song]?
    @State private var errorMessage: String?
    @State private var isRenaming = false
    @State private var newName = ""
    @State private var deleting: Playlist?

    /// The latest name and counts, after edits made here or elsewhere.
    private var current: Playlist {
        library.playlists?.first { $0.id == playlist.id } ?? playlist
    }

    var body: some View {
        Group {
            if let songs {
                list(songs)
            } else if let errorMessage {
                LoadFailedView(message: errorMessage, retry: load)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(current.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                CollectionDownloadButton(kind: .playlist, itemID: playlist.id) { await downloads.download(playlist: current) }
            }
            if current.isEditable, songs != nil {
                ToolbarItem(placement: .primaryAction) { EditButton() }
                ToolbarItem(placement: .primaryAction) {
                    Menu("Options", systemImage: "ellipsis.circle") {
                        Button("Renommer", systemImage: "pencil") {
                            newName = current.name
                            isRenaming = true
                        }
                        Button("Supprimer la playlist", systemImage: "trash", role: .destructive) { deleting = current }
                    }
                }
            }
        }
        .playlistNameAlert("Renommer la playlist", isPresented: $isRenaming, name: $newName, action: "Renommer") { name in
            Task { _ = await library.rename(current, to: name) }
        }
        .confirmDeletion(of: $deleting) { dismiss() }
        .task { await load() }
    }

    private func list(_ songs: [Song]) -> some View {
        List {
            DetailHeader(
                client: client,
                coverArt: current.coverArt,
                title: current.name,
                subtitle: current.isEditable ? current.summary : "\(current.summary) · par \(current.owner ?? "?")",
                songs: songs,
                placeholder: "music.note.list"
            )
            if songs.isEmpty {
                Text("Cette playlist est vide. Maintenez un titre ou un album appuyé, puis choisissez « Ajouter à une playlist ».")
                    .foregroundStyle(.secondary)
                    .listRowSeparator(.hidden)
            }
            // The same song can appear twice, so rows are identified by position.
            ForEach(Array(songs.enumerated()), id: \.offset) { index, song in
                Button { player.play(songs, startingAt: index) } label: {
                    SongRow(client: client, song: song, isCurrent: player.current?.id == song.id, showsDuration: true)
                }
                .buttonStyle(.plain)
                .contextMenu { ItemMenu(client: client, item: .song(song)) }
            }
            .onMove(perform: current.isEditable ? { move(from: $0, to: $1) } as (IndexSet, Int) -> Void : nil)
            .onDelete(perform: current.isEditable ? { remove(at: $0) } as (IndexSet) -> Void : nil)
        }
        .listStyle(.plain)
        .refreshable { await load() }
    }

    private func load() async {
        do {
            songs = try await client.playlist(id: playlist.id).entry ?? []
            errorMessage = nil
        } catch is CancellationError {
        } catch let error as SubsonicError where error == .unreachable && downloads.offlinePlaylist(id: playlist.id) != nil {
            // Downloaded: still browsable with no network.
            songs = downloads.offlinePlaylist(id: playlist.id)?.entry ?? []
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func move(from source: IndexSet, to destination: Int) {
        guard var reordered = songs else { return }
        reordered.move(fromOffsets: source, toOffset: destination)
        songs = reordered
        Task { if !(await library.reorder(current, to: reordered)) { await load() } }
    }

    private func remove(at offsets: IndexSet) {
        songs?.remove(atOffsets: offsets)
        Task { if !(await library.remove(songsAt: offsets, from: current)) { await load() } }
    }
}

extension View {
    /// Asks before deleting a playlist, then deletes it.
    func confirmDeletion(of playlist: Binding<Playlist?>, then done: @escaping () -> Void = {}) -> some View {
        modifier(ConfirmPlaylistDeletion(playlist: playlist, done: done))
    }
}

private struct ConfirmPlaylistDeletion: ViewModifier {
    @Binding var playlist: Playlist?
    let done: () -> Void

    @Environment(LibraryModel.self) private var library

    func body(content: Content) -> some View {
        content.confirmationDialog(
            "Supprimer « \(playlist?.name ?? "") » ?",
            isPresented: Binding(get: { playlist != nil }, set: { if !$0 { playlist = nil } }),
            titleVisibility: .visible,
            presenting: playlist
        ) { playlist in
            Button("Supprimer la playlist", role: .destructive) {
                Task { if await library.delete(playlist) { done() } }
            }
        } message: { _ in
            Text("Elle disparaîtra pour toute la famille.")
        }
    }
}
