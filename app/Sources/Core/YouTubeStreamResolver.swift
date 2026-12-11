import Foundation

/// A YouTube Music song's audio, ready to play or download from the phone.
struct YouTubeStream: Sendable, Equatable {
    let url: URL
    /// Size in bytes, when YouTube says it.
    let contentLength: Int?
    /// YouTube refuses a file URL unless the request looks like the client that asked for it.
    let userAgent: String

    /// What AVURLAsset needs to play the URL.
    var assetOptions: [String: Any] {
        ["AVURLAssetHTTPHeaderFieldsKey": ["User-Agent": userAgent]]
    }
}

enum YouTubeStreamError: LocalizedError, Equatable {
    /// YouTube asked for a sign-in or refused the request.
    case refused(String)
    case noAudio
    case invalidResponse
    case server(Int)

    var errorDescription: String? {
        switch self {
        case .refused(let reason): "YouTube a refusé la demande : \(reason)"
        case .noAudio: "YouTube n’a donné aucun flux audio pour ce titre."
        case .invalidResponse: "YouTube a répondu de façon inattendue."
        case .server(let status): "YouTube a répondu avec une erreur (HTTP \(status))."
        }
    }
}

/// Finds a song's audio file the way YouTube's Vision Pro app does (the client yt-dlp uses by default
/// because it needs no login and no proof-of-origin token). This runs on the phone because YouTube
/// refuses the family server's datacenter address, but not an ordinary home or mobile connection.
/// YouTube changes this without notice; yt-dlp's `visionos` client definition is the reference.
struct YouTubeStreamResolver: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    /// One resolver for the whole app, so the visitor id is fetched once.
    static let shared = YouTubeStreamResolver()

    private let transport: Transport
    private let visitor = VisitorCache()

    init(transport: @escaping Transport = { request in
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, response)
    }) {
        self.transport = transport
    }

    // MARK: - The client YouTube sees

    static let clientName = "VISIONOS"
    static let clientVersion = "1.02"
    static let clientID = "101"
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"

    private static let playerURL = URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false")!

    // MARK: - Resolving

    func resolve(videoID: String) async throws -> YouTubeStream {
        let visitorData = try await visitor.value { try await fetchVisitorData(videoID: videoID) }
        let data = try await post(videoID: videoID, visitorData: visitorData)
        return try Self.stream(from: data)
    }

    /// The visitor id YouTube hands out with any page; the player request must carry it.
    private func fetchVisitorData(videoID: String) async throws -> String {
        var request = URLRequest(url: URL(string: "https://www.youtube.com/watch?v=\(videoID)")!)
        request.timeoutInterval = 15
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await transport(request)
        try Self.check(response)
        guard let page = String(data: data, encoding: .utf8), let id = Self.visitorData(in: page) else {
            throw YouTubeStreamError.invalidResponse
        }
        return id
    }

    private func post(videoID: String, visitorData: String) async throws -> Data {
        var request = URLRequest(url: Self.playerURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.youtube.com", forHTTPHeaderField: "Origin")
        request.setValue(Self.clientID, forHTTPHeaderField: "X-YouTube-Client-Name")
        request.setValue(Self.clientVersion, forHTTPHeaderField: "X-YouTube-Client-Version")
        request.setValue(visitorData, forHTTPHeaderField: "X-Goog-Visitor-Id")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "context": ["client": [
                "clientName": Self.clientName,
                "clientVersion": Self.clientVersion,
                "deviceMake": "Apple",
                "deviceModel": "RealityDevice17,1",
                "userAgent": Self.userAgent,
                "osName": "visionOS",
                "osVersion": "26.5.23O471",
                "hl": "fr",
                "timeZone": "UTC",
                "utcOffsetMinutes": 0,
            ]],
            "videoId": videoID,
            "playbackContext": ["contentPlaybackContext": ["html5Preference": "HTML5_PREF_WANTS"]],
            "contentCheckOk": true,
            "racyCheckOk": true,
        ] as [String: Any])

        let (data, response) = try await transport(request)
        try Self.check(response)
        return data
    }

    private static func check(_ response: URLResponse) throws {
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw YouTubeStreamError.server(http.statusCode)
        }
    }

    // MARK: - Reading the answers

    static func visitorData(in page: String) -> String? {
        guard let match = page.firstMatch(of: /"VISITOR_DATA":"([^"]+)"/) else { return nil }
        return String(match.1)
    }

    /// The AAC (m4a) audio: iOS plays it natively, unlike the webm/opus streams.
    static func stream(from data: Data) throws -> YouTubeStream {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw YouTubeStreamError.invalidResponse
        }
        let playability = root["playabilityStatus"] as? [String: Any]
        if let status = playability?["status"] as? String, status != "OK" {
            throw YouTubeStreamError.refused((playability?["reason"] as? String) ?? status)
        }
        let formats = (root["streamingData"] as? [String: Any])?["adaptiveFormats"] as? [[String: Any]] ?? []
        let audio = formats.filter {
            ($0["mimeType"] as? String)?.hasPrefix("audio/mp4") == true && $0["url"] is String
        }
        // itag 140 is plain 128 kbps AAC; otherwise the best m4a on offer.
        let best = audio.first { ($0["itag"] as? Int) == 140 }
            ?? audio.max { ($0["bitrate"] as? Int ?? 0) < ($1["bitrate"] as? Int ?? 0) }
        guard let best, let text = best["url"] as? String, let url = URL(string: text) else {
            throw YouTubeStreamError.noAudio
        }
        let length = (best["contentLength"] as? String).flatMap(Int.init)
        return YouTubeStream(url: url, contentLength: length, userAgent: userAgent)
    }
}

