import SwiftUI

struct HomeView: View {
    struct Shelf: Identifiable, Sendable {
        let title: String
        let albums: [Album]
        var id: String { title }
    }

    let client: SubsonicClient

    var body: some View {
        NavigationStack {
            LoadingView { [client] in
                try await Self.shelves(client)
            } content: { shelves in
                if shelves.isEmpty {
                    ContentUnavailableView("Aucun album", systemImage: "square.stack")
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 28) {
                            ForEach(shelves) { shelf in
                                VStack(alignment: .leading, spacing: 12) {
                                    Text(shelf.title)
                                        .font(.title2.bold())
                                        .padding(.horizontal)
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        LazyHStack(alignment: .top, spacing: 14) {
                                            ForEach(shelf.albums) { album in
                                                AlbumCard(client: client, album: album).frame(width: 140)
                                            }
                                        }
                                        .padding(.horizontal)
                                    }
                                }
                            }
                        }
                        .padding(.vertical)
                    }
                }
            }
            .navigationTitle("Accueil")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Image("Logo")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 30, height: 30)
                        .accessibilityHidden(true)
                }
            }
            .libraryDestinations(client: client)
        }
    }

    /// The four rows, loaded together. Empty rows are left out (nothing played yet, for example).
    static func shelves(_ client: SubsonicClient) async throws -> [Shelf] {
        async let recent = client.albums(.recent)
        async let newest = client.albums(.newest)
        async let frequent = client.albums(.frequent)
        async let random = client.albums(.random)
        return try await [
            Shelf(title: "Écoutés récemment", albums: recent),
            Shelf(title: "Ajoutés récemment", albums: newest),
            Shelf(title: "Les plus écoutés", albums: frequent),
            Shelf(title: "Au hasard", albums: random),
        ].filter { !$0.albums.isEmpty }
    }
}
