import Foundation

/// Searches YouTube Music straight from the phone, without the server: it speaks
/// the same InnerTube API as the YouTube Music web app (the request below mirrors
/// what ytmusicapi sends). This is what makes the search work when the family's
/// server is unreachable. YouTube changes this API without notice; the server's
/// own search (ytmusicapi) stays as a fallback.
struct YouTubeMusicDirect: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private let transport: Transport

    init(transport: @escaping Transport = { request in
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, response)
    }) {
        self.transport = transport
    }

    // MARK: - Request

    /// The public web key of music.youtube.com, used by every YouTube Music client.
    private static func url(_ method: String) -> URL {
        URL(string: "https://music.youtube.com/youtubei/v1/\(method)?alt=json&key=AIzaSyC9XL3ZjWddXya6X74dJoCTL-WEYFDNX30&prettyPrint=false")!
    }
    /// The "songs" filter, as the web app encodes it.
    private static let songsFilter = "EgWKAQIIAWoMEA4QChADEAQQCRAF"

    /// The web app rotates this version with its releases; a current-looking date keeps the API answering.
    private static let clientVersion: String = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let components = calendar.dateComponents([.year, .month, .day], from: Date())
        return String(format: "1.%04d%02d%02d.01.00", components.year ?? 0, components.month ?? 0, components.day ?? 0)
    }()

    func search(_ query: String) async throws -> [YouTubeSong] {
        let body = RequestBody(context: Self.context, query: query, params: Self.songsFilter)
        let data = try await post("search", body)
        do {
            return Self.songs(in: try JSONDecoder().decode(SearchResponse.self, from: data))
        } catch {
            throw YouTubeDirectError.invalidResponse
        }
    }

    /// The songs YouTube Music plays after this one in its "radio" (the first is the song itself).
    func radio(videoID: String) async throws -> [YouTubeSong] {
        let body = RadioRequestBody(context: Self.context, videoId: videoID, playlistId: "RDAMVM" + videoID)
        let data = try await post("next", body)
        do {
            return Self.songs(in: try JSONDecoder().decode(RadioResponse.self, from: data))
        } catch {
            throw YouTubeDirectError.invalidResponse
        }
    }

    private static let context = RequestContext(
        client: .init(clientName: "WEB_REMIX", clientVersion: clientVersion, hl: "fr"), user: .init()
    )

    private func post(_ method: String, _ body: some Encodable) async throws -> Data {
        var request = URLRequest(url: Self.url(method))
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://music.youtube.com", forHTTPHeaderField: "Origin")
        request.setValue("67", forHTTPHeaderField: "X-YouTube-Client-Name")
        request.setValue(Self.clientVersion, forHTTPHeaderField: "X-YouTube-Client-Version")
        request.httpBody = try JSONEncoder().encode(body)

        let (data, response) = try await transport(request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw YouTubeDirectError.server(http.statusCode)
        }
        return data
    }

    // MARK: - Response parsing

    /// Keeps the song rows of the first shelf (the songs filter answers one shelf).
    private static func songs(in response: SearchResponse) -> [YouTubeSong] {
        let rows = response.contents?
            .tabbedSearchResultsRenderer?
            .tabs?.first?
            .tabRenderer?
            .content?
            .sectionListRenderer?
            .contents?
            .compactMap(\.musicShelfRenderer)
            .first?
            .contents ?? []
        return rows.compactMap { row -> YouTubeSong? in
            let item = row.musicResponsiveListItemRenderer
            guard let videoID = item?.playlistItemData?.videoId
                    ?? item?.overlay?.musicItemThumbnailOverlayRenderer?
                        .content?.musicPlayButtonRenderer?
                        .playNavigationEndpoint?.watchEndpoint?.videoId,
                  let title = item?.flexColumns?.first?
                      .musicResponsiveListItemFlexColumnRenderer?
                      .text?.runs?.compactMap(\.text).joined(), !title.isEmpty
            else { return nil }

            let metadata = parseRuns(item?.flexColumns?.dropFirst().first?
                .musicResponsiveListItemFlexColumnRenderer?.text?.runs ?? [])
            // A row without a duration is not a song (a video, an album card…).
            guard let durationSeconds = metadata.duration else { return nil }

            return YouTubeSong(
                videoId: videoID,
                title: title,
                artist: metadata.artist ?? "Artiste inconnu",
                album: metadata.album,
                durationSeconds: durationSeconds,
                thumbnailUrl: largestThumbnail(item?.thumbnail)
            )
        }
    }

    /// The songs of a radio. Its rows are queue entries: the byline holds the artist, the album
    /// (when it is a song and not a video) and view counts, and the length is a field of its own.
    private static func songs(in response: RadioResponse) -> [YouTubeSong] {
        let panel = response.contents?
            .singleColumnMusicWatchNextResultsRenderer?
            .tabbedRenderer?
            .watchNextTabbedResultsRenderer?
            .tabs?.first?
            .tabRenderer?
            .content?
            .musicQueueRenderer?
            .content?
            .playlistPanelRenderer
        return (panel?.contents ?? []).compactMap { entry -> YouTubeSong? in
            guard let row = entry.playlistPanelVideoRenderer,
                  let videoID = row.videoId,
                  let title = row.title?.runs?.compactMap(\.text).joined(), !title.isEmpty,
                  let length = row.lengthText?.runs?.first?.text, let durationSeconds = seconds(length)
            else { return nil }
            let metadata = parseRuns(row.longBylineText?.runs ?? [])
            return YouTubeSong(
                videoId: videoID,
                title: title,
                artist: metadata.artist ?? "Artiste inconnu",
                album: metadata.album,
                durationSeconds: durationSeconds,
                thumbnailUrl: largestThumbnail(row.thumbnail)
            )
        }
    }

    /// The metadata runs ("Artiste • Album • 4:28") are locale-dependent, so each
    /// run is classified by what it is — like ytmusicapi does — rather than by position.
    private static func parseRuns(_ runs: [SearchResponse.Run]) -> (artist: String?, album: String?, duration: Int?) {
        var runs = runs
        // A type specifier ("Chanson • Artiste") shows up as an unlinked first run followed by a
        // separator: drop it so it is not read as an artist. Only known labels: an artist without
        // a channel is unlinked too, and must stay.
        if runs.count > 2, runs[0].navigationEndpoint == nil, runs[1].text == " • ",
           typeLabels.contains((runs[0].text ?? "").lowercased()) {
            runs.removeFirst(2)
        }
        var artist: String?
        var album: String?
        var duration: Int?
        for index in stride(from: 0, to: runs.count, by: 2) {  // uneven runs are " • " separators
            let run = runs[index]
            let text = run.text ?? ""
            if let browseID = run.navigationEndpoint?.browseEndpoint?.browseId {
                if browseID.hasPrefix("MPRE") {
                    album = text
                } else {
                    artist = text
                }
            } else if text.contains(":"), seconds(text) != nil {
                duration = seconds(text)
            } else if text.first?.isNumber == true && (text.contains(" ") || !text.allSatisfy(\.isASCII)) {
                continue  // a view count ("452 M lectures"), not a name
            } else {
                artist = artist ?? text
            }
        }
        return (artist, album, duration)
    }

    /// What YouTube Music writes before the artist in mixed results, in French and English.
    private static let typeLabels: Set<String> = [
        "chanson", "titre", "song", "vidéo", "video", "single", "album", "ep", "épisode", "episode", "podcast",
    ]

    private static func seconds(_ duration: String) -> Int? {
        let parts = duration.split(separator: ":").compactMap { Int($0) }
        guard !parts.isEmpty, parts.allSatisfy({ $0 >= 0 }) else { return nil }
        return parts.reduce(0) { $0 * 60 + $1 }
    }

    private static func largestThumbnail(_ thumbnail: SearchResponse.Thumbnail?) -> String? {
        largestThumbnail(thumbnail?.musicThumbnailRenderer?.thumbnail)
    }

    private static func largestThumbnail(_ thumbnails: SearchResponse.Thumbnails?) -> String? {
        guard let url = thumbnails?.thumbnails?
            .max(by: { ($0.width ?? 0) < ($1.width ?? 0) })?.url
        else { return nil }
        // Thumbnails are often protocol-relative ("//lh3…").
        return url.hasPrefix("//") ? "https:" + url : url
    }
}

