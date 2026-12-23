import Foundation
import NaturalLanguage
import os

/// Zero-dependency offline video language filter combining authoritative YouTube API
/// `languageCode` (`defaultAudioLanguage` / `defaultLanguage`), NFKC-normalized Unicode script
/// checks, and Apple's on-device `NLLanguageRecognizer` with description fallthrough and
/// anti-false-positive guards so English videos with foreign names, stylized fonts, math symbols,
/// or music titles are never erroneously dropped.
public enum VideoLanguageFilter: Sendable {
    private struct CacheKey: Hashable, Sendable {
        let targetISO: String
        let videoId: String
        let titleUTF8Count: Int
        let descUTF8Count: Int
        let contentHash: UInt64
    }

    private struct RecognizerState: @unchecked Sendable {
        let recognizer = NLLanguageRecognizer()
    }

    private static let cacheLock = OSAllocatedUnfairLock<[CacheKey: Bool]>(initialState: [:])
    private static let recognizerLock = OSAllocatedUnfairLock<RecognizerState>(initialState: RecognizerState())
    private static let maxCacheEntries = 8_192

    /// Returns `true` if `video` satisfies `preferredLanguage` (always `true` for `.any`).
    public static func matches(
        video: Video,
        preferredLanguage: VideoLanguagePreference
    ) -> Bool {
        guard let targetISO = preferredLanguage.isoCode else {
            return true
        }

        // Music performances & instrumental tracks routinely have international titles/lyrics.
        if video.categoryId == "10" {
            return true
        }

        // Priority 1: Trust explicit YouTube API metadata (`defaultAudioLanguage` / `defaultLanguage`) when present.
        if let explicitISO = Video.normalizedLanguageCode(video.languageCode) {
            return explicitISO == targetISO
        }

        let descPrefix = video.description.map { utf8SafePrefix($0, maxBytes: 768) } ?? ""
        let key = CacheKey(
            targetISO: targetISO,
            videoId: video.videoId,
            titleUTF8Count: video.title.utf8.count,
            descUTF8Count: video.description?.utf8.count ?? 0,
            contentHash: contentHash(title: video.title, descriptionPrefix: descPrefix)
        )
        if let cached = cacheLock.withLock({ $0[key] }) {
            return cached
        }

        let result = autoreleasepool {
            evaluateTextLanguage(
                title: video.title,
                description: descPrefix.isEmpty ? nil : descPrefix,
                preferredLanguage: preferredLanguage,
                targetISO: targetISO
            )
        }

        cacheLock.withLock { cache in
            if cache.count >= maxCacheEntries {
                evictHalf(&cache)
            }
            cache[key] = result
        }
        return result
    }

    /// Evaluates raw title/description text without caching (useful for unit tests and pre-persistence filtering).
    public static func matchesText(
        title: String,
        description: String? = nil,
        explicitLanguageCode: String? = nil,
        categoryId: String? = nil,
        preferredLanguage: VideoLanguagePreference
    ) -> Bool {
        guard let targetISO = preferredLanguage.isoCode else {
            return true
        }
        if categoryId == "10" {
            return true
        }
        if let explicitISO = Video.normalizedLanguageCode(explicitLanguageCode) {
            return explicitISO == targetISO
        }
        return autoreleasepool {
            evaluateTextLanguage(
                title: title,
                description: description,
                preferredLanguage: preferredLanguage,
                targetISO: targetISO
            )
        }
    }

    // MARK: - Internal Heuristic Pipeline

