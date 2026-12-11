import SwiftUI

struct MainTabView: View {
    enum Tab { case home, search, library }

    let client: SubsonicClient
    let downloads: DownloadStore
    let imports: ImportCenter
    @Environment(PlayerModel.self) private var player
    @Environment(\.scenePhase) private var scenePhase
    @State private var library: LibraryModel
    @State private var selection = Tab.home
    @State private var isShowingPlayer = false

    init(client: SubsonicClient, downloads: DownloadStore, imports: ImportCenter) {
        self.client = client
        self.downloads = downloads
        self.imports = imports
        _library = State(initialValue: LibraryModel(client: client))
    }

    /// Room left under each tab's content for the mini player.
    private var miniPlayerInset: CGFloat { player.current == nil ? 0 : 64 }

    var body: some View {
        @Bindable var library = library
        tabs
            .sheet(isPresented: $isShowingPlayer) {
                NowPlayingView(client: client)
                    .presentationDragIndicator(.visible)
            }
            .sheet(item: $library.pendingAddition) { AddToPlaylistSheet(songs: $0.songs) }
            .sheet(item: $library.pendingInspiration) { InspiredPlaylistsSheet(client: client, seed: $0) }
            .confirmationDialog(
                "Supprimer du serveur ?",
                isPresented: Binding(get: { library.pendingDeletion != nil }, set: { if !$0 { library.pendingDeletion = nil } }),
                titleVisibility: .visible,
                presenting: library.pendingDeletion
            ) { deletion in
                Button("Supprimer « \(deletion.title) »", role: .destructive) {
                    Task {
                        let removed = await library.deleteFromServer(deletion)
                        for id in removed where downloads.isSingle(id) { downloads.removeSingle(id) }
                        imports.forget(librarySongIDs: removed)
                        player.removeSongs(ids: removed)
                    }
                }
            } message: { deletion in
                Text("Le fichier sera effacé du serveur pour toute la famille. Cette action est définitive.")
            }
            .libraryErrorAlert()
            .alert("Téléchargement impossible", isPresented: Binding(
                get: { downloads.errorMessage != nil }, set: { if !$0 { downloads.errorMessage = nil } }
            )) {
                Button("OK") {}
            } message: {
                Text(downloads.errorMessage ?? "")
            }
            .environment(library)
            .environment(downloads)
            .environment(imports)
            // For the hearts; the favorites screen reloads on its own.
            .task { try? await library.loadFavorites() }
            // Downloaded playlists pick up songs added since last time.
            .task { await downloads.sync() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { Task { await downloads.sync() } }
            }
    }

    @ViewBuilder
    private var tabs: some View {
        if #available(iOS 26.1, *) {
            tabView(inset: 0)
                .tabViewBottomAccessory(isEnabled: player.current != nil) {
                    MiniPlayer(client: client) { isShowingPlayer = true }
                }
        } else {
            tabView(inset: miniPlayerInset)
                .overlay(alignment: .bottom) {
                    if player.current != nil {
                        MiniPlayer(client: client) { isShowingPlayer = true }
                            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            // Solid strip so album art scrolling underneath doesn't show around the player.
                            .background(Color.black)
                            // Height of the tab bar.
                            .padding(.bottom, 49)
                    }
                }
        }
    }

    private func tabView(inset: CGFloat) -> some View {
        TabView(selection: $selection) {
            HomeView(client: client)
                .tabContent(inset: inset)
                .tabItem { Label("Accueil", systemImage: "house") }
                .tag(Tab.home)
            SearchView(client: client, downloads: downloads)
                .tabContent(inset: inset)
                .tabItem { Label("Rechercher", systemImage: "magnifyingglass") }
                .tag(Tab.search)
            LibraryView(client: client)
                .tabContent(inset: inset)
                .tabItem { Label("Bibliothèque", systemImage: "square.stack") }
                .tag(Tab.library)
        }
    }
}

private extension View {
    func tabContent(inset: CGFloat) -> some View {
        safeAreaPadding(.bottom, inset)
            // The translucent bar let album art show through, and stayed fully transparent on screens
            // where the scroll view is not the root view (the Albums grid under its picker).
            .toolbarBackground(Color.black, for: .tabBar)
            .toolbarBackground(.visible, for: .tabBar)
    }
}
