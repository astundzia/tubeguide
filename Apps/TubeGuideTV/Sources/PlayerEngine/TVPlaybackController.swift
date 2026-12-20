import AVFoundation
import CoreMedia
import Foundation
import Observation
import os
import TubeGuideAudioDSP
import TubeGuideDomain

/// Thread-safe holder for tasks, KVO observations, and NotificationCenter tokens so
/// `TVPlaybackController.deinit` cleans up deterministically under Swift 6 strict concurrency.
private final class PlaybackCleanupBox: @unchecked Sendable {
    private struct State {
        var resolveTask: Task<StreamResolution, Error>?
        var audioMixTask: Task<Void, Never>?
        var heartbeatTask: Task<Void, Never>?
        var stallTask: Task<Void, Never>?
        var unplayableTask: Task<Void, Never>?
        var statusObservation: NSKeyValueObservation?
        var timeControlObservation: NSKeyValueObservation?
        var notificationTokens: [NSObjectProtocol] = []
    }

    private let lock = OSAllocatedUnfairLock(uncheckedState: State())

    func setResolveTask(_ task: Task<StreamResolution, Error>?) {
        let old = lock.withLockUnchecked { state -> Task<StreamResolution, Error>? in
            defer { state.resolveTask = task }
            return state.resolveTask
        }
        old?.cancel()
    }

    func setAudioMixTask(_ task: Task<Void, Never>?) {
        let old = lock.withLockUnchecked { state -> Task<Void, Never>? in
            defer { state.audioMixTask = task }
            return state.audioMixTask
        }
        old?.cancel()
    }

    func setHeartbeatTask(_ task: Task<Void, Never>?) {
        let old = lock.withLockUnchecked { state -> Task<Void, Never>? in
            defer { state.heartbeatTask = task }
            return state.heartbeatTask
        }
        old?.cancel()
    }

    func setStallTask(_ task: Task<Void, Never>?) {
        let old = lock.withLockUnchecked { state -> Task<Void, Never>? in
            defer { state.stallTask = task }
            return state.stallTask
        }
        old?.cancel()
    }

    func hasActiveStallTask() -> Bool {
        lock.withLockUnchecked { $0.stallTask != nil }
    }

    func setUnplayableTask(_ task: Task<Void, Never>?) {
        let old = lock.withLockUnchecked { state -> Task<Void, Never>? in
            defer { state.unplayableTask = task }
            return state.unplayableTask
        }
        old?.cancel()
    }

    func hasActiveUnplayableTask() -> Bool {
        lock.withLockUnchecked { $0.unplayableTask != nil }
    }

    func setItemObservers(
        status: NSKeyValueObservation?,
        timeControl: NSKeyValueObservation?,
        notifications: [NSObjectProtocol]
    ) {
        let old = lock.withLockUnchecked { state -> (NSKeyValueObservation?, NSKeyValueObservation?, [NSObjectProtocol]) in
            let prev = (state.statusObservation, state.timeControlObservation, state.notificationTokens)
            state.statusObservation = status
            state.timeControlObservation = timeControl
            state.notificationTokens = notifications
            return prev
        }
        old.0?.invalidate()
        old.1?.invalidate()
        for token in old.2 { NotificationCenter.default.removeObserver(token) }
    }

    func cleanupAll() {
        let snapshot = lock.withLockUnchecked { state -> State in
            defer { state = State() }
            return state
        }
        snapshot.resolveTask?.cancel()
        snapshot.audioMixTask?.cancel()
        snapshot.heartbeatTask?.cancel()
        snapshot.stallTask?.cancel()
        snapshot.unplayableTask?.cancel()
        snapshot.statusObservation?.invalidate()
        snapshot.timeControlObservation?.invalidate()
        for token in snapshot.notificationTokens { NotificationCenter.default.removeObserver(token) }
    }
}

/// Native tvOS/macOS `AVPlayer` playback engine integrating InnerTube HLS stream resolution,
/// monotonic channel-surf cancellation, CoreAudio `-16 LUFS` `MTAudioProcessingTap` loudness
/// attachment, dual-observer SponsorBlock zero-tolerance skipping, 30s watchtime heartbeats,
/// and 3-second automatic unplayable-video recovery.
@MainActor
@Observable
public final class TVPlaybackController {
    public typealias AudioMixFactory = @MainActor (
        AVAsset,
        AudioNormalizationMode,
        Double?
    ) async throws -> (audioMix: AVAudioMix, handle: CoreAudioLoudnessTapHandle)

    // MARK: - Observable Playback State

