import CoreGraphics
import Testing
import TubeGuideMacHoverHUD

@Suite("VideoSurfaceClickDisambiguator", .serialized)
@MainActor
struct VideoSurfaceClickDisambiguatorTests {
    @Test("Single tap fires onSingleTap once after the window and never fires onDoubleTap")
    func singleTapFiresAfterWindow() async {
        let disambiguator = VideoSurfaceClickDisambiguator(doubleClickWindowSec: 0.06)
        var singleCount = 0
        var doubleCount = 0

        disambiguator.registerTap(
            at: CGPoint(x: 100, y: 100),
            onSingleTap: { singleCount += 1 },
            onDoubleTap: { doubleCount += 1 }
        )

        #expect(disambiguator.hasPendingSingleTap == true)
        #expect(singleCount == 0)
        #expect(doubleCount == 0)

        let deadline = ContinuousClock.now + .milliseconds(3000)
        while singleCount == 0 && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }

        #expect(singleCount == 1)
        #expect(doubleCount == 0)
        #expect(disambiguator.hasPendingSingleTap == false)
    }

    @Test("Double tap within window and distance fires onDoubleTap immediately and suppresses onSingleTap")
    func doubleTapSuppressesSingleTap() async {
        let disambiguator = VideoSurfaceClickDisambiguator(
            doubleClickWindowSec: 0.08,
            maxDoubleClickDistancePt: 24.0
        )
        var singleCount = 0
        var doubleCount = 0

        disambiguator.registerTap(
            at: CGPoint(x: 120, y: 80),
            onSingleTap: { singleCount += 1 },
            onDoubleTap: { doubleCount += 1 }
        )
        disambiguator.registerTap(
            at: CGPoint(x: 130, y: 86),
            onSingleTap: { singleCount += 1 },
            onDoubleTap: { doubleCount += 1 }
        )

        #expect(doubleCount == 1)
        #expect(singleCount == 0)
        #expect(disambiguator.hasPendingSingleTap == false)

        // Wait well past the double-click window to confirm single tap stays suppressed.
        try? await Task.sleep(for: .milliseconds(160))
        #expect(singleCount == 0)
        #expect(doubleCount == 1)
    }

    @Test("Triple tap fires onDoubleTap only once and leaves a fresh pending single tap")
    func tripleTapFiresDoubleOnce() async {
        let disambiguator = VideoSurfaceClickDisambiguator(doubleClickWindowSec: 0.06)
        var singleCount = 0
        var doubleCount = 0

        let point = CGPoint(x: 50, y: 50)
        for _ in 0..<3 {
            disambiguator.registerTap(
                at: point,
                onSingleTap: { singleCount += 1 },
                onDoubleTap: { doubleCount += 1 }
            )
        }

        #expect(doubleCount == 1)
        #expect(singleCount == 0)
        #expect(disambiguator.hasPendingSingleTap == true)

        disambiguator.cancel()
        #expect(disambiguator.hasPendingSingleTap == false)
    }

    @Test("Rapid taps farther than maxDoubleClickDistancePt do not trigger onDoubleTap")
    func distantTapsDoNotDoubleTap() async {
        let disambiguator = VideoSurfaceClickDisambiguator(
            doubleClickWindowSec: 0.08,
            maxDoubleClickDistancePt: 24.0
        )
        var singleCount = 0
        var doubleCount = 0

        disambiguator.registerTap(
            at: CGPoint(x: 10, y: 10),
            onSingleTap: { singleCount += 1 },
            onDoubleTap: { doubleCount += 1 }
        )
        // Farther than 24pt -> replaces pending tap instead of firing double tap
        disambiguator.registerTap(
            at: CGPoint(x: 80, y: 10),
            onSingleTap: { singleCount += 1 },
            onDoubleTap: { doubleCount += 1 }
        )

        #expect(doubleCount == 0)
        #expect(singleCount == 0)
        #expect(disambiguator.hasPendingSingleTap == true)

        // Third tap near the second point -> fires double tap
        disambiguator.registerTap(
            at: CGPoint(x: 84, y: 14),
            onSingleTap: { singleCount += 1 },
            onDoubleTap: { doubleCount += 1 }
        )

        #expect(doubleCount == 1)
        #expect(singleCount == 0)
        #expect(disambiguator.hasPendingSingleTap == false)
    }

    @Test("cancel suppresses pending single tap and clears hasPendingSingleTap")
    func cancelSuppressesPendingSingleTap() async {
        let disambiguator = VideoSurfaceClickDisambiguator(doubleClickWindowSec: 0.06)
        var singleCount = 0
        var doubleCount = 0

        disambiguator.registerTap(
            at: CGPoint(x: 40, y: 40),
            onSingleTap: { singleCount += 1 },
            onDoubleTap: { doubleCount += 1 }
        )
        #expect(disambiguator.hasPendingSingleTap == true)

        disambiguator.cancel()
        #expect(disambiguator.hasPendingSingleTap == false)

        try? await Task.sleep(for: .milliseconds(120))
        #expect(singleCount == 0)
        #expect(doubleCount == 0)
    }

    @Test("Zero doubleClickWindowSec executes onSingleTap synchronously")
    func zeroWindowExecutesSynchronously() {
        let disambiguator = VideoSurfaceClickDisambiguator(doubleClickWindowSec: 0)
        var singleCount = 0
        var doubleCount = 0

        disambiguator.registerTap(
            at: CGPoint(x: 20, y: 20),
            onSingleTap: { singleCount += 1 },
            onDoubleTap: { doubleCount += 1 }
        )

        #expect(singleCount == 1)
        #expect(doubleCount == 0)
        #expect(disambiguator.hasPendingSingleTap == false)
    }
}
