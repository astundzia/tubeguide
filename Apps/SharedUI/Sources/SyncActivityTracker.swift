import Foundation
import Observation

/// A single tracked stage inside a TubeGuide sync or guide-rebuild pipeline.
public struct SyncActivityStep: Sendable, Identifiable, Equatable {
    public enum StepState: String, Sendable, Equatable {
        case pending
        case running
        case completed
        case failed
    }

    public let id: String
    public var title: String
    public var detail: String
    public var state: StepState
    public var progressFraction: Double?
    public var updatedAt: Date

    public init(
        id: String,
        title: String,
        detail: String = "",
        state: StepState = .pending,
        progressFraction: Double? = nil,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.detail = detail
        self.state = state
        self.progressFraction = progressFraction
        self.updatedAt = updatedAt
    }
}

/// Timestamped log row recorded during subscription sync, RSS polling, metadata caching,
/// watch history sync, EPG scheduling, or iCloud synchronization.
public struct SyncActivityLogEntry: Sendable, Identifiable, Equatable {
    public let id: UUID
    public let timestamp: Date
    public let stage: String
    public let message: String
    public let isError: Bool

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        stage: String,
        message: String,
        isError: Bool = false
    ) {
        self.id = id
        self.timestamp = timestamp
        self.stage = stage
        self.message = message
        self.isError = isError
    }
}

/// Main-actor observable progress tracker powering the clickable bottom status pill
/// ("Refreshing Guide…") and Sync Activity inspector sheet.
@MainActor
@Observable
public final class SyncActivityTracker {
    public var isSyncing: Bool = false
    public var currentHeadline: String = "Guide Ready"
    public var footerStatusPrefix: String?
    public var activeStepDetail: String?
    public var overallProgress: Double?
    public var steps: [SyncActivityStep] = []
    public var recentLogs: [SyncActivityLogEntry] = []
    public var lastCompletedAt: Date?
    public var lastError: String?

    private let maxLogEntries: Int

    public init(maxLogEntries: Int = 50) {
        self.maxLogEntries = max(10, maxLogEntries)
    }

    /// Starts a structured multi-step sync pipeline with named stages.
    public func beginPipeline(
        headline: String,
        steps stageSpecs: [(id: String, title: String)],
        footerPrefix: String? = nil,
        at date: Date = Date()
    ) {
        isSyncing = true
        currentHeadline = headline
        footerStatusPrefix = footerPrefix
        activeStepDetail = nil
        lastError = nil
        overallProgress = stageSpecs.isEmpty ? nil : 0.0
        steps = stageSpecs.map {
            SyncActivityStep(id: $0.id, title: $0.title, detail: "Waiting…", state: .pending, updatedAt: date)
        }
        appendLog(stage: "Pipeline", message: headline, at: date)
    }

    /// Updates a specific step's state, detail string, and recomputes overall pipeline progress.
    public func updateStep(
        id: String,
        state: SyncActivityStep.StepState,
        detail: String,
        progressFraction: Double? = nil,
        at date: Date = Date()
    ) {
        if let idx = steps.firstIndex(where: { $0.id == id }) {
            steps[idx].state = state
            steps[idx].detail = detail
            steps[idx].progressFraction = progressFraction
            steps[idx].updatedAt = date
            if state == .running {
                activeStepDetail = "\(steps[idx].title): \(detail)"
            }
            appendLog(
                stage: steps[idx].title,
                message: detail,
                isError: state == .failed,
                at: date
            )
        } else {
            appendLog(stage: id, message: detail, isError: state == .failed, at: date)
        }
        recomputeOverallProgress()
    }

    /// Records a standalone background activity message (e.g. Watch History sync, RSS poll, iCloud sync).
    public func appendLog(
        stage: String,
        message: String,
        isError: Bool = false,
        at date: Date = Date()
    ) {
        let entry = SyncActivityLogEntry(
            timestamp: date,
            stage: stage,
            message: message,
            isError: isError
        )
        recentLogs.insert(entry, at: 0)
        if recentLogs.count > maxLogEntries {
            recentLogs.removeLast(recentLogs.count - maxLogEntries)
        }
    }

    /// Marks the active pipeline finished (success or error) and seals remaining progress.
    public func finishPipeline(
        headline: String,
        error: String? = nil,
        at date: Date = Date()
    ) {
        isSyncing = false
        currentHeadline = headline
        footerStatusPrefix = nil
        activeStepDetail = nil
        lastError = error
        if let error {
            for idx in steps.indices where steps[idx].state == .running {
                steps[idx].state = .failed
                steps[idx].detail = error
                steps[idx].updatedAt = date
            }
            recomputeOverallProgress()
        } else {
            overallProgress = steps.isEmpty ? nil : 1.0
            lastCompletedAt = date
        }
        appendLog(
            stage: "Pipeline",
            message: error ?? headline,
            isError: error != nil,
            at: date
        )
    }

    /// Compact summary shown inline in the footer status bar while syncing.
    public var footerSubtitle: String? {
        guard isSyncing else { return nil }
        let trimmedPrefix = footerStatusPrefix?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let running = steps.first(where: { $0.state == .running }) {
            if !trimmedPrefix.isEmpty {
                return "\(trimmedPrefix) — \(running.title)"
            }
            return running.detail.isEmpty ? running.title : "\(running.title) — \(running.detail)"
        }
        return currentHeadline
    }

    private func recomputeOverallProgress() {
        guard !steps.isEmpty else {
            overallProgress = nil
            return
        }
        var total = 0.0
        for step in steps {
            switch step.state {
            case .completed:
                total += 1.0
            case .running:
                total += min(0.95, max(0.15, step.progressFraction ?? 0.5))
            case .pending, .failed:
                break
            }
        }
        overallProgress = min(1.0, max(0.0, total / Double(steps.count)))
    }
}
