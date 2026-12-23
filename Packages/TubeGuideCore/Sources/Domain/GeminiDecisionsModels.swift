import Foundation

// MARK: - Gemini Decisions Engine Configuration Models

/// Supported Google Gemini Decisions API models (`POST /v1beta/decisions`).
public enum GeminiDecisionModel: String, Sendable, Codable, CaseIterable, Hashable, Identifiable {
    case geminiDecision2 = "gemini-decision-2"
    case geminiDecision1 = "gemini-decision-1"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .geminiDecision2: return "Gemini Decision 2 (Recommended)"
        case .geminiDecision1: return "Gemini Decision 1"
        }
    }

    public var shortLabel: String {
        switch self {
        case .geminiDecision2: return "Decision 2"
        case .geminiDecision1: return "Decision 1"
        }
    }

    /// Official Google Gemini Developer API paid-tier rate in USD per 1,000,000 input tokens (0 output tokens).
    public var inputCostPerMillionTokensUSD: Double {
        switch self {
        case .geminiDecision2, .geminiDecision1:
            return ConfigConstants.geminiStandardInputCostPerMillionUSD
        }
    }
}

/// Pure pricing & USD formatting helper for Google Gemini Decisions API (`$0.10 / 1M input tokens`, 0 output tokens).
public enum GeminiDecisionsPricing: Sendable {
    public static func inputCostPerMillionUSD(for model: String) -> Double {
        let normalized = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let parsed = GeminiDecisionModel(rawValue: normalized) {
            return parsed.inputCostPerMillionTokensUSD
        }
        return ConfigConstants.geminiStandardInputCostPerMillionUSD
    }

    public static func estimatedCostUSD(
        inputTokens: Int,
        model: String = ConfigConstants.geminiDefaultModel
    ) -> Double {
        guard inputTokens > 0 else { return 0.0 }
        let rate = inputCostPerMillionUSD(for: model)
        return (Double(inputTokens) / 1_000_000.0) * rate
    }

    /// Formats USD spend with sub-cent precision below `$0.01` so small token batches remain visible.
    public static func formattedUSD(_ amount: Double, showSubCentPrecision: Bool = true) -> String {
        guard amount.isFinite, amount > 0 else { return "$0.00" }
        if showSubCentPrecision {
            if amount < 0.0001 {
                return "<$0.0001"
            }
            if amount < 0.01 {
                return String(format: "$%.4f", amount)
            }
        }
        return String(format: "$%.2f", amount)
    }

    /// Standard daily spend cap presets exposed in Settings (`0.0` = no dollar cap).
    public static let dailyCostCapPresetsUSD: [Double] = [0.05, 0.10, 0.25, 0.50, 1.00, 2.50, 5.00, 0.0]

    public static func formattedCapPreset(_ capUSD: Double) -> String {
        guard capUSD.isFinite, capUSD > 0 else { return "No $ Cap" }
        if capUSD < 0.01 {
            return "\(formattedUSD(capUSD, showSubCentPrecision: true)) / day"
        }
        return "\(String(format: "$%.2f", capUSD)) / day"
    }
}

/// Strategy controlling how optional Gemini Decisions routing layers onto on-device `SmartThemeRouter`.
public enum GeminiRoutingMode: String, Sendable, Codable, CaseIterable, Hashable, Identifiable {
    /// Local router fast-accepts obvious matches; Gemini resolves borderline & unrouted videos.
    case hybrid = "hybrid"
    /// Gemini verifies local matches and classifies unmatched candidates.
    case verifyAndAugment = "verify_and_augment"
    /// After deterministic hard vetoes, Gemini evaluates all eligible feed/tag candidates.
    case geminiPrimary = "gemini_primary"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .hybrid: return "Hybrid"
        case .verifyAndAugment: return "Verify & Augment"
        case .geminiPrimary: return "Gemini Primary"
        }
    }

    public var subtitle: String {
        switch self {
        case .hybrid:
            return "Local router handles clear matches; Gemini evaluates borderline and unrouted videos (lowest API cost)."
        case .verifyAndAugment:
            return "Gemini double-checks local topic matches to reduce false positives and classifies unmatched videos."
        case .geminiPrimary:
            return "After local hard vetoes (duration, Shorts, excludes), Gemini classifies all eligible feed/tag videos."
        }
    }
}

