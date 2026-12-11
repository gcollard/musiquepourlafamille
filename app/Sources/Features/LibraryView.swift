import SwiftUI

struct LibraryView: View {
    private enum Section: String, CaseIterable {
        case playlists = "Playlists"
        case favorites = "Favoris"
        case albums = "Albums"
        case artists = "Artistes"
        case downloads = "Téléchargés"
    }

    let client: SubsonicClient

    @Environment(AppSession.self) private var session
    @Environment(LibraryModel.self) private var library
    @AppStorage("librarySection") private var section = Section.albums
    @State private var isShowingSettings = false
    @State private var isNamingPlaylist = false
    @State private var newPlaylistName = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Chips rather than a segmented picker: five sections don't fit across.
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Section.allCases, id: \.self) { choice in
                            Button { section = choice } label: {
                                Text(choice.rawValue)
                                    .font(.subheadline.weight(.medium))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 7)
                                    .foregroundStyle(section == choice ? .black : .primary)
                                    .background(section == choice ? Theme.accent : Theme.surface, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(section == choice ? .isSelected : [])
                        }
                    }
                    .padding(.horizontal)
                }
                .padding(.vertical, 8)

                switch section {
                case .playlists: PlaylistList(client: client)
                case .favorites: FavoritesList(client: client)
                case .albums: albums
                case .artists: artists
                case .downloads: DownloadsList(client: client)
                }
            }
            .navigationTitle("Bibliothèque")
            .toolbar {
                if section == .playlists {
                    Button("Nouvelle playlist", systemImage: "plus") {
                        newPlaylistName = ""
                        isNamingPlaylist = true
                    }
                }
                Button("Réglages", systemImage: "gearshape") { isShowingSettings = true }
            }
            .playlistNameAlert("Nouvelle playlist", isPresented: $isNamingPlaylist, name: $newPlaylistName, action: "Créer") { name in
                Task { await library.createPlaylist(name: name) }
            }
            .libraryDestinations(client: client)
            .sheet(isPresented: $isShowingSettings) {
                SettingsView(client: client, logOut: session.logOut)
            }
        }
    }

    private var albums: some View {
        LoadingView { [client] in
            try await client.albums()
        } content: { albums in
            if albums.isEmpty {
                ContentUnavailableView("Aucun album", systemImage: "square.stack")
            } else {
                ScrollView { AlbumGrid(client: client, albums: albums) }
            }
        }
    }

    private var artists: some View {
        LoadingView { [client] in
            try await client.artists()
        } content: { indexes in
            if indexes.isEmpty {
                ContentUnavailableView("Aucun artiste", systemImage: "music.mic")
            } else {
                ArtistList(client: client, indexes: indexes)
            }
        }
    }
}

struct AlbumGrid: View {
    let client: SubsonicClient
    let albums: [Album]

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 16, alignment: .top)], spacing: 20) {
            ForEach(albums) { AlbumCard(client: client, album: $0) }
        }
        .padding()
    }
}

private struct ArtistList: View {
    let client: SubsonicClient
    let indexes: [ArtistIndex]

    var body: some View {
        List {
            ForEach(indexes) { index in
                SwiftUI.Section(index.name) {
                    ForEach(index.artist) { artist in
                        NavigationLink(value: artist) {
                            HStack(spacing: 12) {
                                CoverArtView(client: client, id: artist.coverArt, size: 150, placeholder: "music.mic")
                                    .frame(width: 48, height: 48)
                                    .clipShape(Circle())
                                Text(artist.name)
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
    }
}

private struct SettingsView: View {
    let client: SubsonicClient
    let logOut: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var isConfirmingLogOut = false
    @AppStorage(StreamingQuality.cellularBitRateKey) private var cellularBitRate = StreamingQuality.defaultBitRate

    var body: some View {
        NavigationStack {
            Form {
                Section("Serveur") {
                    LabeledContent("Adresse", value: client.credentials.serverURL.absoluteString)
                    LabeledContent("Utilisateur", value: client.credentials.username)
                }
                Section {
                    Picker("Qualité en données mobiles", selection: $cellularBitRate) {
                        ForEach(StreamingQuality.choices, id: \.self) { Text("\($0) kbit/s") }
                    }
                } header: {
                    Text("Lecture")
                } footer: {
                    Text("En Wi-Fi, la musique est lue dans sa qualité d’origine. Plus la qualité est basse, moins vous consommez de données.")
                }
                DownloadSettingsSection()
                Section {
                    Button("Se déconnecter", role: .destructive) { isConfirmingLogOut = true }
                }
            }
            .navigationTitle("Réglages")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("OK") { dismiss() }
            }
            .confirmationDialog("Se déconnecter du serveur ?", isPresented: $isConfirmingLogOut, titleVisibility: .visible) {
                Button("Se déconnecter", role: .destructive, action: logOut)
            } message: {
                Text("Les titres téléchargés seront supprimés de cet iPhone.")
            }
        }
    }
}
