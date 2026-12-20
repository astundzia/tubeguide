import CoreGraphics
import Foundation
import Testing
import TubeGuideDomain
import TubeGuideMacGuideGrid
import TubeGuideTestSupport

@Suite("GuideGridMath & NumericChannelTuner")
struct GuideGridMathTests {
    // MARK: - Timeline Window & 30-Minute Alignment

    @Test("makeWindow aligns startUnix down to 30-minute boundary and computes exact 8 pt/min default width")
    func makeWindowAlignmentAndDefaultZoom() {
        // 1_765_900_800 is an exact multiple of 1800 (981_056 * 1800)
        let alignedNow = 1_765_900_800
        let alignedWindow = GuideGridMath.makeWindow(now: alignedNow)

        #expect(alignedWindow.startUnix == alignedNow - ConfigConstants.epgPastHorizonSec)
        #expect(alignedWindow.startUnix % 1800 == 0)
        #expect(alignedWindow.endUnix == alignedNow + ConfigConstants.epgFutureHorizonSec)
        #expect(alignedWindow.pointsPerMinute == ConfigConstants.defaultEPGZoomPointsPerMinute)
        // 26 hours = 1560 minutes * 8 pt/min = 12,480 pt
        #expect(abs(alignedWindow.totalWidth - 12_480.0) < 0.001)
        #expect(abs(alignedWindow.halfHourWidth - 240.0) < 0.001)

        // Mid-interval timestamp (17 minutes 40 seconds past 30-min mark: +1060s)
        let unalignedNow = alignedNow + 1060
        let unalignedWindow = GuideGridMath.makeWindow(now: unalignedNow)
        #expect(unalignedWindow.startUnix == alignedNow - ConfigConstants.epgPastHorizonSec)
        #expect(unalignedWindow.startUnix % 1800 == 0)
        #expect(unalignedWindow.endUnix == unalignedNow + ConfigConstants.epgFutureHorizonSec)
        // Span = 93600 + 1060 = 94660s -> (94660 / 60) * 8 = 12621.3333...
        let expectedWidth = CGFloat((94_660.0 / 60.0) * 8.0)
        #expect(abs(unalignedWindow.totalWidth - expectedWidth) < 0.01)

        // 1 second before next boundary still aligns downward to previous 1800s boundary
        let justBeforeBoundary = alignedNow + 1799
        let justBeforeWindow = GuideGridMath.makeWindow(now: justBeforeBoundary)
        #expect(justBeforeWindow.startUnix == alignedNow - ConfigConstants.epgPastHorizonSec)

        // Negative timestamp edge case aligns downward
        #expect(GuideGridMath.alignDownToHalfHour(-1) == -1800)
        #expect(GuideGridMath.alignDownToHalfHour(-1800) == -1800)
        #expect(GuideGridMath.alignDownToHalfHour(0) == 0)
    }

    @Test("makeWindow supports custom zoom scales and falls back safely on invalid zoom")
    func makeWindowCustomZoomScales() {
        let now = 1_765_900_800

        let compact = GuideGridMath.makeWindow(now: now, pointsPerMinute: 4.0)
        #expect(abs(compact.totalWidth - 6_240.0) < 0.001)
        #expect(abs(compact.halfHourWidth - 120.0) < 0.001)

        let expanded = GuideGridMath.makeWindow(now: now, pointsPerMinute: 12.0)
        #expect(abs(expanded.totalWidth - 18_720.0) < 0.001)
        #expect(abs(expanded.halfHourWidth - 360.0) < 0.001)

        let invalidZero = GuideGridMath.makeWindow(now: now, pointsPerMinute: 0)
        #expect(invalidZero.pointsPerMinute == ConfigConstants.defaultEPGZoomPointsPerMinute)

        let invalidNaN = GuideGridMath.makeWindow(now: now, pointsPerMinute: .nan)
        #expect(invalidNaN.pointsPerMinute == ConfigConstants.defaultEPGZoomPointsPerMinute)
    }

    // MARK: - xOffset & Playhead Projection

    @Test("xOffset and playheadX compute exact horizontal coordinates and clamp out-of-range playhead")
    func xOffsetAndPlayheadProjection() {
        let now = 1_765_900_800
        let window = GuideGridMath.makeWindow(now: now) // start = now - 7200, end = now + 86400, 8 pt/min

        #expect(GuideGridMath.xOffset(for: window.startUnix, in: window) == 0)
        // 2 hours = 120 min * 8 pt/min = 960 pt
        #expect(abs(GuideGridMath.xOffset(for: now, in: window) - 960.0) < 0.001)
        #expect(abs(GuideGridMath.playheadX(now: now, in: window) - 960.0) < 0.001)
        #expect(abs(GuideGridMath.xOffset(for: window.endUnix, in: window) - window.totalWidth) < 0.001)

        // Playhead clamps to [0, totalWidth] if timestamp falls outside window
        #expect(GuideGridMath.playheadX(now: window.startUnix - 3600, in: window) == 0)
        #expect(abs(GuideGridMath.playheadX(now: window.endUnix + 3600, in: window) - window.totalWidth) < 0.001)
    }

