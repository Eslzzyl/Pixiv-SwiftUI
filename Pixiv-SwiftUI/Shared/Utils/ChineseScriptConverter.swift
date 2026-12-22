import Foundation
import NaturalLanguage

nonisolated enum ChineseScriptConversion: String, Codable, CaseIterable, Sendable {
    case off
    case toSimplified
    case toTraditional

    var displayName: String {
        switch self {
        case .off: return String(localized: "保持原文")
        case .toSimplified: return String(localized: "简体中文")
        case .toTraditional: return String(localized: "繁体中文")
        }
    }
}

nonisolated enum NovelSourceLanguage: String, Codable, CaseIterable, Sendable {
    case automatic
    case chinese
    case japanese

    var displayName: String {
        switch self {
        case .automatic: return String(localized: "自动")
        case .chinese: return String(localized: "中文")
        case .japanese: return String(localized: "日文")
        }
    }
}

nonisolated enum NovelDetectedLanguage: String, Sendable {
    case chinese
    case japanese
    case other
    case undetermined

    var displayName: String {
        switch self {
        case .chinese: return String(localized: "中文")
        case .japanese: return String(localized: "日文")
        case .other: return String(localized: "其他")
        case .undetermined: return String(localized: "未确定")
        }
    }
}

nonisolated enum ChineseScriptConverter {
    private static let detectionConfidenceThreshold = 0.8
    private static let detectionMarginThreshold = 0.25
    private static let detectionMarginMinimumConfidence = 0.6

    static func detectLanguage(in texts: [String]) -> NovelDetectedLanguage {
        guard !Task.isCancelled else { return .undetermined }

        let text = texts.joined(separator: "\n")
        guard !Task.isCancelled else { return .undetermined }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .undetermined
        }

        let recognizer = NLLanguageRecognizer()
        guard !Task.isCancelled else { return .undetermined }
        recognizer.processString(text)
        guard !Task.isCancelled else { return .undetermined }

        let hypotheses = recognizer.languageHypotheses(withMaximum: 5)
        guard !Task.isCancelled else { return .undetermined }
        guard let best = hypotheses.max(by: { $0.value < $1.value }) else {
            return .undetermined
        }

        let secondBestConfidence = hypotheses
            .filter { $0.key != best.key }
            .map(\.value)
            .max() ?? 0
        let hasSufficientConfidence = best.value >= detectionConfidenceThreshold
        let hasSensibleMargin = best.value >= detectionMarginMinimumConfidence
            && best.value - secondBestConfidence >= detectionMarginThreshold
        guard hasSufficientConfidence || hasSensibleMargin else {
            return .undetermined
        }

        switch best.key {
        case .simplifiedChinese, .traditionalChinese:
            return .chinese
        case .japanese:
            return .japanese
        case .undetermined:
            return .undetermined
        default:
            return .other
        }
    }

    static func convert(_ text: String, mode: ChineseScriptConversion) -> String {
        guard !text.isEmpty, mode != .off, !Task.isCancelled else { return text }

        let transform: StringTransform
        switch mode {
        case .off:
            return text
        case .toSimplified:
            transform = StringTransform("Hant-Hans")
        case .toTraditional:
            transform = StringTransform("Hans-Hant")
        }
        return text.applyingTransform(transform, reverse: false) ?? text
    }

    static func isChineseTargetLanguage(_ language: String) -> Bool {
        let normalized = language.replacingOccurrences(of: "_", with: "-")
        guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return Locale(identifier: normalized).language.languageCode?.identifier.caseInsensitiveCompare("zh") == .orderedSame
    }
}
