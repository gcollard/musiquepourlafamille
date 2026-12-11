import SwiftUI

/// The Favoris section of the library: starred songs, then starred albums.
struct FavoritesList: View {
    let client: SubsonicClient

    @Environment(PlayerModel.self) private var player
    @Environment(LibraryModel.self) private var library
    @State private var errorMessage: String?

    var body: some View {
        Group {
            if let starred = library.starred {
                let songs = starred.song ?? []
                let albums = starred.album ?? []
                if songs.isEmpty && albums.isEmpty {
                    ContentUnavailableView(
                        "Aucun favori",
                        systemImage: "heart",
                        description: Text("Touchez ♡ dans le lecteur, ou maintenez un titre ou un album appuyé.")
                    )
                } else {
                    List {
                        if !songs.isEmpty {
                            Section {
                                PlayButtons(songs: songs)
                                    .listRowSeparator(.hidden)
                                ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                                    Button { player.play(songs, startingAt: index) } label: {
                                        SongRow(client: client, song: song, isCurrent: player.current?.id == song.id, showsDuration: true)
                                    }
                                    .buttonStyle(.plain)
                                    .contextMenu { ItemMenu(client: client, item: .song(song)) }
                                    // No .destructive role: SwiftUI would remove the row before our data
                                    // changes, and UIKit crashes on the mismatch.
                                    .swipeActions {
                                        Button("Retirer", systemImage: "heart.slash") {
                                            Task { await library.toggleFavorite(song) }
                                        }
                                        .tint(.red)
                                    }
                                }
                            } header: {
                                Text("Titres")
                            }
                        }
                        if !albums.isEmpty {
                            Section("Albums") {
                                ForEach(albums) { album in
                                    NavigationLink(value: album) {
                                        HStack(spacing: 12) {
                                            CoverArtView(client: client, id: album.coverArt, size: 150)
                                                .frame(width: 56, height: 56)
                                                .clipShape(RoundedRectangle(cornerRadius: 6))
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(album.name).lineLimit(1)
                                                Text(album.artist ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                            }
                                        }
                                    }
                                    .contextMenu { ItemMenu(client: client, item: .album(album)) }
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
    }

    private func load() async {
        do {
            try await library.loadFavorites()
            errorMessage = nil
        } catch is CancellationError {
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