    public let player: AVPlayer
    public private(set) var currentResolution: StreamResolution?
    public private(set) var activeVideoId: String?
    public private(set) var isLoadingStream: Bool = false
    public private(set) var isPlaying: Bool = false
    public private(set) var currentTimeSec: Double = 0
    public private(set) var durationSec: Double = 0
    public private(set) var appliedGainDb: Double = 0
    public private(set) var activeAudioMode: AudioNormalizationMode = .standardBroadcast
    public private(set) var activeUndoToast: SponsorSkipUndoToast?
    public private(set) var pendingSponsorPrompt: SponsorSegment?
    public private(set) var playbackError: String?

    @ObservationIgnored public private(set) var audioTapHandle: CoreAudioLoudnessTapHandle?
    @ObservationIgnored public let sponsorCoordinator: SponsorBlockAVCoordinator

    // MARK: - Lifecycle Callbacks

    @ObservationIgnored public var onUnplayableVideo: (@MainActor (String) -> Void)?
    /// Fired when sustained buffering/network stall exceeds `stallRecoveryDelaySec` without
    /// permanently marking the video `is_unavailable = 1` in SQLite.
    @ObservationIgnored public var onPlaybackStalled: (@MainActor (String) -> Void)?
    @ObservationIgnored public var onVideoEnded: (@MainActor () -> Void)?
    @ObservationIgnored public var onSponsorSkip: (@MainActor (SponsorSkipEvent) -> Void)?
    @ObservationIgnored public var onTelemetryUpdate: (@MainActor (PlayerTelemetry) -> Void)?

    // MARK: - Internal State

    @ObservationIgnored private let streamResolver: any StreamResolving
    @ObservationIgnored private let heartbeatReporter: (any WatchtimeHeartbeatReporting)?
    @ObservationIgnored private let heartbeatIntervalSec: TimeInterval
    @ObservationIgnored private let unplayableDelaySec: TimeInterval
    @ObservationIgnored private let stallRecoveryDelaySec: TimeInterval
    @ObservationIgnored private let audioMixFactory: AudioMixFactory
    @ObservationIgnored private let usesCustomAudioMixFactory: Bool
    @ObservationIgnored private let cleanupBox = PlaybackCleanupBox()

    @ObservationIgnored internal private(set) var loadGeneration: UInt64 = 0
    @ObservationIgnored private var lastHeartbeatTimeSec: Double = 0
    @ObservationIgnored private var lastObservedProgressSec: Double = 0
    @ObservationIgnored private var didReportUnplayableForGeneration: Bool = false
    @ObservationIgnored private var didFlushTerminalHeartbeat: Bool = false
    @ObservationIgnored private var pendingJumpToLiveEdge: Bool = false
    @ObservationIgnored private var pendingInitialStartSeconds: Double?
    @ObservationIgnored private var latestSponsorSegmentsForActiveVideo: (videoId: String, segments: [SponsorSegment])?
    @ObservationIgnored private var didAttachAudioMixForGeneration: Bool = false
    @ObservationIgnored private var activeCreatorLoudnessLUFS: Double?
    @ObservationIgnored private var lastFlushTask: Task<Void, Never>?

    public init(
        streamResolver: any StreamResolving,
        heartbeatReporter: (any WatchtimeHeartbeatReporting)? = nil,
        player: AVPlayer = AVPlayer(),
        heartbeatIntervalSec: TimeInterval = TimeInterval(ConfigConstants.innerTubeWatchtimeHeartbeatSec),
        unplayableDelaySec: TimeInterval = TimeInterval(ConfigConstants.unplayableAutoReplaceDelaySec),
        stallRecoveryDelaySec: TimeInterval = 15.0,
        undoToastDurationSec: TimeInterval = AVSponsorSkipEngine.undoToastDurationSec,
        audioMixFactory: AudioMixFactory? = nil
    ) {
        self.streamResolver = streamResolver
        self.heartbeatReporter = heartbeatReporter
        self.player = player
        self.heartbeatIntervalSec = max(0.05, heartbeatIntervalSec)
        self.unplayableDelaySec = max(0.0, unplayableDelaySec)
        self.stallRecoveryDelaySec = max(1.0, stallRecoveryDelaySec)
        self.sponsorCoordinator = SponsorBlockAVCoordinator(undoToastDurationSec: undoToastDurationSec)
        self.usesCustomAudioMixFactory = (audioMixFactory != nil)
        self.audioMixFactory = audioMixFactory ?? { asset, mode, creatorLoudnessDb in
            try await CoreAudioLoudnessTapFactory.makeAudioMix(
                for: asset,
                mode: mode,
                creatorLoudnessDb: creatorLoudnessDb
            )
        }
        bindSponsorCoordinatorCallbacks()
    }

