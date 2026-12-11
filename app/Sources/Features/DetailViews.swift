import SwiftUI

struct AlbumDetailView: View {
    let client: SubsonicClient
    let album: Album

    @Environment(PlayerModel.self) private var player
    @Environment(LibraryModel.self) private var library
    @Environment(DownloadStore.self) private var downloads

    var body: some View {
        LoadingView { [client, id = album.id, offline = downloads.offlineAlbum(id: album.id)] in
            do {
                return try await client.album(id: id)
            } catch let error as SubsonicError where error == .unreachable {
                // Downloaded: still browsable with no network.
                guard let offline else { throw error }
                return offline
            }
        } content: { detail in
            let songs = detail.song ?? []
            List {
                DetailHeader(
                    client: client,
                    coverArt: detail.coverArt,
                    title: detail.name,
                    subtitle: [detail.artist, detail.year.map(String.init)].compactMap { $0 }.joined(separator: " · "),
                    songs: songs
                )

                ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                    Button { player.play(songs, startingAt: index) } label: {
                        TrackRow(song: song, isCurrent: player.current?.id == song.id)
                    }
                    .buttonStyle(.plain)
                    .contextMenu { ItemMenu(client: client, item: .song(song)) }
                }
            }
            .listStyle(.plain)
        }
        .navigationTitle(album.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            CollectionDownloadButton(kind: .album, itemID: album.id) { await downloads.download(album: album) }
            Button(
                library.isFavorite(album) ? "Retirer des favoris" : "Ajouter aux favoris",
                systemImage: library.isFavorite(album) ? "heart.fill" : "heart"
            ) {
                Task { await library.toggleFavorite(album) }
            }
        }
    }
}

/// Cover, title and play buttons at the top of an album or playlist.
struct DetailHeader: View {
    let client: SubsonicClient
    let coverArt: String?
    let title: String
    let subtitle: String
    let songs: [Song]
    var placeholder = "music.note"

    var body: some View {
        VStack(spacing: 8) {
            CoverArtView(client: client, id: coverArt, size: 600, placeholder: placeholder)
                .frame(maxWidth: 240)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            Text(title)
                .font(.title2.bold())
                .multilineTextAlignment(.center)
            Text(subtitle)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            PlayButtons(songs: songs)
                .padding(.top, 8)
        }
        .frame(maxWidth: .infinity)
        .listRowSeparator(.hidden)
        // Not part of the editable song list.
        .moveDisabled(true)
        .deleteDisabled(true)
    }
}

private struct TrackRow: View {
    let song: Song
    let isCurrent: Bool

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if isCurrent {
                    Image(systemName: "speaker.wave.2.fill").foregroundStyle(Theme.accent)
                } else {
                    Text(song.track.map(String.init) ?? "").foregroundStyle(.secondary)
                }
            }
            .monospacedDigit()
            .frame(width: 24)
            Text(song.title)
                .foregroundStyle(isCurrent ? Theme.accent : .primary)
                .lineLimit(1)
            Spacer()
            DownloadBadge(songID: song.id)
            Text(song.formattedDuration)
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
    }
}

struct ArtistDetailView: View {
    let client: SubsonicClient
    let artist: Artist

    var body: some View {
        LoadingView { [client, id = artist.id] in
            try await client.artist(id: id)
        } content: { detail in
            ScrollView { AlbumGrid(client: client, albums: detail.album ?? []) }
        }
        .navigationTitle(artist.name)
    }
}
