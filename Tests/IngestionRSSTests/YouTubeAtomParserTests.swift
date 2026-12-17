import Foundation
import Testing
import TubeGuideDomain
import TubeGuideIngestionRSS

@Suite("YouTubeAtomParser")
struct YouTubeAtomParserTests {
    private let parser = YouTubeAtomParser()

    @Test("Parses realistic multi-entry YouTube Atom XML with fractional and standard RFC3339 timestamps")
    func parsesRealisticMultiEntryFeed() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns:yt="http://www.youtube.com/xml/schemas/2015" xmlns:media="http://search.yahoo.com/mrss/" xmlns="http://www.w3.org/2005/Atom">
         <link rel="self" href="http://www.youtube.com/feeds/videos.xml?channel_id=UC_TEST_FEED"/>
         <id>yt:channel:UC_TEST_FEED</id>
         <yt:channelId>UC_TEST_FEED</yt:channelId>
         <title>Feed Channel Title Should Not Leak</title>
         <author>
          <name>Engineering Channel</name>
          <uri>https://www.youtube.com/channel/UC_TEST_FEED</uri>
         </author>
         <published>2015-01-01T00:00:00+00:00</published>
         <entry>
          <id>yt:video:abc123XYZ01</id>
          <yt:videoId>abc123XYZ01</yt:videoId>
          <yt:channelId>UC_TEST_FEED</yt:channelId>
          <title>Building a Silicon CPU &amp; Compiler</title>
          <link rel="alternate" href="https://www.youtube.com/watch?v=abc123XYZ01"/>
          <author>
           <name>Engineering Channel</name>
           <uri>https://www.youtube.com/channel/UC_TEST_FEED</uri>
          </author>
          <published>2026-12-10T15:30:00+00:00</published>
          <updated>2026-12-10T16:00:00+00:00</updated>
          <media:group>
           <media:title>Building a Silicon CPU &amp; Compiler</media:title>
           <media:thumbnail url="https://i2.ytimg.com/vi/abc123XYZ01/hqdefault.jpg" width="480" height="360"/>
           <media:thumbnail url="https://i2.ytimg.com/vi/abc123XYZ01/secondary.jpg" width="120" height="90"/>
           <media:description>Deep dive into CPU design &lt;Part 1&gt;.
        Includes Verilog &amp; timing diagrams.</media:description>
          </media:group>
         </entry>
         <entry>
          <id>yt:video:def456UVW02</id>
          <yt:videoId>def456UVW02</yt:videoId>
          <yt:channelId>UC_TEST_FEED</yt:channelId>
          <title>Fractional Seconds Upload</title>
          <published>2026-12-11T10:15:30.456Z</published>
          <media:group>
           <media:thumbnail url="https://i3.ytimg.com/vi/def456UVW02/hqdefault.jpg" width="480" height="360"/>
           <media:description><![CDATA[Published with fractional UTC timestamp & CDATA.]]></media:description>
          </media:group>
         </entry>
         <entry>
          <id>yt:video:ghi789RST03</id>
          <yt:videoId>ghi789RST03</yt:videoId>
          <yt:channelId>UC_TEST_FEED</yt:channelId>
          <title>Timezone Offset &amp; Microseconds</title>
          <published>2026-12-11T05:15:30.789123-05:00</published>
          <media:group>
           <media:thumbnail url="https://i4.ytimg.com/vi/ghi789RST03/hqdefault.jpg"/>
           <media:description>Same instant as UTC 10:15:30.</media:description>
          </media:group>
         </entry>
        </feed>
        """

        let stubs = try parser.parse(data: Data(xml.utf8), fallbackChannelId: "UC_FALLBACK")
        try #require(stubs.count == 3)

        let first = stubs[0]
        #expect(first.videoId == "abc123XYZ01")
        #expect(first.channelId == "UC_TEST_FEED")
        #expect(first.title == "Building a Silicon CPU & Compiler")
        #expect(first.publishedAt == 1_796_916_600) // 2026-12-10T15:30:00Z
        #expect(first.thumbnailURL == "https://i2.ytimg.com/vi/abc123XYZ01/hqdefault.jpg")
        #expect(first.description == "Deep dive into CPU design <Part 1>.\nIncludes Verilog & timing diagrams.")

        let second = stubs[1]
        #expect(second.videoId == "def456UVW02")
        #expect(second.channelId == "UC_TEST_FEED")
        #expect(second.title == "Fractional Seconds Upload")
        #expect(second.publishedAt == 1_796_984_130) // 2026-12-11T10:15:30Z
        #expect(second.thumbnailURL == "https://i3.ytimg.com/vi/def456UVW02/hqdefault.jpg")
        #expect(second.description == "Published with fractional UTC timestamp & CDATA.")

        let third = stubs[2]
        #expect(third.videoId == "ghi789RST03")
        #expect(third.publishedAt == second.publishedAt)
        #expect(third.thumbnailURL == "https://i4.ytimg.com/vi/ghi789RST03/hqdefault.jpg")
    }

    @Test("Falls back to yt:video:<id> from <id>, requested fallbackChannelId, feed channelId, and media:title")
    func fallbacksForVideoIdChannelIdTitleAndMissingOptionals() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom" xmlns:yt="http://www.youtube.com/xml/schemas/2015" xmlns:media="http://search.yahoo.com/mrss/">
         <yt:channelId>UC_FEED_LEVEL</yt:channelId>
         <entry>
          <id>yt:video:fallbackVid99</id>
          <title>Minimal Entry Without Optionals</title>
          <published>2026-12-12T00:00:00Z</published>
         </entry>
         <entry>
          <id>yt:video:mediaTitleVid00</id>
          <published>2026-12-12T01:00:00Z</published>
          <media:group>
           <media:title>Recovered From Media Title</media:title>
          </media:group>
         </entry>
        </feed>
        """