    deinit {
        cleanupBox.cleanupAll()
    }

    public var telemetry: PlayerTelemetry {
        let tapTelemetry = audioTapHandle?.currentTelemetry()
        return PlayerTelemetry(
            videoId: activeVideoId ?? "",
            currentTimeSec: currentTimeSec,
            durationSec: durationSec,
            isPlaying: isPlaying,
            isMuted: player.isMuted,
            qualityLabel: currentResolution?.profileUsed.rawValue ?? "",
            loudnessGainDb: appliedGainDb,
            estimatedLUFS: tapTelemetry?.estimatedLUFS ?? activeAudioMode.targetLUFS,
            isUnavailable: playbackError != nil
        )
    }

    /// Resolves `videoId`, attaches CoreAudio loudness DSP and SponsorBlock observers, seeks cleanly,
    /// starts playback, and begins periodic watchtime heartbeats. Rapid channel surfs cancel stale loads.
    public func loadSlot(
        videoId: String,
        startSeconds: Double = 0,
        jumpToLiveEdgeIfLive: Bool = true,
        segments: [SponsorSegment] = [],
        settings: CurationSettings = CurationSettings(),
        audioMode: AudioNormalizationMode = .standardBroadcast
    ) async {
        loadGeneration &+= 1
        let generation = loadGeneration

        flushOutgoingHeartbeatIfNeeded()
        teardownCurrentPlayback(clearState: false)

        let safeStartSec = (startSeconds.isFinite && startSeconds > 0.0) ? startSeconds : 0.0
        prepareLoadingState(videoId: videoId, startSeconds: safeStartSec, audioMode: audioMode)
        latestSponsorSegmentsForActiveVideo = (videoId, segments)

        let resolver = self.streamResolver
        let resolveTask = Task<StreamResolution, Error> {
            try await resolver.resolveStream(videoId: videoId)
        }
        cleanupBox.setResolveTask(resolveTask)

        let resolution: StreamResolution
        do {
            resolution = try await resolveTask.value
        } catch is CancellationError {
            guard generation == loadGeneration else { return }
            isLoadingStream = false
            return
        } catch {
            guard generation == loadGeneration else { return }
            isLoadingStream = false
            playbackError = error.localizedDescription
            // Only permanently blacklist (`is_unavailable = 1`) on terminal per-video errors
            // (e.g., UNPLAYABLE / AGE_CHECK_REQUIRED / notFound). Never wipe healthy videos
            // on transient network outages, HTTP 401/429, or auth failures.
            if Self.isTerminalPerVideoError(error) {
                scheduleUnplayableRecovery(for: videoId, generation: generation)
            }
            onTelemetryUpdate?(telemetry)
            return
        }

        guard generation == loadGeneration, !Task.isCancelled else { return }

        await configureResolvedStream(
            resolution: resolution,
            requestedVideoId: videoId,
            startSeconds: safeStartSec,
            jumpToLiveEdgeIfLive: jumpToLiveEdgeIfLive,
            segments: segments,
            settings: settings,
            audioMode: audioMode,
            generation: generation
        )
    }

    /// Toggles between playing and paused states, flushing a watchtime heartbeat on pause.
    public func togglePlayPause() {
        guard currentResolution != nil || player.currentItem != nil else { return }
        if isPlaying {
            player.pause()
            isPlaying = false
            if let resolution = currentResolution {
                let start = lastHeartbeatTimeSec
                let end = max(start, currentTimeSec)
                lastHeartbeatTimeSec = end
                enqueueWatchtimeFlush(resolution: resolution, startSec: start, endSec: end, isPlaying: false)
            }
        } else {
            player.play()
            isPlaying = true
        }
        onTelemetryUpdate?(telemetry)
    }

    /// Seeks cleanly to `seconds` and enforces SponsorBlock's 10-second manual-scrub grace lock.
    public func seek(to seconds: Double) {
        guard seconds.isFinite else { return }
        let clamped = durationSec > 0.0 ? min(max(0.0, seconds), durationSec) : max(0.0, seconds)
        pendingInitialStartSeconds = nil
        sponsorCoordinator.recordManualScrub(to: clamped)
        currentTimeSec = clamped
        lastHeartbeatTimeSec = clamped
        lastObservedProgressSec = clamped

        let targetTime = CMTime(seconds: clamped, preferredTimescale: AVSponsorSkipEngine.boundaryTimescale)
        player.seek(to: targetTime, toleranceBefore: .zero, toleranceAfter: .zero)
        onTelemetryUpdate?(telemetry)
    }