    private static func evaluateTextLanguage(
        title: String,
        description: String?,
        preferredLanguage: VideoLanguagePreference,
        targetISO: String
    ) -> Bool {
        let cleanedTitle = cleanForLanguageDetection(title, maxChars: 240)
        // For Latin-script script-ratio checks, strip parenthetical/bracketed foreign glosses when
        // substantial Latin text exists outside them (e.g., "Kyoto Vlog (京都グルメ)").
        let titleForScriptCheck = stripParentheticalForeignGlossesIfLatinDominant(cleanedTitle)
        let titleStats = scriptStatistics(for: titleForScriptCheck)

        let cleanedDesc = description.flatMap { raw -> String? in
            let cleaned = cleanForLanguageDetection(raw, maxChars: 360)
            return cleaned.isEmpty ? nil : cleaned
        }
        let descStats = cleanedDesc.map { scriptStatistics(for: $0) }
        let hasSubstantialDescription = (descStats?.totalLetters ?? 0) >= 24 && (descStats?.wordCount ?? 0) >= 5

        // Helper: when title heuristics flag non-target language, check if a substantial description
        // clearly matches targetISO before rejecting (prevents rejecting English videos about
        // foreign names/places/dishes/sports like "Tour de France — Col du Galibier" or "Pablo Escobar").
        func descriptionConfirmsTargetLanguage() -> Bool {
            guard hasSubstantialDescription, let cleanedDesc, let descStats else {
                return false
            }
            if preferredLanguage.usesLatinScript && descStats.totalLetters >= 16 {
                let descNonLatinRatio = Double(descStats.nonLatinLetters) / Double(descStats.totalLetters)
                if descStats.nonLatinLetters >= 6 && descNonLatinRatio >= 0.35 {
                    return false
                }
            }
            let descHypotheses = normalizedHypotheses(for: cleanedDesc)
            let targetProb = descHypotheses[targetISO] ?? 0.0
            if let top = topHypothesis(descHypotheses), top.key == targetISO && top.value >= 0.50 {
                return true
            }
            return targetProb >= 0.45
        }

        // Priority 2: Deterministic non-Latin script fast-path when preferred language uses Latin script.
        if preferredLanguage.usesLatinScript && titleStats.totalLetters > 0 {
            let nonLatinRatio = Double(titleStats.nonLatinLetters) / Double(titleStats.totalLetters)
            let looksNonLatinTitle = (titleStats.nonLatinLetters >= 4 && nonLatinRatio >= 0.35)
                || (titleStats.nonLatinLetters >= 2 && nonLatinRatio >= 0.65)
            if looksNonLatinTitle {
                if descriptionConfirmsTargetLanguage() {
                    return true
                }
                return false
            }
        }

        // Priority 3: On-device `NLLanguageRecognizer` on cleaned title.
        var titleFlaggedNonTarget = false
        if titleStats.totalLetters >= 12 && titleStats.wordCount >= 3 {
            let titleHypotheses = normalizedHypotheses(for: cleanedTitle)
            if let decision = decideFromHypotheses(
                titleHypotheses,
                targetISO: targetISO,
                wordCount: titleStats.wordCount,
                letterCount: titleStats.totalLetters,
                isTitleOnly: true
            ) {
                if decision {
                    return true
                }
                titleFlaggedNonTarget = true
            }
        }

        // Priority 4: Evaluate description (either to rescue a foreign-named title or resolve a short title).
        if let cleanedDesc, let descStats {
            if titleFlaggedNonTarget {
                // If description strongly confirms preferred language, rescue the video; otherwise reject.
                if descriptionConfirmsTargetLanguage() {
                    return true
                }
                return false
            }

            let combined = cleanedTitle.isEmpty ? cleanedDesc : "\(cleanedTitle). \(cleanedDesc)"
            let combinedStats = scriptStatistics(for: combined)

            if preferredLanguage.usesLatinScript && combinedStats.totalLetters >= 16 {
                let nonLatinRatio = Double(combinedStats.nonLatinLetters) / Double(combinedStats.totalLetters)
                if combinedStats.nonLatinLetters >= 6 && nonLatinRatio >= 0.35 {
                    return false
                }
            }

            if descStats.totalLetters >= 24 && descStats.wordCount >= 5 {
                let combinedHypotheses = normalizedHypotheses(for: combined)
                if let decision = decideFromHypotheses(
                    combinedHypotheses,
                    targetISO: targetISO,
                    wordCount: combinedStats.wordCount,
                    letterCount: combinedStats.totalLetters,
                    isTitleOnly: false
                ) {
                    return decision
                }
            }
        } else if titleFlaggedNonTarget {
            return false
        }

        // Ambiguous / very short / technical title (e.g. "RTX 5090", "F1 2026"): keep rather than false-reject.
        return true
    }

