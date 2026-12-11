import Foundation

/// One YouTube Music song found by the import service.
struct YouTubeSong: Codable, Identifiable, Hashable, Sendable {
    let videoId: String
    let title: String
    let artist: String
    let album: String?
    let durationSeconds: Int?
    let thumbnailUrl: String?

    var id: String { videoId }

    var subtitle: String { [artist, album].compactMap { $0 }.joined(separator: " · ") }

    var formattedDuration: String {
        guard let durationSeconds else { return "" }
        return Duration.seconds(durationSeconds).formatted(.time(pattern: .minuteSecond))
    }
}

/// The server's progress on one import.
struct ImportJob: Codable, Sendable {
    enum State: String, Codable, Sendable {
        case queued, downloading, tagging, scanning, done, failed
    }

    let state: State
    let error: String?
}

enum ImporterError: LocalizedError, Equatable {
    case unreachable
    case wrongCredentials
    case invalidResponse
    case server(String)

    var errorDescription: String? {
        switch self {
        case .unreachable: "Impossible de joindre le service d’import du serveur."
        case .wrongCredentials: "Nom d’utilisateur ou mot de passe incorrect."
        case .invalidResponse: "Le service d’import a répondu de façon inattendue."
        case .server(let message): "Erreur d’import : \(message)"
        }
    }
}

/// Client for the YouTube Music import service that runs next to Navidrome (server/importer).
/// It searches YouTube Music, downloads the picked song with yt-dlp and files it into the library.
struct ImporterClient: Sendable {
    /// The service listens on the port after the music server's own: see server/docker-compose.dev.yml.
    static let port = 4534

    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    /// Sends a file as the body of the request.
    typealias Uploader = @Sendable (URLRequest, URL) async throws -> (Data, URLResponse)

    let credentials: Credentials
    private let transport: Transport
    private let uploader: Uploader

    init(
        credentials: Credentials,
        transport: @escaping Transport = { request in
            let (data, response) = try await URLSession.shared.data(for: request)
            return (data, response)
        },
        uploader: @escaping Uploader = { request, file in
            let (data, response) = try await URLSession.shared.upload(for: request, fromFile: file)
            return (data, response)
        }
    ) {
        self.credentials = credentials
        self.transport = transport
        self.uploader = uploader
    }

    // MARK: - Endpoints

    /// YouTube Music songs matching the text.
    func search(_ query: String) async throws -> [YouTubeSong] {
        let data = try await send(request("api/search", ["q": query]))
        return try decode(SearchResponse.self, data).results
    }

    /// Asks the server to download the song with yt-dlp and import it into the library.
    /// Returns the job to poll for the outcome.
    func importSong(_ song: YouTubeSong) async throws -> String {
        var request = URLRequest(url: url("api/import", [:]))
        request.timeoutInterval = 10
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(song)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let data = try await send(request)
        return try decode(JobResponse.self, data).jobId
    }

