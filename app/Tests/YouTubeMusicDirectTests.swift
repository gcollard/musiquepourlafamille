import Foundation
import Testing
@testable import MusiqueFamille

/// Shapes captured from real YouTube Music answers (French locale).
private let searchBody = """
{"contents":{"tabbedSearchResultsRenderer":{"tabs":[{"tabRenderer":{"content":{"sectionListRenderer":{"contents":[
{"musicShelfRenderer":{"contents":[
{"musicResponsiveListItemRenderer":{"playlistItemData":{"videoId":"hgGlDovNMog"},"flexColumns":[{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Englishman In New York"}]}}},{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Sting","navigationEndpoint":{"browseEndpoint":{"browseId":"UC-2Y8dXYbXHGQGYVywzPjAg"}}},{"text":" • "},{"text":"...Nothing Like The Sun","navigationEndpoint":{"browseEndpoint":{"browseId":"MPREb_z6OzUiiQWLE"}}},{"text":" • "},{"text":"4:28"}]}}}],"thumbnail":{"musicThumbnailRenderer":{"thumbnail":{"thumbnails":[{"url":"//lh3.example.com/small.jpg","width":120},{"url":"//lh3.example.com/large.jpg","width":544}]}}}}},
{"musicResponsiveListItemRenderer":{"playlistItemData":{"videoId":"typSpec"},"flexColumns":[{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Ma chanson"}]}}},{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Chanson"},{"text":" • "},{"text":"Zoé","navigationEndpoint":{"browseEndpoint":{"browseId":"UCyyy"}}},{"text":" • "},{"text":"2:05"}]}}}]}},
{"musicResponsiveListItemRenderer":{"playlistItemData":{"videoId":"noChannel"},"flexColumns":[{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Tron Legacy"}]}}},{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Artiste Sans Chaîne"},{"text":" • "},{"text":"LordIndigo","navigationEndpoint":{"browseEndpoint":{"browseId":"MPREb_x"}}},{"text":" • "},{"text":"3:51"}]}}}]}},
{"musicResponsiveListItemRenderer":{"playlistItemData":{"videoId":"noDuration"},"flexColumns":[{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Un album"}]}}},{"musicResponsiveListItemFlexColumnRenderer":{"text":{"runs":[{"text":"Quelqu'un"}]}}}]}}]}}]}}}}]}}}
"""

private final class RequestBox: @unchecked Sendable {
    var request: URLRequest?
}

private func client(returning body: String, status: Int = 200, box: RequestBox = RequestBox()) -> YouTubeMusicDirect {
    YouTubeMusicDirect { request in
        box.request = request
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        return (Data(body.utf8), response)
    }
}

@Suite struct YouTubeMusicDirectTests {
    @Test func searchesYouTubeMusicWithoutTheServer() async throws {
        let box = RequestBox()
        _ = try await client(returning: searchBody, box: box).search("sting")
        let request = try #require(box.request)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.host == "music.youtube.com")
        #expect(request.url?.path == "/youtubei/v1/search")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.value(forHTTPHeaderField: "X-YouTube-Client-Name") == "67")
        let body = try #require(request.httpBody)
        let sent = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(sent["query"] as? String == "sting")
        // The "songs" filter of the web app.
        #expect(sent["params"] as? String == "EgWKAQIIAWoMEA4QChADEAQQCRAF")
        let client = try #require((sent["context"] as? [String: Any])?["client"] as? [String: Any])
        #expect(client["clientName"] as? String == "WEB_REMIX")
        #expect((client["clientVersion"] as? String)?.hasPrefix("1.2") == true)
    }

    @Test func decodesSongRowsOfAnyLocale() async throws {
        let songs = try await client(returning: searchBody).search("sting")
        #expect(songs.count == 3)

        #expect(songs[0].videoId == "hgGlDovNMog")
        #expect(songs[0].title == "Englishman In New York")
        #expect(songs[0].artist == "Sting")
        #expect(songs[0].album == "...Nothing Like The Sun")
        #expect(songs[0].durationSeconds == 268)
        #expect(songs[0].formattedDuration == "4:28")
        // Protocol-relative thumbnail addresses become https.
        #expect(songs[0].thumbnailUrl == "https://lh3.example.com/large.jpg")

        // The type specifier ("Chanson • …") is not read as the artist.
        #expect(songs[1].videoId == "typSpec")
        #expect(songs[1].title == "Ma chanson")
        #expect(songs[1].artist == "Zoé")
        #expect(songs[1].album == nil)
        #expect(songs[1].durationSeconds == 125)

        // An artist without a YouTube channel is an unlinked first run too: it stays the artist.
        #expect(songs[2].artist == "Artiste Sans Chaîne")
        #expect(songs[2].album == "LordIndigo")
    }

    @Test func reportsAFailedYouTubeAsAnError() async {
        await #expect(throws: YouTubeDirectError.server(500)) { try await client(returning: "oops", status: 500).search("x") }
        await #expect(throws: YouTubeDirectError.invalidResponse) { try await client(returning: "<html>").search("x") }
    }
}
