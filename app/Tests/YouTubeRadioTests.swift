import Foundation
import Testing
@testable import MusiqueFamille

/// The start of a real "next" answer for a radio (French locale), reduced to the fields that are read.
private let radioBody = #"""
{"contents": {"singleColumnMusicWatchNextResultsRenderer": {"tabbedRenderer": {"watchNextTabbedResultsRenderer": {"tabs": [{"tabRenderer": {"content": {"musicQueueRenderer": {"content": {"playlistPanelRenderer": {"contents": [{"playlistPanelVideoRenderer": {"videoId": "FTQbiNvZqaY", "title": {"runs": [{"text": "Africa"}]}, "longBylineText": {"runs": [{"text": "Toto", "navigationEndpoint": {"browseEndpoint": {"browseId": "UCewH1MBbYlEZMWx3ZUNywyg"}}}, {"text": " • "}, {"text": "1,3 Md de vues"}, {"text": " • "}, {"text": "5,7 M \"J'aime\""}]}, "lengthText": {"runs": [{"text": "4:32"}]}, "thumbnail": {"thumbnails": [{"url": "https://i.ytimg.com/vi/FTQbiNvZqaY/hqdefault.jpg", "width": 400}, {"url": "https://i.ytimg.com/vi/FTQbiNvZqaY/hq720.jpg", "width": 800}, {"url": "https://i.ytimg.com/vi/FTQbiNvZqaY/hq720.jpg", "width": 853}]}}}, {"playlistPanelVideoRenderer": {"videoId": "qmOLtTGvsbM", "title": {"runs": [{"text": "Rosanna (Official HD Video)"}]}, "longBylineText": {"runs": [{"text": "Toto", "navigationEndpoint": {"browseEndpoint": {"browseId": "UCewH1MBbYlEZMWx3ZUNywyg"}}}, {"text": " • "}, {"text": "162 M de vues"}, {"text": " • "}, {"text": "682 k \"J'aime\""}]}, "lengthText": {"runs": [{"text": "5:32"}]}, "thumbnail": {"thumbnails": [{"url": "https://i.ytimg.com/vi/qmOLtTGvsbM/hqdefault.jpg", "width": 400}, {"url": "https://i.ytimg.com/vi/qmOLtTGvsbM/hq720.jpg", "width": 800}, {"url": "https://i.ytimg.com/vi/qmOLtTGvsbM/hq720.jpg", "width": 853}]}}}, {"playlistPanelVideoRenderer": {"videoId": "SsmVgoXDq2w", "title": {"runs": [{"text": "Manic Monday (Official Video)"}]}, "longBylineText": {"runs": [{"text": "The Bangles", "navigationEndpoint": {"browseEndpoint": {"browseId": "UCbDhmIEDPG3_mLHfkfolSaA"}}}, {"text": " • "}, {"text": "115 M de vues"}, {"text": " • "}, {"text": "609 k \"J'aime\""}]}, "lengthText": {"runs": [{"text": "3:12"}]}, "thumbnail": {"thumbnails": [{"url": "https://i.ytimg.com/vi/SsmVgoXDq2w/hqdefault.jpg", "width": 400}, {"url": "https://i.ytimg.com/vi/SsmVgoXDq2w/hq720.jpg", "width": 800}, {"url": "https://i.ytimg.com/vi/SsmVgoXDq2w/hq720.jpg", "width": 853}]}}}, {"playlistPanelVideoRenderer": {"videoId": "YF1R0hc5Q2I", "title": {"runs": [{"text": "Everywhere"}]}, "longBylineText": {"runs": [{"text": "Fleetwood Mac", "navigationEndpoint": {"browseEndpoint": {"browseId": "UCCzULu3prrEaPvM2ZtkJlYQ"}}}, {"text": " • "}, {"text": "146 M de vues"}, {"text": " • "}, {"text": "799 k \"J'aime\""}]}, "lengthText": {"runs": [{"text": "3:43"}]}, "thumbnail": {"thumbnails": [{"url": "https://i.ytimg.com/vi/YF1R0hc5Q2I/hqdefault.jpg", "width": 400}, {"url": "https://i.ytimg.com/vi/YF1R0hc5Q2I/hq720.jpg", "width": 800}, {"url": "https://i.ytimg.com/vi/YF1R0hc5Q2I/hq720.jpg", "width": 853}]}}}]}}}}}}]}}}}}
"""#

private final class RequestBox: @unchecked Sendable {
    var request: URLRequest?
}

private func direct(returning body: String, status: Int = 200, box: RequestBox = RequestBox()) -> YouTubeMusicDirect {
    YouTubeMusicDirect { request in
        box.request = request
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

@Suite struct YouTubeRadioParsingTests {
    @Test func readsTheSongsOfARadio() async throws {
        let songs = try await direct(returning: radioBody).radio(videoID: "FTQbiNvZqaY")
        #expect(songs.map(\.videoId) == ["FTQbiNvZqaY", "qmOLtTGvsbM", "SsmVgoXDq2w", "YF1R0hc5Q2I"])
        let first = try #require(songs.first)
        #expect(first.title == "Africa")
        #expect(first.artist == "Toto")
        #expect(first.durationSeconds == 4 * 60 + 32)
        // The byline's view and like counts are not an artist or an album.
        #expect(first.album == nil)
        #expect(first.thumbnailUrl?.hasPrefix("https://i.ytimg.com/vi/FTQbiNvZqaY/") == true)
        // The widest picture.
        #expect(first.thumbnailUrl?.hasSuffix("hq720.jpg") == true)
    }

    @Test func asksForTheAutomaticMixOfTheSong() async throws {
        let box = RequestBox()
        _ = try await direct(returning: radioBody, box: box).radio(videoID: "abc123")
        let request = try #require(box.request)
        #expect(request.url?.path == "/youtubei/v1/next")
        let data = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["videoId"] as? String == "abc123")
        #expect(body["playlistId"] as? String == "RDAMVMabc123")
        #expect(body["isAudioOnly"] as? Bool == true)
    }

    @Test func anUnexpectedAnswerIsReported() async {
        await #expect(throws: YouTubeDirectError.invalidResponse) {
            try await direct(returning: "<html>").radio(videoID: "x")
        }
        await #expect(throws: YouTubeDirectError.server(403)) {
            try await direct(returning: "{}", status: 403).radio(videoID: "x")
        }
    }

    @Test func anAnswerWithoutSongsIsEmpty() async throws {
        #expect(try await direct(returning: "{}").radio(videoID: "x").isEmpty)
    }
}

private func yt(_ id: String, _ title: String, _ artist: String, seconds: Int = 200) -> YouTubeSong {
    YouTubeSong(videoId: id, title: title, artist: artist, album: nil, durationSeconds: seconds, thumbnailUrl: nil)
}

@Suite struct YouTubeRadioTests {
    private let seed = Song(id: "1", title: "Africa", artist: "Toto", duration: 272)

    @Test func findsTheSongThenAsksForItsRadioWithoutIt() async throws {
        let asked = RequestLog()
        let services = YouTubeRadio.Services(
            search: { query in
                asked.add("search:" + query)
                return [yt("karaoke", "Africa (Karaoke)", "Karaoke Band"), yt("FTQ", "Africa", "Toto", seconds: 272)]
            },
            radio: { videoID in
                asked.add("radio:" + videoID)
                return [
                    yt("FTQ", "Africa", "Toto", seconds: 272),
                    // The same recording under another id.
                    yt("other", "Africa (Remastered)", "Toto", seconds: 271),
                    yt("2", "Rosanna", "Toto"), yt("2", "Rosanna", "Toto"),
                    yt("3", "Manic Monday", "The Bangles"),
                ]
            }
        )
        let songs = try await YouTubeRadio.songs(for: seed, services: services)
        #expect(songs.map(\.videoId) == ["2", "3"])
        #expect(asked.all == ["search:Africa Toto", "radio:FTQ"])
    }

    @Test func aSongYouTubeMusicDoesNotKnowIsReported() async {
        let services = YouTubeRadio.Services(search: { _ in [yt("x", "Autre chose", "Quelqu'un")] }, radio: { _ in [] })
        await #expect(throws: YouTubeRadio.Failure.unknownSong) {
            try await YouTubeRadio.songs(for: seed, services: services)
        }
    }

    @Test func aRadioIsCappedAtItsSize() {
        let many = (1...80).map { yt("v\($0)", "Titre \($0)", "Artiste \($0)") }
        #expect(YouTubeRadio.clean(many, seed: seed, seedVideoID: "FTQ").count == YouTubeRadio.size)
    }
}

private final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    func add(_ entry: String) { lock.withLock { entries.append(entry) } }
    var all: [String] { lock.withLock { entries } }
}