// MARK: - Verified Gemini Decisions API v1beta Wire DTOs

/// Supported closed-ended question types in `POST /v1beta/decisions`.
public enum GeminiDecisionQuestionType: String, Sendable, Codable, Hashable {
    case noul
    case choice
    case score
}

/// Multimodal content block matching OpenAPI v1beta `DecisionInputContent` (`TextContent` / `ImageContent`).
public struct GeminiDecisionInputPart: Sendable, Codable, Equatable, Hashable {
    public var type: String
    public var text: String?
    public var data: String?
    public var uri: String?
    public var mimeType: String?
    public var resolution: String?

    private enum CodingKeys: String, CodingKey {
        case type
        case text
        case data
        case uri
        case mimeType = "mime_type"
        case resolution
    }

    public init(
        type: String,
        text: String? = nil,
        data: String? = nil,
        uri: String? = nil,
        mimeType: String? = nil,
        resolution: String? = nil
    ) {
        self.type = type
        self.text = text
        self.data = data
        self.uri = uri
        self.mimeType = mimeType
        self.resolution = resolution
    }

    public static func text(_ value: String) -> GeminiDecisionInputPart {
        GeminiDecisionInputPart(type: "text", text: value)
    }

    public static func image(
        base64Data: String,
        mimeType: String = "image/jpeg",
        resolution: String? = "low"
    ) -> GeminiDecisionInputPart {
        GeminiDecisionInputPart(
            type: "image",
            data: base64Data,
            mimeType: mimeType,
            resolution: resolution
        )
    }

    public static func imageURI(
        _ uri: String,
        mimeType: String? = "image/jpeg",
        resolution: String? = "low"
    ) -> GeminiDecisionInputPart {
        GeminiDecisionInputPart(
            type: "image",
            uri: uri,
            mimeType: mimeType,
            resolution: resolution
        )
    }
}

/// Shared input payload evaluated once across all questions in a `CreateDecisionRequest`.
public enum GeminiDecisionInput: Sendable, Codable, Equatable, Hashable {
    case text(String)
    case parts([GeminiDecisionInputPart])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let str = try? container.decode(String.self) {
            self = .text(str)
            return
        }
        if let parts = try? container.decode([GeminiDecisionInputPart].self) {
            self = .parts(parts)
            return
        }
        if let singlePart = try? container.decode(GeminiDecisionInputPart.self) {
            self = .parts([singlePart])
            return
        }
        throw DecodingError.dataCorruptedError(
            in: container,
            debugDescription: "Expected string or DecisionInputContent array for GeminiDecisionInput."
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let value):
            try container.encode(value)
        case .parts(let parts):
            try container.encode(parts)
        }
    }
}

/// Optional outcome criteria for a `NoulQuestion` (`Schema: Criteria` in v1beta OpenAPI).
public struct GeminiNoulCriteria: Sendable, Codable, Equatable, Hashable {
    public var trueDescription: String?
    public var falseDescription: String?

    private enum CodingKeys: String, CodingKey {
        case trueDescription = "true_description"
        case falseDescription = "false_description"
    }

    public init(trueDescription: String? = nil, falseDescription: String? = nil) {
        self.trueDescription = trueDescription
        self.falseDescription = falseDescription
    }
}

/// Flexible criteria union for `noul` (`true_description`/`false_description`), `choice` (`[String: String]`),
/// and `score` (`[String]` ordered rubric levels).
public enum GeminiDecisionCriteria: Sendable, Codable, Equatable, Hashable {
    case noul(GeminiNoulCriteria)
    case choice([String: String])
    case score([String])

