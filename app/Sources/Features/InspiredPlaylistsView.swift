import SwiftUI

/// "Inspiré de ce titre": playlists made up from one song, to play or keep.
struct InspiredPlaylistsSheet: View {
    let client: SubsonicClient
    let seed: Song

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            LoadingView { [client, seed] in
                try await InspiredPlaylists.suggestions(for: seed, client: client)
            } content: { suggestions in
                List {
                    Section {
                        if suggestions.isEmpty {
                            Text("La bibliothèque n’a pas assez de titres proches de « \(seed.title) ».")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(suggestions) { suggestion in
                            NavigationLink(value: suggestion) {
                                SuggestionRow(client: client, suggestion: suggestion)
                            }
                        }
                    } header: {
                        SeedHeader(client: client, seed: seed)
                    }
                    YouTubeRadioSection(client: client, seed: seed, known: suggestions.flatMap(\.songs))
                }
                .listStyle(.plain)
            }
            .navigationTitle("Inspiré de ce titre")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: PlaylistSuggestion.self) { SuggestionDetailView(client: client, suggestion: $0) }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("OK") { dismiss() } }
            }
        }
        .libraryErrorAlert()
    }
}

private struct SeedHeader: View {
    let client: SubsonicClient
    let seed: Song

    var body: some View {
        HStack(spacing: 12) {
            CoverArtView(client: client, id: seed.coverArt, size: 150)
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 4))
            VStack(alignment: .leading, spacing: 2) {
                Text(seed.title).font(.headline).foregroundStyle(.primary).lineLimit(1)
                Text(seed.artist ?? "").font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .textCase(nil)
        .padding(.bottom, 8)
    }
}

private struct SuggestionRow: View {
    let client: SubsonicClient
    let suggestion: PlaylistSuggestion

    var body: some View {
        HStack(spacing: 12) {
            CoverArtView(client: client, id: suggestion.coverArt, size: 150, placeholder: suggestion.symbol)
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: suggestion.symbol)
                        .font(.caption2)
                        .padding(4)
                        .background(.black.opacity(0.7), in: Circle())
                        .padding(3)
                }
            VStack(alignment: .leading, spacing: 2) {
                Text(suggestion.title).lineLimit(1)
                Text(suggestion.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }
}

struct SuggestionDetailView: View {
    let client: SubsonicClient
    let suggestion: PlaylistSuggestion

    @Environment(PlayerModel.self) private var player
    @Environment(LibraryModel.self) private var library
    @State private var isSaving = false
    @State private var isSaved = false

    var body: some View {
        List {
            DetailHeader(
                client: client,
                coverArt: suggestion.coverArt,
                title: suggestion.title,
                subtitle: suggestion.summary,
                songs: suggestion.songs,
                placeholder: suggestion.symbol
            )
            ForEach(Array(suggestion.songs.enumerated()), id: \.offset) { index, song in
                Button { player.play(suggestion.songs, startingAt: index) } label: {
                    SongRow(client: client, song: song, isCurrent: player.current?.id == song.id, showsDuration: true)
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("Lire ensuite", systemImage: "text.line.first.and.arrowtriangle.forward") { player.playNext([song]) }
                    Button("Ajouter à la file d’attente", systemImage: "text.line.last.and.arrowtriangle.forward") {
                        player.addToQueue([song])
                    }
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle(suggestion.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button(isSaved ? "Playlist enregistrée" : "Enregistrer comme playlist", systemImage: isSaved ? "checkmark.circle.fill" : "plus.circle") {
                save()
            }
            .disabled(isSaving || isSaved)
        }
    }

    private func save() {
        isSaving = true
        Task {
            defer { isSaving = false }
            isSaved = await library.createPlaylist(name: suggestion.title, songs: suggestion.songs) != nil
        }
    }
}

// MARK: - YouTube Music radio

/// Songs YouTube Music plays after this one. Loaded on its own, since it asks the web and the library
/// suggestions above should not wait for it.
private struct YouTubeRadioSection: View {
    enum Phase {
        case loading
        case loaded([YouTubeSong])
        case failed(String)
    }

    let client: SubsonicClient
    let seed: Song
    /// Songs of the library already at hand, to tell which radio songs are in it.
    let known: [Song]

    @Environment(PlayerModel.self) private var player
    @Environment(ImportCenter.self) private var imports
    @State private var phase = Phase.loading

    var body: some View {
        Section {
            switch phase {
            case .loading:
                Text("Recherche sur YouTube Music…").foregroundStyle(.secondary)
            case .failed(let message):
                HStack {
                    Label(message, systemImage: "wifi.exclamationmark")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Réessayer") { Task { await load() } }.buttonStyle(.bordered)
                }
            case .loaded(let songs):
                if songs.isEmpty {
                    Text("YouTube Music n’a rien proposé.").foregroundStyle(.secondary)
                }
                ForEach(songs) { song in
                    let status = status(of: song)
                    YouTubeSongRow(
                        song: song,
                        status: status,
                        isPlaying: isPlaying(song, status),
                        onPlay: { play(song, status) },
                        onAdd: { imports.importSong(song) }
                    )
                    .contextMenu { menu(song, status) }
                }
            }
        } header: {
            HStack(spacing: 8) {
                Label("Radio YouTube Music", systemImage: "play.rectangle")
                if case .loading = phase { ProgressView().controlSize(.small) }
            }
            .textCase(nil)
            .font(.subheadline)
        } footer: {
            if case .loaded(let songs) = phase, !songs.isEmpty {
                Text("Toucher un titre pour l’écouter : il s’ajoute aussi à la bibliothèque. \u{2295} l’ajoute sans l’écouter.")
            }
        }
        .task { if case .loading = phase { await load() } }
    }

    private func load() async {
        phase = .loading
        let services = YouTubeRadio.Services.live(importer: ImporterClient(credentials: client.credentials))
        do {
            phase = .loaded(try await YouTubeRadio.songs(for: seed, services: services))
        } catch is CancellationError {
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    // MARK: Same behavior as the search results

    private func status(of song: YouTubeSong) -> YouTubeSongRow.Status {
        switch imports.state(of: song) {
        case .done(let found?): return .inLibrary(found)
        case .preparing, .uploading: return .importing
        case .failed(let message): return .failed(message)
        case .done(nil): return .added
        case nil: return SongMatcher.match(song, in: known + imports.recentSongs).map(YouTubeSongRow.Status.inLibrary) ?? .new
        }
    }

    private func isPlaying(_ song: YouTubeSong, _ status: YouTubeSongRow.Status) -> Bool {
        guard let current = player.current?.id else { return false }
        if case .inLibrary(let found) = status, found.id == current { return true }
        return current == ImporterClient.previewSong(song).id
    }

    private func play(_ song: YouTubeSong, _ status: YouTubeSongRow.Status) {
        if case .inLibrary(let found) = status { return player.playNow(found) }
        Task {
            // A failure is shown on the row.
            guard let preview = try? await imports.previewSong(for: song) else { return }
            player.playNow(preview)
            imports.importSong(song)
        }
    }

    @ViewBuilder
    private func menu(_ song: YouTubeSong, _ status: YouTubeSongRow.Status) -> some View {
        Button("Lire", systemImage: "play") { play(song, status) }
        switch status {
        case .new, .failed:
            Button("Ajouter à la bibliothèque", systemImage: "plus.circle") { imports.importSong(song) }
        case .importing, .added, .inLibrary:
            EmptyView()
        }
    }
}