    // MARK: - Slot Frame Clipping & Minimum Width

    @Test("slotFrame clips partially overlapping slots, enforces minimumWidth, and returns nil outside window")
    func slotFrameClippingAndEdgeCases() throws {
        let now = 1_765_900_800
        let window = GuideGridMath.makeWindow(now: now) // 8 pt/min, start = now - 7200, end = now + 86400

        // 1. Fully contained 30-minute slot starting at `now`
        let normal = try #require(
            GuideGridMath.slotFrame(startTime: now, endTime: now + 1800, in: window)
        )
        #expect(abs(normal.x - 960.0) < 0.001)
        #expect(abs(normal.width - 240.0) < 0.001)

        // 2. Slot partially before window start (starts 20 min before, ends 15 min after startUnix)
        let clippedLeading = try #require(
            GuideGridMath.slotFrame(
                startTime: window.startUnix - 1200,
                endTime: window.startUnix + 900,
                in: window
            )
        )
        #expect(clippedLeading.x == 0)
        // 15 minutes visible * 8 pt/min = 120 pt
        #expect(abs(clippedLeading.width - 120.0) < 0.001)

        // 3. Slot partially after window end (starts 20 min before endUnix, ends 40 min after endUnix)
        let clippedTrailing = try #require(
            GuideGridMath.slotFrame(
                startTime: window.endUnix - 1200,
                endTime: window.endUnix + 2400,
                in: window
            )
        )
        #expect(abs(clippedTrailing.x - (window.totalWidth - 160.0)) < 0.001)
        #expect(abs(clippedTrailing.width - 160.0) < 0.001)

        // 4. Slot spanning entire window clips to [0, totalWidth]
        let fullSpan = try #require(
            GuideGridMath.slotFrame(
                startTime: window.startUnix - 5000,
                endTime: window.endUnix + 5000,
                in: window
            )
        )
        #expect(fullSpan.x == 0)
        #expect(abs(fullSpan.width - window.totalWidth) < 0.001)

        // 5. Short 2-minute slot (16 pt raw) expands to minimumWidth (56 pt)
        let shortSlot = try #require(
            GuideGridMath.slotFrame(
                startTime: now,
                endTime: now + 120,
                in: window,
                minimumWidth: 56
            )
        )
        #expect(abs(shortSlot.x - 960.0) < 0.001)
        #expect(abs(shortSlot.width - 56.0) < 0.001)

        // 6. Trailing-edge sliver does not overflow window.totalWidth
        let trailingSliver = try #require(
            GuideGridMath.slotFrame(
                startTime: window.endUnix - 60,
                endTime: window.endUnix + 600,
                in: window,
                minimumWidth: 56
            )
        )
        #expect(abs(trailingSliver.x + trailingSliver.width - window.totalWidth) < 0.001)

        // 7. Completely before, completely after, touching boundary, or invalid returns nil
        #expect(GuideGridMath.slotFrame(startTime: window.startUnix - 3600, endTime: window.startUnix - 1, in: window) == nil)
        #expect(GuideGridMath.slotFrame(startTime: window.startUnix - 1800, endTime: window.startUnix, in: window) == nil)
        #expect(GuideGridMath.slotFrame(startTime: window.endUnix, endTime: window.endUnix + 1800, in: window) == nil)
        #expect(GuideGridMath.slotFrame(startTime: window.endUnix + 60, endTime: window.endUnix + 1800, in: window) == nil)
        #expect(GuideGridMath.slotFrame(startTime: now + 600, endTime: now + 600, in: window) == nil)
        #expect(GuideGridMath.slotFrame(startTime: now + 900, endTime: now + 300, in: window) == nil)
    }

    // MARK: - Half-Hour Markers Across 26-Hour Horizon

    @Test("halfHourMarkers produces exact 30-minute ticks across the 26-hour horizon (now-2h..now+24h)")
    func halfHourMarkersAcross26HourHorizon() {
        let alignedNow = 1_765_900_800
        let alignedWindow = GuideGridMath.makeWindow(now: alignedNow)
        let alignedMarkers = GuideGridMath.halfHourMarkers(in: alignedWindow)

        // 26 hours * 2 half-hours/hour = 52 markers
        #expect(alignedMarkers.count == 52)
        #expect(alignedMarkers.first == alignedWindow.startUnix)
        #expect(alignedMarkers.last == alignedWindow.endUnix - 1800)

        for idx in alignedMarkers.indices {
            #expect(alignedMarkers[idx] % 1800 == 0)
            if idx > 0 {
                #expect(alignedMarkers[idx] - alignedMarkers[idx - 1] == 1800)
            }
        }

        // Unaligned `now` (+15 min) spans 26h 15m -> 53 half-hour markers covering up to endUnix
        let unalignedNow = alignedNow + 900
        let unalignedWindow = GuideGridMath.makeWindow(now: unalignedNow)
        let unalignedMarkers = GuideGridMath.halfHourMarkers(in: unalignedWindow)
        #expect(unalignedMarkers.count == 53)
        #expect(unalignedMarkers.first == unalignedWindow.startUnix)
        #expect(unalignedMarkers.allSatisfy { $0 % 1800 == 0 && $0 >= unalignedWindow.startUnix && $0 < unalignedWindow.endUnix })

        // Manually constructed unaligned TimelineWindow starts at first 1800s tick >= startUnix
        let manual = TimelineWindow(startUnix: 1000, endUnix: 5400, pointsPerMinute: 8.0)
        #expect(GuideGridMath.halfHourMarkers(in: manual) == [1800, 3600])
    }

    // MARK: - High-Scale Performance (300 Channels x 48 Slots)

    @Test("300-channel x 48-slot layout computation executes well within interactive frame budgets")
    func layoutPerformance300ChannelsBy48Slots() {
        let now = 1_765_900_800
        let window = GuideGridMath.makeWindow(now: now)
        let channelCount = 300
        let slotsPerChannel = 48

        // Pre-build 300 channels * 48 half-hour slots (14,400 slots total)
        var gridSlots: [[EPGSlot]] = []
        gridSlots.reserveCapacity(channelCount)
        for ch in 0..<channelCount {
            let themeId = "theme-\(ch)"
            var row: [EPGSlot] = []
            row.reserveCapacity(slotsPerChannel)
            for s in 0..<slotsPerChannel {
                let start = window.startUnix + (s * 1800)
                let end = start + 1800
                row.append(
                    EPGSlot(
                        slotId: Int64(ch * slotsPerChannel + s),
                        themeId: themeId,
                        videoId: "v-\(ch)-\(s)",
                        startTime: start,
                        endTime: end,
                        curationScore: 0.75
                    )
                )
            }
            gridSlots.append(row)
        }

        let startClock = ContinuousClock.now
        var computedCount = 0
        var totalAccumulatedWidth: CGFloat = 0

        for row in gridSlots {
            for slot in row {
                if let frame = GuideGridMath.slotFrame(for: slot, in: window) {
                    computedCount += 1
                    totalAccumulatedWidth += frame.width
                }
            }
        }
        let elapsed = ContinuousClock.now - startClock

        #expect(computedCount == channelCount * slotsPerChannel)
        #expect(abs(totalAccumulatedWidth - CGFloat(channelCount * slotsPerChannel) * 240.0) < 1.0)
        // Must complete far under 250ms even in unoptimized debug test builds
        #expect(elapsed < .milliseconds(250))
    }

    // MARK: - NumericChannelTuner State Machine

    @Test("NumericChannelTuner supports 2-digit immediate tune, single-digit commit, non-digit rejection, notFound, and reset")
    func numericChannelTunerLifecycle() {
        let ch02 = TestFixtures.theme(id: "t-2", channelNumber: 2, name: "Tech & Hardware")
        let ch04 = TestFixtures.theme(id: "t-4", channelNumber: 4, name: "Science & Space")
        let ch12 = TestFixtures.theme(id: "t-12", channelNumber: 12, name: "Documentaries")
        var inactive09 = TestFixtures.theme(id: "t-9", channelNumber: 9, name: "Archived")
        inactive09.isActive = false
        let themes = [ch02, ch04, ch12, inactive09]

        var tuner = NumericChannelTuner()

        // 1. 2-digit immediate tune: "0" then "4" -> CH 04
        #expect(tuner.append(digit: "0", themes: themes) == .pending(buffer: "0"))
        #expect(tuner.buffer == "0")
        #expect(tuner.append(digit: "4", themes: themes) == .tuned(ch04))
        #expect(tuner.buffer.isEmpty)

        // 2. Non-digit rejection preserves buffer cleanly
        #expect(tuner.append(digit: "a", themes: themes) == .pending(buffer: ""))
        #expect(tuner.append(digit: " ", themes: themes) == .pending(buffer: ""))
        #expect(tuner.append(digit: "1", themes: themes) == .pending(buffer: "1"))
        #expect(tuner.append(digit: "x", themes: themes) == .pending(buffer: "1"))
        #expect(tuner.append(digit: "!", themes: themes) == .pending(buffer: "1"))
        // Non-ASCII digit (Arabic-Indic digit 2: \u{0662}) rejected
        #expect(tuner.append(digit: "\u{0662}", themes: themes) == .pending(buffer: "1"))
        #expect(tuner.append(digit: "2", themes: themes) == .tuned(ch12))
        #expect(tuner.buffer.isEmpty)

        // 3. Single-digit timeout commit: "4" -> commit -> CH 04
        #expect(tuner.append(digit: "4", themes: themes) == .pending(buffer: "4"))
        #expect(tuner.commit(themes: themes) == ch04)
        #expect(tuner.buffer.isEmpty)
        #expect(tuner.commit(themes: themes) == nil)

        // 4. Missing channel -> .notFound and buffer cleared
        #expect(tuner.append(digit: "9", themes: themes) == .pending(buffer: "9"))
        #expect(tuner.append(digit: "9", themes: themes) == .notFound(buffer: "99"))
        #expect(tuner.buffer.isEmpty)

        // 5. Inactive theme (CH 09) is NOT tuned
        #expect(tuner.append(digit: "0", themes: themes) == .pending(buffer: "0"))
        #expect(tuner.append(digit: "9", themes: themes) == .notFound(buffer: "09"))

        // 6. reset() clears pending buffer
        #expect(tuner.append(digit: "0", themes: themes) == .pending(buffer: "0"))
        tuner.reset()
        #expect(tuner.buffer.isEmpty)
        #expect(tuner.commit(themes: themes) == nil)
    }

    // MARK: - Formatting Helpers

    @Test("GuideGridFormatting formats audio telemetry, numeric OSD labels, and footer sync labels")
    func formattingHelpers() {
        let activeTelemetry = PlayerTelemetry(
            videoId: "vid_123",
            currentTimeSec: 120,
            durationSec: 900,
            isPlaying: true,
            loudnessGainDb: 4.2,
            estimatedLUFS: -16.0
        )

        #expect(
            GuideGridFormatting.audioNormalizationBadge(mode: .standardBroadcast, telemetry: activeTelemetry)
                == "Norm: +4.2 dB • -16 LUFS"
        )
        #expect(
            GuideGridFormatting.audioNormalizationBadge(mode: .off, telemetry: activeTelemetry)
                == "Audio Norm: Off"
        )

        let nightTelemetry = PlayerTelemetry(
            videoId: "vid_123",
            loudnessGainDb: -1.5,
            estimatedLUFS: -14.0
        )
        #expect(
            GuideGridFormatting.audioNormalizationBadge(mode: .lateNightBoost, telemetry: nightTelemetry)
                == "Night: -1.5 dB • -14 LUFS"
        )

        let idleTelemetry = PlayerTelemetry()
        #expect(
            GuideGridFormatting.audioNormalizationBadge(mode: .lateNightBoost, telemetry: idleTelemetry)
                == "Night: +0.0 dB • -14 LUFS"
        )

        #expect(GuideGridFormatting.numericOSDLabel(for: "") == "")
        #expect(GuideGridFormatting.numericOSDLabel(for: "4") == "CH 4_")
        #expect(GuideGridFormatting.numericOSDLabel(for: "04") == "CH 04")

        #expect(
            GuideGridFormatting.footerSyncLabel(
                isPremiumSignedIn: true,
                syncStatus: CloudSyncStatus(isEnabled: true, accountAvailable: true),
                isLoading: false
            ) == "Premium & iCloud Synced"
        )
        #expect(
            GuideGridFormatting.footerSyncLabel(
                isPremiumSignedIn: false,
                syncStatus: CloudSyncStatus(),
                isLoading: false
            ) == "Sign In for Premium"
        )
        #expect(
            GuideGridFormatting.footerSyncLabel(
                isPremiumSignedIn: true,
                syncStatus: CloudSyncStatus(lastError: "Network unavailable"),
                isLoading: false
            ) == "Sync Error"
        )
        #expect(
            GuideGridFormatting.footerSyncLabel(
                isPremiumSignedIn: true,
                syncStatus: CloudSyncStatus(),
                isLoading: true
            ) == "Refreshing Guide…"
        )

        #expect(
            GuideGridFormatting.footerStatusDisplayText(
                isPremiumSignedIn: true,
                syncStatus: CloudSyncStatus(),
                isLoading: true,
                syncActivitySubtitle: "Actively refreshing 3 channels — Zero-Quota RSS Feeds"
            ) == "Actively refreshing 3 channels — Zero-Quota RSS Feeds"
        )
        #expect(
            GuideGridFormatting.footerStatusDisplayText(
                isPremiumSignedIn: true,
                syncStatus: CloudSyncStatus(),
                isLoading: true,
                syncActivitySubtitle: nil
            ) == "Refreshing Guide…"
        )
        #expect(
            GuideGridFormatting.footerStatusDisplayText(
                isPremiumSignedIn: true,
                syncStatus: CloudSyncStatus(isEnabled: true, accountAvailable: true),
                isLoading: false,
                syncActivitySubtitle: "Actively refreshing 2 channels"
            ) == "Premium & iCloud Synced • Actively refreshing 2 channels"
        )
        #expect(
            GuideGridFormatting.footerStatusDisplayText(
                isPremiumSignedIn: true,
                syncStatus: CloudSyncStatus(isEnabled: true, accountAvailable: true),
                isLoading: false,
                syncActivitySubtitle: "   "
            ) == "Premium & iCloud Synced"
        )
    }

    @Test("makeFutureWindow starts strictly at now with zero past timeline and clips airing slots at x = 0")
    func makeFutureWindowFromNowIntoFutureOnly() throws {
        // 12 minutes past a half-hour boundary (+720s)
        let boundary = 1_765_900_800
        let now = boundary + 720
        let window = GuideGridMath.makeFutureWindow(now: now)

        #expect(window.startUnix == now)
        #expect(window.endUnix == now + ConfigConstants.epgFutureHorizonSec)
        #expect(GuideGridMath.playheadX(now: now, in: window) == 0)

        // Past slot that ended at or before `now` is excluded (nil)
        #expect(GuideGridMath.slotFrame(startTime: now - 1800, endTime: now, in: window) == nil)
        #expect(GuideGridMath.slotFrame(startTime: now - 3600, endTime: now - 600, in: window) == nil)

        // Currently airing slot starting 10m ago and ending 20m from now clips cleanly to x = 0, width = 160 pt
        let airing = try #require(
            GuideGridMath.slotFrame(startTime: now - 600, endTime: now + 1200, in: window)
        )
        #expect(airing.x == 0)
        #expect(abs(airing.width - 160.0) < 0.001)

        // First future half-hour marker is 18 minutes ahead (18 * 8 = 144 pt)
        let markers = GuideGridMath.halfHourMarkers(in: window)
        #expect(markers.first == boundary + 1800)
        #expect(abs(GuideGridMath.xOffset(for: markers[0], in: window) - 144.0) < 0.001)
    }

    @Test("rowSlotFrames prevents short-slot ZStack overlap and TimelineWindow/slotFrame guard non-finite widths")
    func rowSlotFramesPreventOverlapAndGuardNonFiniteWidths() throws {
        let now = 1_765_900_800
        // Compact zoom (4 pt/min): a 3-minute slot is only 12 pt wide (< 56 pt default minimumWidth)
        let window = TimelineWindow(startUnix: now, endUnix: now + 3600, pointsPerMinute: 4.0)
        let slot1 = EPGSlot(themeId: "t1", videoId: "short_1", startTime: now, endTime: now + 180, curationScore: 0.9)
        let slot2 = EPGSlot(themeId: "t1", videoId: "next_2", startTime: now + 180, endTime: now + 1980, curationScore: 0.8)

        let rowFrames = GuideGridMath.rowSlotFrames(for: [slot1, slot2], in: window)
        #expect(rowFrames.count == 2)
        // Slot 1's right edge MUST NOT extend past Slot 2's left edge
        #expect(rowFrames[0].x + rowFrames[0].width <= rowFrames[1].x + 0.001)
        #expect(abs(rowFrames[0].width - 12.0) < 0.001)

        // Non-finite totalWidth and minimumWidth are sanitized cleanly
        let infWindow = TimelineWindow(startUnix: now, endUnix: now + 3600, pointsPerMinute: 8.0, totalWidth: .infinity)
        #expect(infWindow.totalWidth.isFinite && infWindow.totalWidth > 0)
        let safeFrame = try #require(
            GuideGridMath.slotFrame(for: slot1, in: window, minimumWidth: .infinity)
        )
        #expect(safeFrame.width.isFinite && safeFrame.width > 0)
    }
}