    public init(from decoder: Decoder) throws {
        let single = try decoder.singleValueContainer()
        if let levels = try? single.decode([String].self) {
            self = .score(levels)
            return
        }
        if let map = try? single.decode([String: String].self) {
            let keys = Set(map.keys)
            if !keys.isEmpty && keys.isSubset(of: ["true_description", "false_description"]) {
                self = .noul(
                    GeminiNoulCriteria(
                        trueDescription: map["true_description"],
                        falseDescription: map["false_description"]
                    )
                )
            } else {
                self = .choice(map)
            }
            return
        }
        if let noul = try? single.decode(GeminiNoulCriteria.self) {
            self = .noul(noul)
            return
        }
        throw DecodingError.dataCorruptedError(
            in: single,
            debugDescription: "Unsupported criteria representation in GeminiDecisionQuestion."
        )
    }

    public func encode(to encoder: Encoder) throws {
        var single = encoder.singleValueContainer()
        switch self {
        case .noul(let criteria):
            try single.encode(criteria)
        case .choice(let options):
            try single.encode(options)
        case .score(let levels):
            try single.encode(levels)
        }
    }
}

/// Individual typed decision question inside `CreateDecisionRequest.questions`.
public struct GeminiDecisionQuestion: Sendable, Codable, Equatable, Hashable {
    public var type: GeminiDecisionQuestionType
    public var instructions: String
    public var criteria: GeminiDecisionCriteria?

    public init(
        type: GeminiDecisionQuestionType,
        instructions: String,
        criteria: GeminiDecisionCriteria? = nil
    ) {
        self.type = type
        self.instructions = instructions
        self.criteria = criteria
    }

    public static func noul(
        instructions: String,
        trueDescription: String? = nil,
        falseDescription: String? = nil
    ) -> GeminiDecisionQuestion {
        let trimmedTrue = trueDescription?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedFalse = falseDescription?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validTrue = (trimmedTrue?.isEmpty == false) ? trimmedTrue : nil
        let validFalse = (trimmedFalse?.isEmpty == false) ? trimmedFalse : nil
        let criteria: GeminiDecisionCriteria?
        if validTrue != nil || validFalse != nil {
            criteria = .noul(
                GeminiNoulCriteria(
                    trueDescription: validTrue,
                    falseDescription: validFalse
                )
            )
        } else {
            criteria = nil
        }
        return GeminiDecisionQuestion(type: .noul, instructions: instructions, criteria: criteria)
    }

    public static func choice(
        instructions: String,
        options: [String: String]
    ) -> GeminiDecisionQuestion {
        GeminiDecisionQuestion(type: .choice, instructions: instructions, criteria: .choice(options))
    }

    public static func score(
        instructions: String,
        levels: [String]
    ) -> GeminiDecisionQuestion {
        GeminiDecisionQuestion(type: .score, instructions: instructions, criteria: .score(levels))
    }
}

/// `POST https://generativelanguage.googleapis.com/v1beta/decisions` request body.
public struct GeminiDecisionRequest: Sendable, Codable, Equatable {
    public var model: String
    public var input: GeminiDecisionInput
    public var questions: [String: GeminiDecisionQuestion]

    public init(
        model: String = ConfigConstants.geminiDefaultModel,
        input: GeminiDecisionInput,
        questions: [String: GeminiDecisionQuestion]
    ) {
        self.model = model
        self.input = input
        self.questions = questions
    }
}

/// Calibrated result for a single question inside `CreateDecisionResponse.answers`.
public struct GeminiDecisionAnswer: Sendable, Codable, Equatable, Hashable {
    public var type: GeminiDecisionQuestionType
    public var noul: Double?
    public var choice: String?
    public var score: Double?
    public var probabilities: [String: Double]?
    public var legend: [String: String]?
    public var confidence: Double