    /// Sends the audio the phone downloaded from YouTube. The server converts it to mp3, tags it with
    /// what the search showed, files it in the library and asks Navidrome to scan.
    func upload(_ song: YouTubeSong, audio file: URL) async throws {
        do {
            let (data, response) = try await uploader(uploadRequest(for: song), file)
            try checkUpload(data, response)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as ImporterError {
            throw error
        } catch {
            throw ImporterError.unreachable
        }
    }

    /// The upload request, also used by the background uploader (the audio goes in the body).
    func uploadRequest(for song: YouTubeSong) -> URLRequest {
        var details = ["videoId": song.videoId, "title": song.title, "artist": song.artist]
        if let album = song.album { details["album"] = album }
        if let cover = song.thumbnailUrl { details["thumbnailUrl"] = cover }
        var request = URLRequest(url: url("api/upload", details))
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        return request
    }

    /// Throws the server's reason when an upload was refused.
    func checkUpload(_ data: Data, _ response: URLResponse) throws {
        _ = try validated(data, response)
    }

    /// Deletes the songs' files from the server's music folder, for the whole family.
    /// Only an administrator account may; the server finds each file by its tags.
    func deleteSongs(ids: [String]) async throws -> DeleteResult {
        var request = URLRequest(url: url("api/delete", [:]))
        request.httpMethod = "POST"
        request.timeoutInterval = 120  // the server looks through the whole music folder
        request.httpBody = try JSONEncoder().encode(["ids": ids])
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try decode(DeleteResult.self, try await send(request))
    }

    /// Where the import stands: downloading, tagging, scanning, done or failed.
    func job(id: String) async throws -> ImportJob {
        let data = try await send(request("api/import/\(id)", [:]))
        return try decode(ImportJob.self, data)
    }

    // MARK: - Preview while the import runs

    /// Prefix of the temporary Songs the player queues for a YouTube Music preview,
    /// before the imported file exists in the library.
    static let previewIDPrefix = "yt-"

    /// The Song the player plays while the server imports the song: it streams from
    /// YouTube Music through the import service. The cover art carries the thumbnail's URL.
    static func previewSong(_ song: YouTubeSong) -> Song {
        Song(
            id: "\(previewIDPrefix)\(song.videoId)",
            title: song.title,
            artist: song.artist,
            album: song.album,
            coverArt: song.thumbnailUrl,
            duration: song.durationSeconds
        )
    }

    static func isPreviewID(_ id: String) -> Bool { id.hasPrefix(previewIDPrefix) }

    /// The import service's live stream of a preview song.
    func streamURL(for song: Song) -> URL? {
        guard Self.isPreviewID(song.id) else { return nil }
        let videoID = song.id.dropFirst(Self.previewIDPrefix.count)
        return url("api/stream/\(videoID)", [:])
    }

    // MARK: - Requests

    var baseURL: URL {
        // Same host as the music server, its own port, always at the root (even when
        // Navidrome lives under a path, such as https://example.com/navidrome).
        var components = URLComponents(url: credentials.serverURL, resolvingAgainstBaseURL: false)!
        if components.scheme == "https", components.port == nil {
            // A public server behind HTTPS only has port 443 open: the web server forwards /import/ to the service.
            components.path = "/import"
        } else {
            components.port = Self.port
            components.path = ""
        }
        components.query = nil
        components.fragment = nil
        return components.url!
    }

    private func url(_ path: String, _ parameters: [String: String]) -> URL {
        var items = [
            "u": credentials.username,
            "t": credentials.token,
            "s": credentials.salt,
        ]
        items.merge(parameters) { _, new in new }

        var components = URLComponents(url: baseURL.appending(path: path), resolvingAgainstBaseURL: false)!
        components.queryItems = items.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        // URLComponents leaves "+" as is, but the server reads it as a space.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url!
    }

    private func request(_ path: String, _ parameters: [String: String]) -> URLRequest {
        var request = URLRequest(url: url(path, parameters))
        // The import request doubles as a server probe when a song is opened: fail fast
        // rather than hanging for a minute on an unreachable server.
        request.timeoutInterval = 10
        return request
    }

    private func send(_ request: URLRequest) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw ImporterError.unreachable
        }

        return try validated(data, response)
    }

    private func validated(_ data: Data, _ response: URLResponse) throws -> Data {
        if let http = response as? HTTPURLResponse {
            switch http.statusCode {
            case 200..<300: return data
            case 401: throw ImporterError.wrongCredentials
            default:
                let detail = try? JSONDecoder().decode(DetailResponse.self, from: data).detail
                throw ImporterError.server(detail ?? "HTTP \(http.statusCode)")
            }
        }
        throw ImporterError.unreachable
    }

    private func decode<Body: Decodable>(_ type: Body.Type, _ data: Data) throws -> Body {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw ImporterError.invalidResponse
        }
    }
}

// MARK: - Response shapes

private struct SearchResponse: Decodable {
    let results: [YouTubeSong]
}

/// Which songs the server deleted, and which it could not find on disk.
struct DeleteResult: Decodable, Sendable, Equatable {
    let deleted: [String]
    let missing: [String]
}

private struct JobResponse: Decodable {
    let jobId: String
}

private struct DetailResponse: Decodable {
    let detail: String?
}