    private static func topHypothesis(_ hypotheses: [String: Double]) -> (key: String, value: Double)? {
        hypotheses.max(by: { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value < rhs.value }
            return lhs.key > rhs.key
        })
    }

    private static func decideFromHypotheses(
        _ hypotheses: [String: Double],
        targetISO: String,
        wordCount: Int,
        letterCount: Int,
        isTitleOnly: Bool
    ) -> Bool? {
        guard let top = topHypothesis(hypotheses) else {
            return nil
        }

        let preferredProb = hypotheses[targetISO] ?? 0.0

        // Matches preferred language or plausible bilingual/loanword title.
        if top.key == targetISO || preferredProb >= 0.22 {
            return true
        }

        if isTitleOnly {
            if wordCount >= 4 && top.value >= 0.60 && preferredProb < 0.12 {
                return false
            }
            if wordCount >= 3 && letterCount >= 14 && top.value >= 0.75 && preferredProb < 0.08 {
                return false
            }
            return nil
        } else {
            if top.value >= 0.72 && preferredProb < 0.12 {
                return false
            }
            return nil
        }
    }

    private static func normalizedHypotheses(for text: String) -> [String: Double] {
        let raw: [NLLanguage: Double] = recognizerLock.withLock { state in
            let recognizer = state.recognizer
            recognizer.reset()
            recognizer.processString(text)
            return recognizer.languageHypotheses(withMaximum: 5)
        }
        var merged: [String: Double] = [:]
        merged.reserveCapacity(raw.count)
        for (lang, prob) in raw where lang != .undetermined {
            if let iso = Video.normalizedLanguageCode(lang.rawValue) {
                merged[iso, default: 0.0] += prob
            }
        }
        return merged
    }

    private struct ScriptStats {
        var latinLetters: Int = 0
        var nonLatinLetters: Int = 0
        var wordCount: Int = 0
        var totalLetters: Int { latinLetters + nonLatinLetters }
    }

    private static func scriptStatistics(for text: String) -> ScriptStats {
        // NFKC compatibility decomposition maps stylized Mathematical Alphanumeric Symbols
        // ("𝐁𝐄𝐒𝐓 𝐏𝐂") and Fullwidth Latin ("ＶＡＰＯＲＷＡＶＥ") to standard ASCII Latin.
        let normalized = text.decomposedStringWithCompatibilityMapping
        var stats = ScriptStats()
        var greekLetters = 0
        var inWord = false

        for scalar in normalized.unicodeScalars {
            if scalar.properties.isAlphabetic {
                if isLatinLetterScalar(scalar) {
                    stats.latinLetters += 1
                } else if isGreekMathLetterScalar(scalar) {
                    greekLetters += 1
                } else {
                    stats.nonLatinLetters += 1
                }
                if !inWord {
                    stats.wordCount += 1
                    inWord = true
                }
            } else {
                inWord = false
            }
        }

        // Ignore Greek letters (α, β, γ, π, σ, ω) when mixed with Latin text (math/science/engineering titles),
        // while counting them as non-Latin when the title is predominantly Greek.
        if greekLetters > 0 && stats.latinLetters < 4 {
            stats.nonLatinLetters += greekLetters
        }
        return stats
    }

    private static func isLatinLetterScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (0x0041...0x005A).contains(v)
            || (0x0061...0x007A).contains(v)
            || (0x00C0...0x024F).contains(v)
            || (0x1E00...0x1EFF).contains(v)
    }

    private static func isGreekMathLetterScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (0x0370...0x03FF).contains(v) || (0x1F00...0x1FFF).contains(v)
    }

    /// Strips parenthetical/bracketed segments like `(京都グルメ)` or `【日本語】` for script-ratio
    /// checking ONLY when meaningful Latin text already exists outside the brackets.
    private static func stripParentheticalForeignGlossesIfLatinDominant(_ text: String) -> String {
        guard text.contains("(") || text.contains("[") || text.contains("【") || text.contains("（") else {
            return text
        }
        var outside = ""
        outside.reserveCapacity(text.count)
        var depth = 0
        for ch in text {
            if ch == "(" || ch == "[" || ch == "【" || ch == "（" {
                depth += 1
                continue
            }
            if ch == ")" || ch == "]" || ch == "】" || ch == "）" {
                if depth > 0 { depth -= 1 }
                continue
            }
            if depth == 0 {
                outside.append(ch)
            }
        }
        let outsideStats = scriptStatistics(for: outside)
        if outsideStats.latinLetters >= 4 && outsideStats.nonLatinLetters == 0 {
            return outside
        }
        return text
    }

    private static func cleanForLanguageDetection(_ raw: String, maxChars: Int) -> String {
        let truncated = raw.utf8.count > maxChars * 4 ? utf8SafePrefix(raw, maxBytes: maxChars * 4) : raw
        let tokens = truncated.split(whereSeparator: \.isWhitespace)
        var kept: [Substring] = []
        kept.reserveCapacity(tokens.count)
        for token in tokens {
            let lower = token.lowercased()
            if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("www.") {
                continue
            }
            if token.hasPrefix("#") || token.hasPrefix("@") {
                continue
            }
            // Drop emails, bare domains with paths (linktr.ee/..., youtu.be/...), and chapter timestamps (00:00).
            if lower.contains("@") && lower.contains(".") {
                continue
            }
            if isBareDomainOrURLToken(lower) || isTimestampToken(token) {
                continue
            }
            kept.append(token)
        }
        let joined = kept.joined(separator: " ")
        if joined.count > maxChars {
            return String(joined.prefix(maxChars))
        }
        return joined
    }

    private static func isBareDomainOrURLToken(_ lower: String) -> Bool {
        guard lower.contains("/") || lower.hasSuffix(".com") || lower.hasSuffix(".io")
            || lower.hasSuffix(".org") || lower.hasSuffix(".net") || lower.hasSuffix(".tv")
            || lower.hasSuffix(".gg") || lower.hasSuffix(".me") || lower.hasSuffix(".co") else {
            return false
        }
        let hostPart = lower.split(separator: "/", maxSplits: 1).first.map(String.init) ?? lower
        let labels = hostPart.split(separator: ".")
        guard labels.count >= 2, let tld = labels.last else { return false }
        return tld.count >= 2 && tld.count <= 6 && tld.allSatisfy { $0.isASCII && $0.isLetter }
    }

    private static func isTimestampToken(_ token: Substring) -> Bool {
        guard token.contains(":") else { return false }
        var digitCount = 0
        for scalar in token.unicodeScalars {
            let v = scalar.value
            if (0x30...0x39).contains(v) {
                digitCount += 1
            } else if v != 0x3A && v != 0x28 && v != 0x29 && v != 0x5B && v != 0x5D && v != 0x2D {
                return false
            }
        }
        return digitCount >= 3
    }

    private static func utf8SafePrefix(_ string: String, maxBytes: Int) -> String {
        guard string.utf8.count > maxBytes else { return string }
        let endIdx = string.utf8.index(string.startIndex, offsetBy: maxBytes)
        let aligned = endIdx.samePosition(in: string) ?? string.index(before: endIdx)
        return String(string[..<aligned])
    }

    private static func contentHash(title: String, descriptionPrefix: String) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        @inline(__always)
        func mix(_ str: String) {
            for byte in str.utf8 {
                hash ^= UInt64(byte)
                hash &*= 1_099_511_628_211
            }
            hash ^= 0xFF
            hash &*= 1_099_511_628_211
        }
        mix(title)
        mix(descriptionPrefix)
        return hash
    }

    private static func evictHalf<K: Hashable, V>(_ cache: inout [K: V]) {
        let dropCount = cache.count / 2
        guard dropCount > 0 else { return }
        var dropped = 0
        for key in cache.keys {
            cache.removeValue(forKey: key)
            dropped += 1
            if dropped >= dropCount { break }
        }
    }
}