    private enum CodingKeys: String, CodingKey {
        case type
        case noul
        case choice
        case score
        case probabilities
        case legend
        case confidence
    }

    public init(
        type: GeminiDecisionQuestionType,
        noul: Double? = nil,
        choice: String? = nil,
        score: Double? = nil,
        probabilities: [String: Double]? = nil,
        legend: [String: String]? = nil,
        confidence: Double = 0.0
    ) {
        self.type = type
        self.noul = noul.flatMap { $0.isFinite ? min(1.0, max(0.0, $0)) : nil }
        self.choice = choice
        self.score = score.flatMap { $0.isFinite ? $0 : nil }
        self.probabilities = probabilities
        self.legend = legend
        self.confidence = confidence.isFinite ? min(1.0, max(0.0, confidence)) : 0.0
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedNoul = try container.decodeIfPresent(Double.self, forKey: .noul)
        let decodedChoice = try container.decodeIfPresent(String.self, forKey: .choice)
        let decodedScore = try container.decodeIfPresent(Double.self, forKey: .score)
        let decodedProbs = try container.decodeIfPresent([String: Double].self, forKey: .probabilities)
        let decodedLegend = try? container.decodeIfPresent([String: String].self, forKey: .legend)
        let decodedConfidence = try container.decodeIfPresent(Double.self, forKey: .confidence) ?? 0.0

        if let explicitType = try container.decodeIfPresent(GeminiDecisionQuestionType.self, forKey: .type) {
            self.type = explicitType
        } else if decodedNoul != nil {
            self.type = .noul
        } else if decodedChoice != nil {
            self.type = .choice
        } else if decodedScore != nil {
            self.type = .score
        } else {
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Cannot determine GeminiDecisionAnswer type."
            )
        }

        self.noul = decodedNoul.flatMap { $0.isFinite ? min(1.0, max(0.0, $0)) : nil }
        self.choice = decodedChoice
        self.score = decodedScore.flatMap { $0.isFinite ? $0 : nil }
        self.probabilities = decodedProbs
        self.legend = decodedLegend
        self.confidence = decodedConfidence.isFinite ? min(1.0, max(0.0, decodedConfidence)) : 0.0
    }
}

public struct GeminiModalityTokens: Sendable, Codable, Equatable, Hashable {
    public var modality: String
    public var tokens: Int

    public init(modality: String, tokens: Int) {
        self.modality = modality
        self.tokens = max(0, tokens)
    }
}

/// Token usage statistics matching OpenAPI v1beta `Schema: Usage` (`snake_case` wire keys with camelCase fallback).
public struct GeminiDecisionUsage: Sendable, Codable, Equatable, Hashable {
    public var totalInputTokens: Int
    public var initialInputTokens: Int
    public var totalCachedTokens: Int
    public var totalOutputTokens: Int
    public var totalTokens: Int
    public var inputTokensByModality: [GeminiModalityTokens]

    private enum CodingKeys: String, CodingKey {
        case totalInputTokens = "total_input_tokens"
        case initialInputTokens = "initial_input_tokens"
        case totalCachedTokens = "total_cached_tokens"
        case totalOutputTokens = "total_output_tokens"
        case totalTokens = "total_tokens"
        case inputTokensByModality = "input_tokens_by_modality"
    }

    private enum FallbackCodingKeys: String, CodingKey {
        case totalInputTokens
        case initialInputTokens
        case totalCachedTokens
        case totalOutputTokens
        case outputTokens
        case totalTokens
        case inputTokensByModality
    }