enum YouTubeDirectError: LocalizedError, Equatable {
    case server(Int)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .server(let status): "YouTube Music a répondu avec une erreur (HTTP \(status))."
        case .invalidResponse: "YouTube Music a répondu de façon inattendue."
        }
    }
}

// MARK: - Request body

private extension YouTubeMusicDirect {
    struct RequestContext: Encodable {
        let client: Client
        let user: Empty

        struct Client: Encodable {
            let clientName: String
            let clientVersion: String
            let hl: String
        }

        struct Empty: Encodable {}
    }

    struct RequestBody: Encodable {
        let context: RequestContext
        let query: String
        let params: String
    }

    /// What ytmusicapi sends for a radio: the "RDAMVM" playlist is YouTube Music's automatic mix of a song.
    struct RadioRequestBody: Encodable {
        let context: RequestContext
        let videoId: String
        let playlistId: String
        var isAudioOnly = true
        var tunerSettingValue = "AUTOMIX_SETTING_NORMAL"
        var enablePersistentPlaylistPanel = true
        var params = "wAEB"
    }
}

// MARK: - Response shapes (only the paths that are read)

private struct RadioResponse: Decodable {
    let contents: Contents?

    struct Contents: Decodable { let singleColumnMusicWatchNextResultsRenderer: Single? }
    struct Single: Decodable { let tabbedRenderer: Tabbed? }
    struct Tabbed: Decodable { let watchNextTabbedResultsRenderer: Results? }
    struct Results: Decodable { let tabs: [Tab]? }
    struct Tab: Decodable { let tabRenderer: TabRenderer? }
    struct TabRenderer: Decodable { let content: Content? }
    struct Content: Decodable { let musicQueueRenderer: Queue? }
    struct Queue: Decodable { let content: QueueContent? }
    struct QueueContent: Decodable { let playlistPanelRenderer: Panel? }
    struct Panel: Decodable { let contents: [Entry]? }
    struct Entry: Decodable { let playlistPanelVideoRenderer: Row? }