/// Keeps the visitor id for a while: it is the same for every song.
private final class VisitorCache: @unchecked Sendable {
    private let lock = NSLock()
    private var cached: (value: String, expiry: Date)?

    func value(refresh: () async throws -> String) async throws -> String {
        if let hit = read() { return hit }
        let fresh = try await refresh()
        lock.withLock { cached = (fresh, Date().addingTimeInterval(3600)) }
        return fresh
    }

    private func read() -> String? {
        lock.withLock {
            guard let cached, cached.expiry > Date() else { return nil }
            return cached.value
        }
    }
}

// MARK: - Downloading

extension YouTubeStream {
    /// YouTube serves these files in pieces, so the file is fetched with consecutive byte ranges.
    static let chunkSize = 2 * 1024 * 1024

    /// Downloads the whole audio file to a temporary file and returns it.
    func download(
        transport: @escaping YouTubeStreamResolver.Transport = { request in
            let (data, response) = try await URLSession.shared.data(for: request)
            return (data, response)
        }
    ) async throws -> URL {
        guard let total = contentLength, total > 0 else { throw YouTubeStreamError.invalidResponse }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("yt-\(UUID().uuidString).m4a")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        do {
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            var offset = 0
            while offset < total {
                let end = min(offset + Self.chunkSize, total) - 1
                var request = URLRequest(url: url)
                request.timeoutInterval = 30
                request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
                request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
                let (data, response) = try await transport(request)
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    throw YouTubeStreamError.server(http.statusCode)
                }
                guard !data.isEmpty else { throw YouTubeStreamError.invalidResponse }
                try handle.write(contentsOf: data)
                offset += data.count
            }
            return file
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }
}

/// The streams found for YouTube Music songs the player is about to play, by the preview song's id.
/// YouTube's file URLs stop working after about 6 hours, so older ones are forgotten.
final class YouTubeStreamCache: @unchecked Sendable {
    static let shared = YouTubeStreamCache()
    static let lifetime: TimeInterval = 5 * 3600

    private let lock = NSLock()
    private var streams: [String: (stream: YouTubeStream, found: Date)] = [:]
    private let now: @Sendable () -> Date

    init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    func store(_ stream: YouTubeStream, forSongID id: String) {
        lock.withLock { streams[id] = (stream, now()) }
    }

    func stream(forSongID id: String) -> YouTubeStream? {
        lock.withLock {
            guard let entry = streams[id] else { return nil }
            guard now().timeIntervalSince(entry.found) < Self.lifetime else {
                streams[id] = nil
                return nil
            }
            return entry.stream
        }
    }
}