    public init(
        totalInputTokens: Int = 0,
        initialInputTokens: Int = 0,
        totalCachedTokens: Int = 0,
        totalOutputTokens: Int = 0,
        totalTokens: Int = 0,
        inputTokensByModality: [GeminiModalityTokens] = []
    ) {
        self.totalInputTokens = max(0, totalInputTokens)
        self.initialInputTokens = max(0, initialInputTokens)
        self.totalCachedTokens = max(0, totalCachedTokens)
        self.totalOutputTokens = max(0, totalOutputTokens)
        self.totalTokens = max(0, totalTokens > 0 ? totalTokens : (self.totalInputTokens + self.totalOutputTokens))
        self.inputTokensByModality = inputTokensByModality
    }

    public init(from decoder: Decoder) throws {
        let snake = try decoder.container(keyedBy: CodingKeys.self)
        let camel = try decoder.container(keyedBy: FallbackCodingKeys.self)

        let totalIn = (try? snake.decodeIfPresent(Int.self, forKey: .totalInputTokens))
            ?? (try? camel.decodeIfPresent(Int.self, forKey: .totalInputTokens))
            ?? 0
        let initIn = (try? snake.decodeIfPresent(Int.self, forKey: .initialInputTokens))
            ?? (try? camel.decodeIfPresent(Int.self, forKey: .initialInputTokens))
            ?? totalIn
        let cached = (try? snake.decodeIfPresent(Int.self, forKey: .totalCachedTokens))
            ?? (try? camel.decodeIfPresent(Int.self, forKey: .totalCachedTokens))
            ?? 0
        let totalOut = (try? snake.decodeIfPresent(Int.self, forKey: .totalOutputTokens))
            ?? (try? camel.decodeIfPresent(Int.self, forKey: .totalOutputTokens))
            ?? (try? camel.decodeIfPresent(Int.self, forKey: .outputTokens))
            ?? 0
        let total = (try? snake.decodeIfPresent(Int.self, forKey: .totalTokens))
            ?? (try? camel.decodeIfPresent(Int.self, forKey: .totalTokens))
            ?? (totalIn + totalOut)
        let byModality = (try? snake.decodeIfPresent([GeminiModalityTokens].self, forKey: .inputTokensByModality))
            ?? (try? camel.decodeIfPresent([GeminiModalityTokens].self, forKey: .inputTokensByModality))
            ?? []

        self.init(
            totalInputTokens: totalIn,
            initialInputTokens: initIn,
            totalCachedTokens: cached,
            totalOutputTokens: totalOut,
            totalTokens: total,
            inputTokensByModality: byModality
        )
    }
}

/// Input safety feedback from `CreateDecisionResponse.prompt_feedback`.
public struct GeminiPromptFeedback: Sendable, Codable, Equatable, Hashable {
    public var blockReason: String?
    public var blockReasonMessage: String?

    private enum CodingKeys: String, CodingKey {
        case blockReason = "block_reason"
        case blockReasonMessage = "block_reason_message"
    }

    public init(blockReason: String? = nil, blockReasonMessage: String? = nil) {
        self.blockReason = blockReason
        self.blockReasonMessage = blockReasonMessage
    }
}

/// `POST https://generativelanguage.googleapis.com/v1beta/decisions` response body.
public struct GeminiDecisionResponse: Sendable, Codable, Equatable {
    public var answers: [String: GeminiDecisionAnswer]
    public var usage: GeminiDecisionUsage
    public var promptFeedback: GeminiPromptFeedback?

    private enum CodingKeys: String, CodingKey {
        case answers
        case usage
        case promptFeedback = "prompt_feedback"
    }

    public init(
        answers: [String: GeminiDecisionAnswer] = [:],
        usage: GeminiDecisionUsage = GeminiDecisionUsage(),
        promptFeedback: GeminiPromptFeedback? = nil
    ) {
        self.answers = answers
        self.usage = usage
        self.promptFeedback = promptFeedback
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.answers = try container.decodeIfPresent([String: GeminiDecisionAnswer].self, forKey: .answers) ?? [:]
        self.usage = try container.decodeIfPresent(GeminiDecisionUsage.self, forKey: .usage) ?? GeminiDecisionUsage()
        self.promptFeedback = try container.decodeIfPresent(GeminiPromptFeedback.self, forKey: .promptFeedback)
    }