    /// Live-switches the CoreAudio `-16 LUFS` normalization mode without recreating `AVPlayerItem`.
    public func setAudioMode(_ mode: AudioNormalizationMode) {
        activeAudioMode = mode
        audioTapHandle?.setMode(mode)
        appliedGainDb = audioTapHandle?.currentAppliedGainDb() ?? 0.0
        onTelemetryUpdate?(telemetry)
    }

    public func updateSponsorSegments(_ segments: [SponsorSegment]) {
        if let activeVideoId {
            latestSponsorSegmentsForActiveVideo = (activeVideoId, segments)
        }
        sponsorCoordinator.updateSegments(segments)
    }

    public func updateSponsorSettings(_ settings: CurationSettings) {
        sponsorCoordinator.updateSettings(settings)
    }

    @discardableResult
    public func confirmPromptedSponsorSkip() -> SponsorSkipEvent? {
        let event = sponsorCoordinator.confirmPromptedSkip()
        pendingSponsorPrompt = sponsorCoordinator.activePromptSegment
        activeUndoToast = sponsorCoordinator.activeUndoToast
        return event
    }

    @discardableResult
    public func undoLastSponsorSkip() -> Double? {
        let seekBackSec = sponsorCoordinator.undoLastSkip()
        if let seekBackSec {
            currentTimeSec = seekBackSec
            lastHeartbeatTimeSec = seekBackSec
            lastObservedProgressSec = seekBackSec
            onTelemetryUpdate?(telemetry)
        }
        activeUndoToast = sponsorCoordinator.activeUndoToast
        return seekBackSec
    }

    public func dismissUndoToast() {
        sponsorCoordinator.dismissUndoToast()
        activeUndoToast = nil
    }

    /// Stops playback, detaches all observers and tasks, and flushes the final watchtime heartbeat cleanly.
    public func stop() {
        loadGeneration &+= 1
        flushOutgoingHeartbeatIfNeeded()
        teardownCurrentPlayback(clearState: true)
    }

    /// Awaits completion of any in-flight asynchronous watchtime heartbeat flush.
    public func waitForPendingHeartbeats() async {
        await lastFlushTask?.value
    }
}

private extension TVPlaybackController {
    func prepareLoadingState(videoId: String, startSeconds: Double, audioMode: AudioNormalizationMode) {
        activeVideoId = videoId
        currentResolution = nil
        isLoadingStream = true
        isPlaying = false
        currentTimeSec = startSeconds
        durationSec = 0
        appliedGainDb = 0
        activeAudioMode = audioMode
        activeUndoToast = nil
        pendingSponsorPrompt = nil
        playbackError = nil
        audioTapHandle = nil
        lastHeartbeatTimeSec = startSeconds
        lastObservedProgressSec = startSeconds
        didReportUnplayableForGeneration = false
        didFlushTerminalHeartbeat = false
        pendingJumpToLiveEdge = false
        pendingInitialStartSeconds = nil
        didAttachAudioMixForGeneration = false
        activeCreatorLoudnessLUFS = nil
    }

    func configureResolvedStream(
        resolution: StreamResolution,
        requestedVideoId: String,
        startSeconds: Double,
        jumpToLiveEdgeIfLive: Bool,
        segments: [SponsorSegment],
        settings: CurationSettings,
        audioMode: AudioNormalizationMode,
        generation: UInt64
    ) async {
        currentResolution = resolution
        durationSec = Double(max(0, resolution.durationSec))

        let creatorLUFS = resolution.loudnessDb.map {
            LoudnessEnvelopeProcessor.contentLoudnessLUFS(fromYouTubeRelativeDb: $0)
        }
        activeCreatorLoudnessLUFS = creatorLUFS

        if usesCustomAudioMixFactory {
            let initialHandle = CoreAudioLoudnessTapHandle(mode: audioMode, creatorLoudnessDb: creatorLUFS)
            audioTapHandle = initialHandle
            appliedGainDb = initialHandle.currentAppliedGainDb()
        } else {
            audioTapHandle = nil
            appliedGainDb = 0.0
        }

        let asset = AVURLAsset(url: resolution.hlsManifestURL)
        let playerItem = AVPlayerItem(asset: asset)

        let initialStartTarget: Double = {
            if resolution.isLive && jumpToLiveEdgeIfLive { return 0.0 }
            guard startSeconds > 0.0 else { return 0.0 }
            return durationSec > 0.0 ? min(startSeconds, max(0.0, durationSec - 0.5)) : startSeconds
        }()

        let effectiveSegments: [SponsorSegment] = {
            if let latest = latestSponsorSegmentsForActiveVideo, latest.videoId == requestedVideoId {
                return latest.segments
            }
            return segments
        }()

        player.replaceCurrentItem(with: playerItem)
        attachItemObservers(for: playerItem, videoId: requestedVideoId, generation: generation)
        sponsorCoordinator.attach(
            to: player,
            videoId: requestedVideoId,
            segments: effectiveSegments,
            settings: settings,
            expectedStartSeconds: initialStartTarget,
            durationSec: durationSec
        )
        attachCoreAudioMix(for: playerItem, mode: audioMode, creatorLoudnessLUFS: creatorLUFS, generation: generation)

        if resolution.isLive && jumpToLiveEdgeIfLive {
            pendingJumpToLiveEdge = true
            pendingInitialStartSeconds = nil
            seekToLiveEdgeIfAvailable(playerItem: playerItem)
        } else if initialStartTarget > 0.0 {
            currentTimeSec = initialStartTarget
            lastHeartbeatTimeSec = initialStartTarget
            lastObservedProgressSec = initialStartTarget
            pendingInitialStartSeconds = initialStartTarget
            let startTime = CMTime(seconds: initialStartTarget, preferredTimescale: AVSponsorSkipEngine.boundaryTimescale)
            player.seek(to: startTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                guard finished else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.loadGeneration == generation else { return }
                    self.pendingInitialStartSeconds = nil
                }
            }
        } else {
            pendingInitialStartSeconds = nil
        }

