import Foundation
import Testing
import TubeGuideTelemetry

@Suite("YouTubeURLVideoIDExtractor")
struct YouTubeURLVideoIDExtractorTests {
    private let extractor = YouTubeURLVideoIDExtractor()

    @Test("Extracts video IDs from all supported YouTube URL formats")
    func extractsSupportedFormats() {
        let cases: [(url: String, expectedID: String)] = [
            // Standard watch?v= URLs with and without extra query params / fragments
            ("https://www.youtube.com/watch?v=dQw4w9WgXcQ", "dQw4w9WgXcQ"),
            ("http://www.youtube.com/watch?v=dQw4w9WgXcQ", "dQw4w9WgXcQ"),
            ("https://youtube.com/watch?v=dQw4w9WgXcQ", "dQw4w9WgXcQ"),
            ("https://WWW.YOUTUBE.COM/watch?v=dQw4w9WgXcQ", "dQw4w9WgXcQ"),
            ("https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=10s", "dQw4w9WgXcQ"),
            ("https://www.youtube.com/watch?list=PL123456&v=abc_DEF-123&index=4&t=95s", "abc_DEF-123"),
            ("https://www.youtube.com/watch?v=dQw4w9WgXcQ#t=42s", "dQw4w9WgXcQ"),
            ("https://www.youtube.com/watch/?v=dQw4w9WgXcQ", "dQw4w9WgXcQ"),
            ("  https://www.youtube.com/watch?v=dQw4w9WgXcQ  \n", "dQw4w9WgXcQ"),

            // Mobile & YouTube Music
            ("https://m.youtube.com/watch?v=mOb1le_ID-9", "mOb1le_ID-9"),
            ("https://m.youtube.com/watch?v=mOb1le_ID-9&feature=youtu.be", "mOb1le_ID-9"),
            ("https://music.youtube.com/watch?v=Mu5ic_ID-01", "Mu5ic_ID-01"),
            ("https://music.youtube.com/watch?v=Mu5ic_ID-01&list=RDAMVMMu5ic_ID-01", "Mu5ic_ID-01"),

            // Short youtu.be links
            ("https://youtu.be/dQw4w9WgXcQ", "dQw4w9WgXcQ"),
            ("https://youtu.be/dQw4w9WgXcQ/", "dQw4w9WgXcQ"),
            ("https://youtu.be/dQw4w9WgXcQ?t=10s&si=abc123", "dQw4w9WgXcQ"),
            ("https://youtu.be/dQw4w9WgXcQ#t=10", "dQw4w9WgXcQ"),

            // Shorts
            ("https://www.youtube.com/shorts/Sh0rt_ID-12", "Sh0rt_ID-12"),
            ("https://www.youtube.com/shorts/Sh0rt_ID-12/", "Sh0rt_ID-12"),
            ("https://www.youtube.com/shorts/Sh0rt_ID-12?feature=share", "Sh0rt_ID-12"),
            ("https://m.youtube.com/shorts/Sh0rt_ID-12", "Sh0rt_ID-12"),

            // Embed & nocookie embed
            ("https://www.youtube.com/embed/Emb3d_ID-99", "Emb3d_ID-99"),
            ("https://www.youtube.com/embed/Emb3d_ID-99?autoplay=1&start=30", "Emb3d_ID-99"),
            ("https://www.youtube-nocookie.com/embed/Emb3d_ID-99", "Emb3d_ID-99"),

            // Live & general alphanumeric/-/_ IDs
            ("https://www.youtube.com/live/Liv3_ID-777", "Liv3_ID-777"),
            ("https://www.youtube.com/watch?v=vid_0001", "vid_0001")
        ]

        for testCase in cases {
            #expect(
                extractor.extractVideoID(from: testCase.url) == testCase.expectedID,
                "Expected \(testCase.expectedID) from \(testCase.url)"
            )
            #expect(
                YouTubeURLVideoIDExtractor.extractVideoID(from: testCase.url) == testCase.expectedID
            )
        }
    }

    @Test("Supports URL value overload")
    func supportsURLOverload() throws {
        let url = try #require(URL(string: "https://youtu.be/dQw4w9WgXcQ?t=15"))
        #expect(extractor.extractVideoID(from: url) == "dQw4w9WgXcQ")
        #expect(YouTubeURLVideoIDExtractor.extractVideoID(from: url) == "dQw4w9WgXcQ")
    }

    @Test("Rejects non-YouTube domains, playlist-only URLs, empty IDs, and malformed paths")
    func rejectsInvalidAndNonYouTubeURLs() {
        let rejectedURLs: [String] = [
            // Non-YouTube domains & domain-spoofing attempts
            "https://vimeo.com/123456789",
            "https://example.com/watch?v=dQw4w9WgXcQ",
            "https://notyoutube.com/watch?v=dQw4w9WgXcQ",
            "https://youtube.com.evil.com/watch?v=dQw4w9WgXcQ",
            "https://evil-youtu.be/dQw4w9WgXcQ",
            "https://www.google.com/url?q=https://www.youtube.com/watch?v=dQw4w9WgXcQ",

            // Playlist-only URLs without v=
            "https://www.youtube.com/playlist?list=PL1234567890",
            "https://www.youtube.com/watch?list=PL1234567890",
            "https://music.youtube.com/playlist?list=OLAK5uy_12345",
            "https://youtu.be/playlist?list=PL1234567890",
            "https://www.youtube.com/embed/videoseries?list=PL1234567890",

            // Empty or missing video IDs
            "https://www.youtube.com/watch",
            "https://www.youtube.com/watch?v=",
            "https://www.youtube.com/watch?v=&list=PL123",
            "https://youtu.be/",
            "https://youtu.be",
            "https://www.youtube.com/shorts/",
            "https://www.youtube.com/embed/",
            "https://www.youtube.com/",

            // Non-video YouTube pages
            "https://www.youtube.com/channel/UC1234567890",
            "https://www.youtube.com/@engineeringchannel",
            "https://www.youtube.com/post/UgkxAbCdEfGh",
            "https://www.youtube.com/feed/subscriptions",
            "https://www.youtube.com/results?search_query=swift+6",
            "https://www.youtube.com/shorts/abc12345678/extra",

            // Disallowed characters in video ID or disallowed schemes
            "https://www.youtube.com/watch?v=bad%20id",
            "https://www.youtube.com/watch?v=bad$id!",
            "https://www.youtube.com/watch?v=bad/id",
            "https://www.youtube.com/shorts/bad%2Fid",
            "ftp://www.youtube.com/watch?v=dQw4w9WgXcQ",
            "javascript:alert(1)",
            "",
            "   "
        ]

        for urlString in rejectedURLs {
            #expect(
                extractor.extractVideoID(from: urlString) == nil,
                "Expected nil for rejected URL: \(urlString)"
            )
        }
    }
}