    public var isPromptBlocked: Bool {
        guard let reason = promptFeedback?.blockReason?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        return !reason.isEmpty
    }
}

// MARK: - Dedicated Error, Circuit Breaker, Cache & Budget Models

/// Dedicated Gemini Decisions error enum (kept separate from `DomainError` so YouTube OAuth/quota UI is never triggered).
public enum GeminiDecisionsError: Error, Sendable, Equatable, LocalizedError {
    case apiKeyNotConfigured
    case invalidAPIKey(statusCode: Int, message: String)
    case paymentRequired(message: String)
    case dailyBudgetExceeded(used: Int, limit: Int)
    case dailyCostCapExceeded(spentUSD: Double, limitUSD: Double)
    case rateLimited(retryAfterSec: Int?, message: String)
    case serviceUnavailable(statusCode: Int, message: String)
    case circuitBreakerOpen(retryAfterSec: Int)
    case promptBlocked(reason: String)
    case invalidRequest(String)
    case decodingFailed(String)
    case networkFailed(String)

    public var errorDescription: String? {
        switch self {
        case .apiKeyNotConfigured:
            return "Gemini API key is not configured on this Mac."
        case .invalidAPIKey(let code, let message):
            return "Gemini API key rejected (HTTP \(code)): \(message)"
        case .paymentRequired(let message):
            return "Gemini API billing / prepay balance required: \(message)"
        case .dailyBudgetExceeded(let used, let limit):
            return "Daily Gemini Decisions limit reached (\(used) / \(limit) requests)."
        case .dailyCostCapExceeded(let spentUSD, let limitUSD):
            return "Daily Gemini Decisions spend cap reached (\(GeminiDecisionsPricing.formattedUSD(spentUSD)) / \(GeminiDecisionsPricing.formattedUSD(limitUSD, showSubCentPrecision: false)))."
        case .rateLimited(let retryAfter, let message):
            if let retryAfter {
                return "Gemini Decisions rate limited (retry in \(retryAfter)s): \(message)"
            }
            return "Gemini Decisions rate limited: \(message)"
        case .serviceUnavailable(let code, let message):
            return "Gemini Decisions temporarily unavailable (HTTP \(code)): \(message)"
        case .circuitBreakerOpen(let retryAfter):
            return "Gemini Decisions temporarily paused after repeated errors (retry in \(retryAfter)s)."
        case .promptBlocked(let reason):
            return "Gemini input policy blocked batch evaluation (\(reason))."
        case .invalidRequest(let message):
            return "Invalid Gemini Decisions request: \(message)"
        case .decodingFailed(let message):
            return "Failed to decode Gemini Decisions response: \(message)"
        case .networkFailed(let message):
            return "Gemini Decisions network error: \(message)"
        }
    }
}

public struct GeminiCircuitBreakerSnapshot: Sendable, Codable, Equatable {
    public enum State: String, Sendable, Codable, Equatable {
        case closed
        case open
        case halfOpen = "half_open"
    }

    public var state: State
    public var openUntilUnix: Int?
    public var consecutiveFailures: Int
    public var authFailureKeyFingerprint: String?

    public init(
        state: State = .closed,
        openUntilUnix: Int? = nil,
        consecutiveFailures: Int = 0,
        authFailureKeyFingerprint: String? = nil
    ) {
        self.state = state
        self.openUntilUnix = openUntilUnix
        self.consecutiveFailures = max(0, consecutiveFailures)
        self.authFailureKeyFingerprint = authFailureKeyFingerprint
    }
}