        player.play()
        isPlaying = true
        isLoadingStream = false
        onTelemetryUpdate?(telemetry)

        if let heartbeatReporter {
            await heartbeatReporter.reportPlaybackStart(resolution: resolution, currentTimeSec: currentTimeSec)
        }
        guard generation == loadGeneration, !Task.isCancelled else { return }

        startPeriodicHeartbeats(for: resolution, generation: generation)
    }

    func attachCoreAudioMix(
        for playerItem: AVPlayerItem,
        mode: AudioNormalizationMode,
        creatorLoudnessLUFS: Double?,
        generation: UInt64,
        allowPlayerItemTrackFallback: Bool = false
    ) {
        let factory = self.audioMixFactory
        let customFactory = self.usesCustomAudioMixFactory
        let hydratedAudioTrackIDs: [CMPersistentTrackID] = allowPlayerItemTrackFallback
            ? playerItem.tracks.compactMap { itemTrack in
                guard let assetTrack = itemTrack.assetTrack, assetTrack.mediaType == .audio else {
                    return nil
                }
                return assetTrack.trackID
            }
            : []
        let mixTask = Task { @MainActor [weak self] in
            do {
                let result: (audioMix: AVAudioMix, handle: CoreAudioLoudnessTapHandle)
                do {
                    result = try await factory(playerItem.asset, mode, creatorLoudnessLUFS)
                } catch CoreAudioLoudnessTapError.noAudioTracksAvailable where !hydratedAudioTrackIDs.isEmpty {
                    result = try CoreAudioLoudnessTapFactory.makeAudioMix(
                        forTrackIDs: hydratedAudioTrackIDs,
                        mode: mode,
                        creatorLoudnessDb: creatorLoudnessLUFS
                    )
                }
                guard let self, self.loadGeneration == generation, !Task.isCancelled else { return }
                if !customFactory, result.audioMix.inputParameters.isEmpty {
                    // Never mark attached or publish fake gain when no CoreAudio tap was attached.
                    return
                }
                result.handle.setMode(self.activeAudioMode)
                playerItem.audioMix = result.audioMix
                self.audioTapHandle = result.handle
                self.appliedGainDb = result.handle.currentAppliedGainDb()
                self.didAttachAudioMixForGeneration = true
            } catch {
                // Streams whose tracks are not yet hydrated retry once on `.readyToPlay`.
            }
        }
        cleanupBox.setAudioMixTask(mixTask)
    }

    func attachItemObservers(for playerItem: AVPlayerItem, videoId: String, generation: UInt64) {
        let statusObservation = playerItem.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            let status = item.status
            let itemError = item.error
            Task { @MainActor [weak self] in
                self?.handleItemStatusChange(status, itemError: itemError, generation: generation, videoId: videoId)
            }
        }

        let timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] observed, _ in
            let controlStatus = observed.timeControlStatus
            Task { @MainActor [weak self] in
                self?.handleTimeControlStatusChange(controlStatus, generation: generation, videoId: videoId)
            }
        }

        let center = NotificationCenter.default
        let didEndToken = center.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: playerItem,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleItemDidPlayToEnd(generation: generation) }
        }

        let failedEndToken = center.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: playerItem,
            queue: .main
        ) { [weak self] notification in
            let underlyingError = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            let errorMessage = underlyingError?.localizedDescription
            MainActor.assumeIsolated {
                self?.handlePlaybackFailure(
                    message: errorMessage ?? "Playback failed before reaching the end of the stream.",
                    underlyingError: underlyingError,
                    videoId: videoId,
                    generation: generation
                )
            }
        }

        let stalledToken = center.addObserver(
            forName: AVPlayerItem.playbackStalledNotification,
            object: playerItem,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleStallRecovery(for: videoId, generation: generation) }
        }

        cleanupBox.setItemObservers(
            status: statusObservation,
            timeControl: timeControlObservation,
            notifications: [didEndToken, failedEndToken, stalledToken]
        )
    }

    func handleItemStatusChange(
        _ status: AVPlayerItem.Status,
        itemError: Error?,
        generation: UInt64,
        videoId: String
    ) {
        guard generation == loadGeneration else { return }
        switch status {
        case .readyToPlay:
            playbackError = nil
            cleanupBox.setUnplayableTask(nil)
            if let item = player.currentItem {
                let itemDuration = CMTimeGetSeconds(item.duration)
                if itemDuration.isFinite && itemDuration > 0.0 {
                    durationSec = itemDuration
                    sponsorCoordinator.updateDuration(itemDuration)
                }
                if pendingJumpToLiveEdge {
                    seekToLiveEdgeIfAvailable(playerItem: item)
                } else if let pendingStart = pendingInitialStartSeconds, pendingStart > 0.0 {
                    let currentSec = CMTimeGetSeconds(player.currentTime())
                    if !currentSec.isFinite || abs(currentSec - pendingStart) > 5.0 {
                        let clamped = durationSec > 0.0 ? min(pendingStart, max(0.0, durationSec - 0.5)) : pendingStart
                        let startTime = CMTime(seconds: clamped, preferredTimescale: AVSponsorSkipEngine.boundaryTimescale)
                        player.seek(to: startTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                            guard finished else { return }
                            Task { @MainActor [weak self] in
                                guard let self, self.loadGeneration == generation else { return }
                                self.pendingInitialStartSeconds = nil
                                self.sponsorCoordinator.evaluateCurrentPositionIfReady()
                            }
                        }
                    } else {
                        pendingInitialStartSeconds = nil
                    }
                }
                sponsorCoordinator.evaluateCurrentPositionIfReady()
                if !didAttachAudioMixForGeneration {
                    attachCoreAudioMix(
                        for: item,
                        mode: activeAudioMode,
                        creatorLoudnessLUFS: activeCreatorLoudnessLUFS,
                        generation: generation,
                        allowPlayerItemTrackFallback: true
                    )
                }
            }
        case .failed:
            handlePlaybackFailure(
                message: itemError?.localizedDescription ?? "Unable to play stream for \(videoId).",
                underlyingError: itemError,
                videoId: videoId,
                generation: generation
            )
        case .unknown:
            break
        @unknown default:
            break
        }
    }

    func handleTimeControlStatusChange(_ status: AVPlayer.TimeControlStatus, generation: UInt64, videoId: String) {
        guard generation == loadGeneration else { return }
        switch status {
        case .playing:
            isPlaying = true
            playbackError = nil
            cleanupBox.setStallTask(nil)
            cleanupBox.setUnplayableTask(nil)
        case .paused:
            isPlaying = false
            cleanupBox.setStallTask(nil)
            cleanupBox.setUnplayableTask(nil)
        case .waitingToPlayAtSpecifiedRate:
            // Routine HLS buffering or post-seek rebuffering MUST NOT permanently blacklist videos;
            // only surface a transient stall notification after `stallRecoveryDelaySec`.
            if isPlaying { scheduleStallRecovery(for: videoId, generation: generation) }
        @unknown default:
            break
        }
        onTelemetryUpdate?(telemetry)
    }

    func handlePlaybackFailure(message: String, underlyingError: Error?, videoId: String, generation: UInt64) {
        guard generation == loadGeneration else { return }
        isPlaying = false
        cleanupBox.setStallTask(nil)
        playbackError = message
        if Self.isTerminalMediaFailure(underlyingError) {
            scheduleUnplayableRecovery(for: videoId, generation: generation)
        }
        onTelemetryUpdate?(telemetry)
    }

    /// Returns `true` ONLY for terminal per-video InnerTube/playability errors that warrant
    /// marking `is_unavailable = 1` in SQLite (never network errors, HTTP 401/429, or auth errors).
    static func isTerminalPerVideoError(_ error: Error) -> Bool {
        if let domainError = error as? DomainError {
            switch domainError {
            case .notFound, .invalidInput:
                return true
            case .networkError, .authenticationRequired, .authenticationFailed,
                 .quotaExceeded, .syncError, .persistenceError, .decodingError:
                return false
            }
        }
        return false
    }

    /// Returns `true` for non-network `AVPlayerItem` media/codec failures while excluding transient
    /// `NSURLErrorDomain` connectivity/timeout/HTTP-auth errors so Wi-Fi dropouts never blacklist videos.
    static func isTerminalMediaFailure(_ error: Error?) -> Bool {
        guard let error else { return false }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return false
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSURLErrorDomain {
            return false
        }
        if nsError.domain == AVFoundationErrorDomain,
           nsError.code == AVError.serverIncorrectlyConfigured.rawValue {
            return false
        }
        return true
    }

    func scheduleStallRecovery(for videoId: String, generation: UInt64) {
        guard generation == loadGeneration, !didReportUnplayableForGeneration else { return }
        guard !cleanupBox.hasActiveStallTask(), !cleanupBox.hasActiveUnplayableTask() else { return }

        let delaySec = stallRecoveryDelaySec
        let stallTask = Task { @MainActor [weak self] in
            if delaySec > 0.0 {
                try? await Task.sleep(nanoseconds: UInt64((delaySec * 1_000_000_000.0).rounded()))
            }
            guard let self, !Task.isCancelled, self.loadGeneration == generation else { return }
            self.cleanupBox.setStallTask(nil)
            self.playbackError = "Stream buffering stalled — check your connection or skip to the next video."
            self.onPlaybackStalled?(videoId)
            self.onTelemetryUpdate?(self.telemetry)
        }
        cleanupBox.setStallTask(stallTask)
    }

    func handleItemDidPlayToEnd(generation: UInt64) {
        guard generation == loadGeneration else { return }
        isPlaying = false
        if durationSec > currentTimeSec { currentTimeSec = durationSec }
        cleanupBox.setHeartbeatTask(nil)
        cleanupBox.setStallTask(nil)
        cleanupBox.setUnplayableTask(nil)
        flushOutgoingHeartbeatIfNeeded()
        onTelemetryUpdate?(telemetry)
        onVideoEnded?()
    }

    func scheduleUnplayableRecovery(for videoId: String, generation: UInt64) {
        guard generation == loadGeneration, !didReportUnplayableForGeneration else { return }
        cleanupBox.setStallTask(nil)
        guard !cleanupBox.hasActiveUnplayableTask() else { return }

        let delaySec = unplayableDelaySec
        let recoveryTask = Task { @MainActor [weak self] in
            if delaySec > 0.0 {
                try? await Task.sleep(nanoseconds: UInt64((delaySec * 1_000_000_000.0).rounded()))
            }
            guard let self, !Task.isCancelled, self.loadGeneration == generation, !self.didReportUnplayableForGeneration else {
                return
            }
            self.didReportUnplayableForGeneration = true
            self.cleanupBox.setUnplayableTask(nil)
            self.onUnplayableVideo?(videoId)
        }
        cleanupBox.setUnplayableTask(recoveryTask)
    }

    func startPeriodicHeartbeats(for resolution: StreamResolution, generation: UInt64) {
        guard heartbeatReporter != nil else { return }
        let interval = heartbeatIntervalSec

        let task = Task { @MainActor [weak self] in
            let nanoseconds = UInt64((interval * 1_000_000_000.0).rounded())
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: nanoseconds)
                guard let self, !Task.isCancelled, self.loadGeneration == generation,
                      let reporter = self.heartbeatReporter,
                      let activeResolution = self.currentResolution,
                      activeResolution.videoId == resolution.videoId
                else { return }

                let startSec = self.lastHeartbeatTimeSec
                let endSec = max(startSec, self.currentTimeSec)
                let playing = self.isPlaying
                self.lastHeartbeatTimeSec = endSec
                await reporter.reportWatchtimeHeartbeat(
                    resolution: activeResolution,
                    startSec: startSec,
                    endSec: endSec,
                    isPlaying: playing
                )
            }
        }
        cleanupBox.setHeartbeatTask(task)
    }

    func flushOutgoingHeartbeatIfNeeded() {
        guard let resolution = currentResolution, !didFlushTerminalHeartbeat else { return }
        didFlushTerminalHeartbeat = true
        let startSec = lastHeartbeatTimeSec
        let endSec = max(startSec, currentTimeSec)
        lastHeartbeatTimeSec = endSec
        enqueueWatchtimeFlush(resolution: resolution, startSec: startSec, endSec: endSec, isPlaying: false)
    }

    func enqueueWatchtimeFlush(resolution: StreamResolution, startSec: Double, endSec: Double, isPlaying: Bool) {
        guard let reporter = heartbeatReporter else { return }
        let previousTask = lastFlushTask
        lastFlushTask = Task {
            await previousTask?.value
            await reporter.reportWatchtimeHeartbeat(
                resolution: resolution,
                startSec: startSec,
                endSec: endSec,
                isPlaying: isPlaying
            )
        }
    }

    func teardownCurrentPlayback(clearState: Bool) {
        cleanupBox.cleanupAll()
        sponsorCoordinator.detach()
        player.pause()
        player.replaceCurrentItem(with: nil)

        if clearState {
            currentResolution = nil
            activeVideoId = nil
            isLoadingStream = false
            isPlaying = false
            currentTimeSec = 0
            durationSec = 0
            appliedGainDb = 0
            activeUndoToast = nil
            pendingSponsorPrompt = nil
            playbackError = nil
            audioTapHandle = nil
            lastHeartbeatTimeSec = 0
            lastObservedProgressSec = 0
            didReportUnplayableForGeneration = false
            didFlushTerminalHeartbeat = false
            pendingJumpToLiveEdge = false
            pendingInitialStartSeconds = nil
            latestSponsorSegmentsForActiveVideo = nil
            didAttachAudioMixForGeneration = false
            activeCreatorLoudnessLUFS = nil
        }
    }

    func seekToLiveEdgeIfAvailable(playerItem: AVPlayerItem) {
        // Only jump to the seekable end for genuinely live/indefinite HLS broadcasts;
        // finite VOD items (including archived livestreams) must never jump straight to EOF.
        guard CMTIME_IS_INDEFINITE(playerItem.duration) else {
            if playerItem.duration.isValid && playerItem.duration.isNumeric {
                pendingJumpToLiveEdge = false
            }
            return
        }
        guard let lastRangeValue = playerItem.seekableTimeRanges.last else { return }
        let liveEnd = CMTimeRangeGetEnd(lastRangeValue.timeRangeValue)
        guard liveEnd.isValid, liveEnd.isNumeric else { return }
        let liveSec = CMTimeGetSeconds(liveEnd)
        guard liveSec.isFinite, liveSec >= 0.0 else { return }

        pendingJumpToLiveEdge = false
        currentTimeSec = liveSec
        lastHeartbeatTimeSec = liveSec
        lastObservedProgressSec = liveSec
        player.seek(to: liveEnd, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func bindSponsorCoordinatorCallbacks() {
        sponsorCoordinator.onPeriodicTimeUpdate = { [weak self] seconds in
            guard let self else { return }
            self.currentTimeSec = seconds
            if seconds > self.lastObservedProgressSec + 0.05 {
                self.lastObservedProgressSec = seconds
                self.cleanupBox.setUnplayableTask(nil)
            }
            if let handle = self.audioTapHandle {
                self.appliedGainDb = handle.currentAppliedGainDb()
            }
            if let item = self.player.currentItem {
                let itemDuration = CMTimeGetSeconds(item.duration)
                if itemDuration.isFinite && itemDuration > 0.0 {
                    self.durationSec = itemDuration
                    self.sponsorCoordinator.updateDuration(itemDuration)
                }
            }
            self.onTelemetryUpdate?(self.telemetry)
        }

        sponsorCoordinator.onSkipEvent = { [weak self] event in
            guard let self else { return }
            self.currentTimeSec = event.endSec
            self.lastHeartbeatTimeSec = event.endSec
            self.onSponsorSkip?(event)
        }

        sponsorCoordinator.onPromptChanged = { [weak self] segment in
            self?.pendingSponsorPrompt = segment
        }

        sponsorCoordinator.onUndoToastChanged = { [weak self] toast in
            self?.activeUndoToast = toast
        }
    }
}

extension TVPlaybackController {
    func simulateTimeControlStatusChangeForTesting(
        _ status: AVPlayer.TimeControlStatus,
        generation: UInt64,
        videoId: String
    ) {
        handleTimeControlStatusChange(status, generation: generation, videoId: videoId)
    }

    func simulatePlaybackFailureForTesting(
        message: String,
        underlyingError: Error?,
        videoId: String,
        generation: UInt64
    ) {
        handlePlaybackFailure(
            message: message,
            underlyingError: underlyingError,
            videoId: videoId,
            generation: generation
        )
    }
}
