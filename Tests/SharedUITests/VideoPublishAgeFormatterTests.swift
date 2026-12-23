import Foundation
import Testing
import TubeGuideDomain
import TubeGuideSharedUI
import TubeGuideTestSupport

@Suite("Video Publish Age Formatter & Gemini/Tag Provenance")
struct VideoPublishAgeFormatterTests {

    @Test("Formats minutes, hours, days, exact publish date at >= 14d, and 72h NEW badge threshold")
    func formatsAgesAndNewThreshold() {
        let utc = TimeZone(secondsFromGMT: 0)!
        // Reference timestamp: 2026-12-23 18:00:00 UTC
        var comps = DateComponents()
        comps.year = 2026
        comps.month = 12
        comps.day = 23
        comps.hour = 18
        comps.timeZone = utc
        let now = Int(Calendar(identifier: .gregorian).date(from: comps)!.timeIntervalSince1970)

        let justNow = VideoPublishAgeFormatter.format(publishedAt: now - 30, now: now, timeZone: utc)
        #expect(justNow?.label == "Just now")
        #expect(justNow?.isNew == true)
        #expect(justNow?.isExactDate == false)

        let minsAgo = VideoPublishAgeFormatter.format(publishedAt: now - 18 * 60, now: now, timeZone: utc)
        #expect(minsAgo?.label == "18m ago")
        #expect(minsAgo?.isNew == true)

        let hoursAgo = VideoPublishAgeFormatter.format(publishedAt: now - 6 * 3600, now: now, timeZone: utc)
        #expect(hoursAgo?.label == "6h ago")
        #expect(hoursAgo?.isNew == true)

        let twoDaysAgo = VideoPublishAgeFormatter.format(publishedAt: now - 48 * 3600, now: now, timeZone: utc)
        #expect(twoDaysAgo?.label == "2d ago")
        #expect(twoDaysAgo?.isNew == true)

        let fiveDaysAgo = VideoPublishAgeFormatter.format(publishedAt: now - 5 * 86_400, now: now, timeZone: utc)
        #expect(fiveDaysAgo?.label == "5d ago")
        #expect(fiveDaysAgo?.isNew == false)
        #expect(fiveDaysAgo?.isExactDate == false)

        let twentyDaysAgo = VideoPublishAgeFormatter.format(publishedAt: now - 20 * 86_400, now: now, timeZone: utc)
        #expect(twentyDaysAgo?.label == "Dec 3, 2026")
        #expect(twentyDaysAgo?.exactDateLabel == "Dec 3, 2026")
        #expect(twentyDaysAgo?.isNew == false)
        #expect(twentyDaysAgo?.isExactDate == true)

        // Epoch / uninitialized timestamp returns nil.
        #expect(VideoPublishAgeFormatter.format(publishedAt: 0, now: now, timeZone: utc) == nil)
    }

    @Test("GuideViewModel.resolveProvenanceDetail produces distinct Gemini and Tag Feed styles")
    @MainActor
    func resolvesGeminiAndTagFeedProvenance() {
        let now = 1_760_000_000
        let video = TestFixtures.video(id: "v1", channelId: "UC_1", publishedAt: now - 10 * 86_400)

        let geminiAssignment = SmartThemeAssignment(
            videoId: "v1",
            themeId: "starter-tech-hardware",
            confidence: 0.92,
            reason: "Gemini match for Tech & Hardware (92%)",
            assignedAt: now,
            source: .geminiDecisions,
            modelName: "gemini-decision-2",
            modelConfidence: 0.92
        )
        let geminiProv = GuideViewModel.resolveProvenanceDetail(
            video: video,
            themeId: "starter-tech-hardware",
            feedSignals: [FeedSignal(videoId: "v1", source: .homeFeed, rank: 0, seenAt: now)],
            smartAssignment: geminiAssignment,
            now: now
        )
        #expect(geminiProv.badge == "Gemini • 92%")
        #expect(geminiProv.style == .geminiDecision)
        #expect(geminiProv.detail?.contains("gemini-decision-2") == true)

        let tagProv = GuideViewModel.resolveProvenanceDetail(
            video: video,
            themeId: "starter-tech-hardware",
            feedSignals: [FeedSignal(videoId: "v1", source: .channelTag, rank: 0, topicLabel: "#linux", seenAt: now)],
            smartAssignment: nil,
            now: now
        )
        #expect(tagProv.badge == "Tag Feed")
        #expect(tagProv.style == .tagFeed)
        #expect(tagProv.detail?.contains("#linux") == true)
    }
}