/// Persisted positive or negative Gemini routing evaluation row in `gemini_routing_cache`.
public struct GeminiRoutingCacheEntry: Sendable, Codable, Equatable, Hashable {
    public var videoId: String
    public var themeId: String
    public var themeProfileHash: String
    public var videoContentHash: String
    public var model: String
    public var usedThumbnail: Bool
    public var decision: Bool
    public var probability: Double
    public var confidence: Double
    public var qualityScore: Double?
    /// Calibrated probability `[0, 1]` that the video is authentic human-made / real content
    /// (low values indicate AI-generated slop, fake/fictional crime stories, or hypothetical scenarios).
    public var authenticityProbability: Double?
    public var reason: String?
    public var evaluatedAt: Int

    public init(
        videoId: String,
        themeId: String,
        themeProfileHash: String,
        videoContentHash: String = "",
        model: String,
        usedThumbnail: Bool = false,
        decision: Bool,
        probability: Double,
        confidence: Double,
        qualityScore: Double? = nil,
        authenticityProbability: Double? = nil,
        reason: String? = nil,
        evaluatedAt: Int
    ) {
        self.videoId = videoId
        self.themeId = themeId
        self.themeProfileHash = themeProfileHash
        self.videoContentHash = videoContentHash
        self.model = model
        self.usedThumbnail = usedThumbnail
        self.decision = decision
        self.probability = probability.isFinite ? min(1.0, max(0.0, probability)) : 0.0
        self.confidence = confidence.isFinite ? min(1.0, max(0.0, confidence)) : 0.0
        self.qualityScore = qualityScore.flatMap { $0.isFinite ? max(0.0, $0) : nil }
        self.authenticityProbability = authenticityProbability.flatMap { $0.isFinite ? min(1.0, max(0.0, $0)) : nil }
        self.reason = reason
        self.evaluatedAt = evaluatedAt
    }
}

/// Daily usage counters stored in `gemini_usage_ledger` (America/Los_Angeles `YYYY-MM-DD`).
public struct GeminiDailyUsage: Sendable, Codable, Equatable, Hashable {
    public var dateKey: String
    public var requestCount: Int
    public var candidatesEvaluated: Int
    public var inputTokens: Int
    public var cachedTokens: Int
    public var cacheHits: Int
    public var errorsCount: Int
    public var estimatedCostUSD: Double
    public var updatedAt: Int

    public init(
        dateKey: String,
        requestCount: Int = 0,
        candidatesEvaluated: Int = 0,
        inputTokens: Int = 0,
        cachedTokens: Int = 0,
        cacheHits: Int = 0,
        errorsCount: Int = 0,
        estimatedCostUSD: Double = 0.0,
        updatedAt: Int = 0
    ) {
        self.dateKey = dateKey
        self.requestCount = max(0, requestCount)
        self.candidatesEvaluated = max(0, candidatesEvaluated)
        self.inputTokens = max(0, inputTokens)
        self.cachedTokens = max(0, cachedTokens)
        self.cacheHits = max(0, cacheHits)
        self.errorsCount = max(0, errorsCount)
        self.estimatedCostUSD = (estimatedCostUSD.isFinite && estimatedCostUSD > 0) ? estimatedCostUSD : 0.0
        self.updatedAt = max(0, updatedAt)
    }

    /// Returns persisted USD spend, falling back to token-based paid-tier estimation for pre-v8 ledger rows.
    public var effectiveEstimatedCostUSD: Double {
        if estimatedCostUSD > 0 {
            return estimatedCostUSD
        }
        return GeminiDecisionsPricing.estimatedCostUSD(inputTokens: inputTokens)
    }
}

/// Telemetry summary returned from a local or hybrid smart routing run.
public struct SmartRoutingRunSummary: Sendable, Equatable {
    public var totalAssigned: Int
    public var localAssigned: Int
    public var geminiAssigned: Int
    public var hybridAssigned: Int
    public var cacheHits: Int
    public var apiCalls: Int
    public var videosEvaluatedByGemini: Int
    public var totalInputTokens: Int
    public var totalCachedTokens: Int
    public var estimatedCostUSD: Double
    public var didFallbackToLocal: Bool
    public var lastError: String?

