import Foundation
import Testing
@testable import MusiqueFamille

private let watchPage = #"<html><script>ytcfg.set({"VISITOR_DATA":"CgtkSUNp%3D","HL":"fr"});</script></html>"#

private func playerBody(status: String = "OK", reason: String? = nil, formats: String = defaultFormats) -> String {
    let reasonField = reason.map { #","reason":"\#($0)""# } ?? ""
    return #"{"playabilityStatus":{"status":"\#(status)"\#(reasonField)},"streamingData":{"adaptiveFormats":[\#(formats)]}}"#
}

private let defaultFormats = """
{"itag":137,"mimeType":"video/mp4; codecs=\\"avc1\\"","url":"https://v.example/video"},
{"itag":251,"mimeType":"audio/webm; codecs=\\"opus\\"","bitrate":165002,"url":"https://v.example/opus"},
{"itag":139,"mimeType":"audio/mp4; codecs=\\"mp4a.40.5\\"","bitrate":50609,"contentLength":"2000","url":"https://v.example/low"},
{"itag":140,"mimeType":"audio/mp4; codecs=\\"mp4a.40.2\\"","bitrate":131328,"contentLength":"5466181","url":"https://v.example/aac"}
"""

private final class Requests: @unchecked Sendable {
    var all: [URLRequest] = []
}

/// Answers the watch page, then the player API, like YouTube does.
private func resolver(player: String, status: Int = 200, requests: Requests = Requests()) -> YouTubeStreamResolver {
    YouTubeStreamResolver { request in
        requests.all.append(request)
        let body = request.httpMethod == "POST" ? player : watchPage
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        return (Data(body.utf8), response)
    }
}

@Suite struct YouTubeStreamResolverTests {
    @Test func picksTheAACAudioFile() async throws {
        let stream = try await resolver(player: playerBody()).resolve(videoID: "abc")
        #expect(stream.url.absoluteString == "https://v.example/aac")
        #expect(stream.contentLength == 5_466_181)
        #expect(stream.userAgent == YouTubeStreamResolver.userAgent)
    }

    @Test func fallsBackToTheBestM4AWhenThereIsNoItag140() async throws {
        let formats = """
        {"itag":139,"mimeType":"audio/mp4","bitrate":50000,"url":"https://v.example/low"},
        {"itag":141,"mimeType":"audio/mp4","bitrate":256000,"url":"https://v.example/high"}
        """
        let stream = try await resolver(player: playerBody(formats: formats)).resolve(videoID: "abc")
        #expect(stream.url.absoluteString == "https://v.example/high")
    }

    @Test func asksYouTubeLikeTheVisionProApp() async throws {
        let requests = Requests()
        _ = try await resolver(player: playerBody(), requests: requests).resolve(videoID: "abc")
        #expect(requests.all.count == 2)
        #expect(requests.all[0].url?.absoluteString == "https://www.youtube.com/watch?v=abc")

        let post = try #require(requests.all.last)
        #expect(post.httpMethod == "POST")
        #expect(post.value(forHTTPHeaderField: "X-YouTube-Client-Name") == "101")
        #expect(post.value(forHTTPHeaderField: "X-YouTube-Client-Version") == "1.02")
        // The visitor id comes from the watch page.
        #expect(post.value(forHTTPHeaderField: "X-Goog-Visitor-Id") == "CgtkSUNp%3D")
        let body = try #require(post.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["videoId"] as? String == "abc")
        let client = try #require((json["context"] as? [String: Any])?["client"] as? [String: Any])
        #expect(client["clientName"] as? String == "VISIONOS")
    }

    @Test func fetchesTheVisitorIDOnlyOnce() async throws {
        let requests = Requests()
        let resolver = resolver(player: playerBody(), requests: requests)
        _ = try await resolver.resolve(videoID: "one")
        _ = try await resolver.resolve(videoID: "two")
        #expect(requests.all.filter { $0.httpMethod != "POST" }.count == 1)
        #expect(requests.all.filter { $0.httpMethod == "POST" }.count == 2)
    }

    @Test func reportsYouTubeRefusingTheRequest() async {
        let body = playerBody(status: "LOGIN_REQUIRED", reason: "Connectez-vous", formats: "")
        await #expect(throws: YouTubeStreamError.refused("Connectez-vous")) {
            try await resolver(player: body).resolve(videoID: "abc")
        }
    }

    @Test func reportsAnAnswerWithoutAudio() async {
        let body = playerBody(formats: #"{"itag":137,"mimeType":"video/mp4","url":"https://v.example/video"}"#)
        await #expect(throws: YouTubeStreamError.noAudio) {
            try await resolver(player: body).resolve(videoID: "abc")
        }
    }

    @Test func reportsAWatchPageWithoutVisitorID() async {
        let broken = YouTubeStreamResolver { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data("<html></html>".utf8), response)
        }
        await #expect(throws: YouTubeStreamError.invalidResponse) {
            try await broken.resolve(videoID: "abc")
        }
    }

    @Test func reportsAServerError() async {
        await #expect(throws: YouTubeStreamError.server(500)) {
            try await resolver(player: "", status: 500).resolve(videoID: "abc")
        }
    }

    @Test func extractsTheVisitorID() {
        #expect(YouTubeStreamResolver.visitorData(in: watchPage) == "CgtkSUNp%3D")
        #expect(YouTubeStreamResolver.visitorData(in: "nothing here") == nil)
    }
}