    struct Row: Decodable {
        let videoId: String?
        let title: SearchResponse.Text?
        let longBylineText: SearchResponse.Text?
        let lengthText: SearchResponse.Text?
        let thumbnail: SearchResponse.Thumbnails?
    }
}

private struct SearchResponse: Decodable {
    let contents: Contents?

    struct Contents: Decodable { let tabbedSearchResultsRenderer: Tabs? }
    struct Tabs: Decodable { let tabs: [Tab]? }
    struct Tab: Decodable { let tabRenderer: TabRenderer? }
    struct TabRenderer: Decodable { let content: SectionList? }
    struct SectionList: Decodable { let sectionListRenderer: Sections? }
    struct Sections: Decodable { let contents: [Section]? }
    struct Section: Decodable { let musicShelfRenderer: Shelf? }
    struct Shelf: Decodable { let contents: [Item]? }
    struct Item: Decodable { let musicResponsiveListItemRenderer: Row? }

    struct Row: Decodable {
        let playlistItemData: PlaylistItemData?
        let flexColumns: [FlexColumn]?
        let thumbnail: Thumbnail?
        let overlay: Overlay?
    }

    struct PlaylistItemData: Decodable { let videoId: String? }
    struct FlexColumn: Decodable { let musicResponsiveListItemFlexColumnRenderer: FlexColumnRenderer? }
    struct FlexColumnRenderer: Decodable { let text: Text? }
    struct Text: Decodable { let runs: [Run]? }
    struct Run: Decodable {
        let text: String?
        let navigationEndpoint: NavigationEndpoint?
    }

    struct NavigationEndpoint: Decodable {
        let browseEndpoint: BrowseEndpoint?
        let watchEndpoint: WatchEndpoint?
    }

    struct BrowseEndpoint: Decodable { let browseId: String? }
    struct WatchEndpoint: Decodable { let videoId: String? }
    struct Thumbnail: Decodable { let musicThumbnailRenderer: MusicThumbnailRenderer? }
    struct MusicThumbnailRenderer: Decodable { let thumbnail: Thumbnails? }
    struct Thumbnails: Decodable { let thumbnails: [Thumb]? }
    struct Thumb: Decodable {
        let url: String?
        let width: Int?
    }

    struct Overlay: Decodable { let musicItemThumbnailOverlayRenderer: OverlayContent? }
    struct OverlayContent: Decodable { let content: PlayButton? }
    struct PlayButton: Decodable { let musicPlayButtonRenderer: PlayButtonRenderer? }
    struct PlayButtonRenderer: Decodable { let playNavigationEndpoint: NavigationEndpoint? }
}