    public init(
        totalAssigned: Int = 0,
        localAssigned: Int = 0,
        geminiAssigned: Int = 0,
        hybridAssigned: Int = 0,
        cacheHits: Int = 0,
        apiCalls: Int = 0,
        videosEvaluatedByGemini: Int = 0,
        totalInputTokens: Int = 0,
        totalCachedTokens: Int = 0,
        estimatedCostUSD: Double = 0.0,
        didFallbackToLocal: Bool = false,
        lastError: String? = nil
    ) {
        self.totalAssigned = max(0, totalAssigned)
        self.localAssigned = max(0, localAssigned)
        self.geminiAssigned = max(0, geminiAssigned)
        self.hybridAssigned = max(0, hybridAssigned)
        self.cacheHits = max(0, cacheHits)
        self.apiCalls = max(0, apiCalls)
        self.videosEvaluatedByGemini = max(0, videosEvaluatedByGemini)
        self.totalInputTokens = max(0, totalInputTokens)
        self.totalCachedTokens = max(0, totalCachedTokens)
        self.estimatedCostUSD = (estimatedCostUSD.isFinite && estimatedCostUSD > 0) ? estimatedCostUSD : 0.0
        self.didFallbackToLocal = didFallbackToLocal
        self.lastError = lastError
    }
}

/// Persisted pairwise same-story verdict from Gemini Decisions API (`gemini_story_pairs`).
/// Pairs are always stored in canonical lexicographic order (`videoIdA < videoIdB`).
public struct GeminiStoryPairEntry: Sendable, Codable, Equatable, Hashable {
    public var videoIdA: String
    public var videoIdB: String
    public var model: String
    public var isSameStory: Bool
    public var probability: Double
    public var confidence: Double
    public var evaluatedAt: Int

    public init(
        videoIdA: String,
        videoIdB: String,
        model: String,
        isSameStory: Bool,
        probability: Double,
        confidence: Double,
        evaluatedAt: Int
    ) {
        if videoIdA <= videoIdB {
            self.videoIdA = videoIdA
            self.videoIdB = videoIdB
        } else {
            self.videoIdA = videoIdB
            self.videoIdB = videoIdA
        }
        self.model = model
        self.isSameStory = isSameStory
        self.probability = probability.isFinite ? min(1.0, max(0.0, probability)) : 0.0
        self.confidence = confidence.isFinite ? min(1.0, max(0.0, confidence)) : 0.0
        self.evaluatedAt = evaluatedAt
    }

    public var canonicalPairKey: String {
        "\(videoIdA)|\(videoIdB)"
    }
}

/// Summary returned from an optional Gemini same-day story deduplication pass.
public struct StoryDedupRunSummary: Sendable, Equatable {
    public var pairsEvaluated: Int
    public var cacheHits: Int
    public var duplicatePairsFound: Int
    public var apiCalls: Int
    public var totalInputTokens: Int
    public var estimatedCostUSD: Double
    public var lastError: String?

    public init(
        pairsEvaluated: Int = 0,
        cacheHits: Int = 0,
        duplicatePairsFound: Int = 0,
        apiCalls: Int = 0,
        totalInputTokens: Int = 0,
        estimatedCostUSD: Double = 0.0,
        lastError: String? = nil
    ) {
        self.pairsEvaluated = max(0, pairsEvaluated)
        self.cacheHits = max(0, cacheHits)
        self.duplicatePairsFound = max(0, duplicatePairsFound)
        self.apiCalls = max(0, apiCalls)
        self.totalInputTokens = max(0, totalInputTokens)
        self.estimatedCostUSD = (estimatedCostUSD.isFinite && estimatedCostUSD > 0) ? estimatedCostUSD : 0.0
        self.lastError = lastError
    }
}