        let withFallback = try parser.parse(data: Data(xml.utf8), fallbackChannelId: "UC_REQUESTED_99")
        try #require(withFallback.count == 2)

        #expect(withFallback[0].videoId == "fallbackVid99")
        #expect(withFallback[0].channelId == "UC_REQUESTED_99")
        #expect(withFallback[0].title == "Minimal Entry Without Optionals")
        #expect(withFallback[0].publishedAt == 1_797_033_600) // 2026-12-12T00:00:00Z
        #expect(withFallback[0].thumbnailURL == nil)
        #expect(withFallback[0].description == nil)

        #expect(withFallback[1].videoId == "mediaTitleVid00")
        #expect(withFallback[1].title == "Recovered From Media Title")

        let withoutFallback = try parser.parse(data: Data(xml.utf8))
        try #require(withoutFallback.count == 2)
        #expect(withoutFallback[0].channelId == "UC_FEED_LEVEL")
    }

    @Test("Skips malformed entries gracefully while preserving valid sibling entries")
    func skipsMalformedEntriesGracefully() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns:yt="http://www.youtube.com/xml/schemas/2015" xmlns:media="http://search.yahoo.com/mrss/" xmlns="http://www.w3.org/2005/Atom">
         <entry>
          <id>urn:not-a-youtube-id</id>
          <title>Missing Video ID</title>
          <published>2026-12-12T00:00:00Z</published>
         </entry>
         <entry>
          <id>yt:video:</id>
          <title>Empty Video ID Suffix</title>
          <published>2026-12-12T00:30:00Z</published>
         </entry>
         <entry>
          <id>yt:video:validEntry01</id>
          <yt:videoId>  validEntry01  </yt:videoId>
          <yt:channelId>UC_GOOD</yt:channelId>
          <title>Valid Entry One</title>
          <published>2026-12-12T01:00:00Z</published>
          <media:group>
           <media:description>   </media:description>
          </media:group>
         </entry>
         <entry>
          <yt:videoId>badDateEntry</yt:videoId>
          <yt:channelId>UC_GOOD</yt:channelId>
          <title>Corrupt Timestamp</title>
          <published>not-an-iso8601-date</published>
         </entry>
         <entry>
          <yt:videoId>missingTitleEntry</yt:videoId>
          <yt:channelId>UC_GOOD</yt:channelId>
          <published>2026-12-12T02:00:00Z</published>
         </entry>
         <entry>
          <yt:videoId>validEntry02</yt:videoId>
          <yt:channelId>UC_GOOD</yt:channelId>
          <title>Valid Entry Two</title>
          <published>2026-12-12T03:00:00Z</published>
         </entry>
        </feed>
        """

        let stubs = try parser.parse(data: Data(xml.utf8), fallbackChannelId: "UC_GOOD")
        #expect(stubs.map(\.videoId) == ["validEntry01", "validEntry02"])
        #expect(stubs[0].description == nil)
        #expect(stubs[0].thumbnailURL == nil)
    }

    @Test("Returns empty list for a valid Atom feed with zero entries")
    func parsesEmptyFeed() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
         <title>Empty Channel</title>
        </feed>
        """

        let stubs = try parser.parse(data: Data(xml.utf8), fallbackChannelId: "UC_EMPTY")
        #expect(stubs.isEmpty)
    }

    @Test("Throws DomainError.decodingError on invalid or non-Atom XML")
    func throwsDecodingErrorOnInvalidXML() {
        let invalidPayloads: [Data] = [
            Data(),
            Data("not xml at all".utf8),
            Data("<feed><entry><title>Unclosed tag</feed>".utf8),
            Data("<html><body>Service Unavailable</body></html>".utf8)
        ]

        for payload in invalidPayloads {
            #expect {
                _ = try parser.parse(data: payload, fallbackChannelId: "UC_ERR")
            } throws: { error in
                guard case DomainError.decodingError = error else { return false }
                return true
            }
        }
    }
}