@Suite struct YouTubeDownloadTests {
    private static let song = Data((0..<5_000).map { UInt8($0 % 251) })

    private func stream(length: Int? = song.count) -> YouTubeStream {
        YouTubeStream(url: URL(string: "https://v.example/aac")!, contentLength: length, userAgent: "UA/1")
    }

    @Test func downloadsTheWholeFileInRanges() async throws {
        let ranges = Requests()
        let file = try await stream().download { request in
            ranges.all.append(request)
            let range = try #require(request.value(forHTTPHeaderField: "Range"))
            let numbers = range.dropFirst("bytes=".count).split(separator: "-").compactMap { Int($0) }
            let slice = Self.song[numbers[0]...min(numbers[1], Self.song.count - 1)]
            let response = HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: nil, headerFields: nil)!
            return (Data(slice), response)
        }
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(try Data(contentsOf: file) == Self.song)
        #expect(ranges.all.first?.value(forHTTPHeaderField: "User-Agent") == "UA/1")
    }

    @Test func acceptsAServerThatSendsTheWholeFileAtOnce() async throws {
        let file = try await stream().download { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Self.song, response)
        }
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(try Data(contentsOf: file) == Self.song)
    }

    @Test func removesThePartialFileWhenARangeIsRefused() async {
        let files = FileManager.default.temporaryDirectory
        let before = (try? FileManager.default.contentsOfDirectory(atPath: files.path).filter { $0.hasPrefix("yt-") }.count) ?? 0
        await #expect(throws: YouTubeStreamError.server(403)) {
            _ = try await stream().download { request in
                let response = HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!
                return (Data(), response)
            }
        }
        let after = (try? FileManager.default.contentsOfDirectory(atPath: files.path).filter { $0.hasPrefix("yt-") }.count) ?? 0
        #expect(after == before)
    }

    @Test func needsToKnowTheSize() async {
        await #expect(throws: YouTubeStreamError.invalidResponse) {
            _ = try await stream(length: nil).download { _ in throw URLError(.badURL) }
        }
    }
}

@Suite struct UploadTests {
    private static let credentials = Credentials(
        serverURL: URL(string: "https://musique.example.com")!, username: "famille", password: "sesame", salt: "c19b2d"
    )
    private let song = YouTubeSong(
        videoId: "abc123", title: "La vague", artist: "Les Érables", album: "Été indien",
        durationSeconds: 204, thumbnailUrl: "https://i.ytimg.com/vi/abc123/hq.jpg"
    )

    private func importer(status: Int = 200, body: String = #"{"state":"done"}"#, box: Requests = Requests()) -> ImporterClient {
        ImporterClient(
            credentials: Self.credentials,
            uploader: { request, file in
                box.all.append(request)
                #expect(FileManager.default.fileExists(atPath: file.path))
                let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
                return (Data(body.utf8), response)
            }
        )
    }

    private func audioFile() throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("up-\(UUID().uuidString).m4a")
        try Data([1, 2, 3]).write(to: file)
        return file
    }

    @Test func sendsTheSongDetailsAsQueryAndTheFileAsBody() async throws {
        let box = Requests()
        let file = try audioFile()
        defer { try? FileManager.default.removeItem(at: file) }
        try await importer(box: box).upload(song, audio: file)

        let request = try #require(box.all.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.path == "/import/api/upload")
        let fields = Dictionary(uniqueKeysWithValues: (URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(fields["videoId"] == "abc123")
        #expect(fields["title"] == "La vague")
        #expect(fields["artist"] == "Les Érables")
        #expect(fields["album"] == "Été indien")
        #expect(fields["thumbnailUrl"] == "https://i.ytimg.com/vi/abc123/hq.jpg")
        #expect(fields["u"] == "famille")
        #expect(fields["t"] == "26719a1196d2a940705a59634eb18eab")
        #expect(!request.url!.absoluteString.contains("sesame"))
    }

    @Test func reportsTheServersReason() async throws {
        let file = try audioFile()
        defer { try? FileManager.default.removeItem(at: file) }
        await #expect(throws: ImporterError.server("Conversion impossible : x")) {
            try await importer(status: 500, body: #"{"detail":"Conversion impossible : x"}"#).upload(song, audio: file)
        }
    }

    @Test func reportsWrongCredentials() async throws {
        let file = try audioFile()
        defer { try? FileManager.default.removeItem(at: file) }
        await #expect(throws: ImporterError.wrongCredentials) {
            try await importer(status: 401, body: #"{"detail":"no"}"#).upload(song, audio: file)
        }
    }

    @Test func reportsAnUnreachableServer() async throws {
        let file = try audioFile()
        defer { try? FileManager.default.removeItem(at: file) }
        let offline = ImporterClient(credentials: Self.credentials, uploader: { _, _ in throw URLError(.notConnectedToInternet) })
        await #expect(throws: ImporterError.unreachable) {
            try await offline.upload(song, audio: file)
        }
    }
}
