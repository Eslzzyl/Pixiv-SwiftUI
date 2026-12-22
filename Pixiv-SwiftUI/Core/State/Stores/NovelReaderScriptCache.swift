import Foundation
import Observation

nonisolated struct NovelScriptSource: Sendable {
    let id: Int
    let text: String
    let rubyBase: String?
    let rubyReading: String?
    let canConvert: Bool
}

nonisolated struct NovelScriptTranslation: Sendable, Equatable {
    let text: String
    let targetLanguage: String
}

nonisolated struct NovelScriptTranslatedText: Sendable {
    let source: NovelScriptTranslation
    let text: String
}

nonisolated struct NovelScriptPresentation: Sendable {
    let title: String
    let originals: [Int: NovelScriptSource]
    let translations: [Int: NovelScriptTranslatedText]
}

@MainActor
@Observable
final class NovelReaderDisplayText {
    var text: String
    var rubyBase: String?
    var rubyReading: String?
    var translation: String?

    init(source: NovelScriptSource) {
        text = source.text
        rubyBase = source.rubyBase
        rubyReading = source.rubyReading
    }
}

actor NovelReaderScriptCache {
    private var generation: UInt = 0
    private var title = ""
    private var sources: [NovelScriptSource] = []
    private var detectedLanguage: NovelDetectedLanguage = .undetermined
    private var originalCaches: [ChineseScriptConversion: (title: String, texts: [Int: NovelScriptSource])] = [:]
    private var translationCaches: [Int: TranslationCache] = [:]

    private struct TranslationCache {
        let source: NovelScriptTranslation
        var results: [ChineseScriptConversion: String]
    }

    func reset(title: String, sources: [NovelScriptSource], generation: UInt) -> NovelDetectedLanguage {
        guard generation >= self.generation else { return detectedLanguage }
        self.generation = generation
        self.title = title
        self.sources = sources
        originalCaches.removeAll(keepingCapacity: true)
        translationCaches.removeAll(keepingCapacity: true)
        var languageTexts = [title]
        languageTexts.reserveCapacity(sources.count + 1)
        for source in sources where source.canConvert {
            languageTexts.append(source.text)
        }
        detectedLanguage = ChineseScriptConverter.detectLanguage(in: languageTexts)
        return detectedLanguage
    }

    func presentation(
        mode: ChineseScriptConversion,
        sourceLanguage: NovelSourceLanguage,
        translations: [Int: NovelScriptTranslation],
        generation: UInt
    ) -> NovelScriptPresentation? {
        guard self.generation == generation, !Task.isCancelled else { return nil }
        let convertOriginal: Bool
        switch sourceLanguage {
        case .automatic:
            convertOriginal = detectedLanguage == .chinese
        case .chinese:
            convertOriginal = true
        case .japanese:
            convertOriginal = false
        }
        let effectiveMode = convertOriginal ? mode : .off
        let originals: (title: String, texts: [Int: NovelScriptSource])
        if let cached = originalCaches[effectiveMode] {
            originals = cached
        } else {
            var texts: [Int: NovelScriptSource] = [:]
            texts.reserveCapacity(sources.count)
            for source in sources {
                guard !Task.isCancelled else { return nil }
                if effectiveMode == .off || !source.canConvert {
                    texts[source.id] = source
                } else {
                    texts[source.id] = NovelScriptSource(
                        id: source.id,
                        text: ChineseScriptConverter.convert(source.text, mode: effectiveMode),
                        rubyBase: source.rubyBase.map { ChineseScriptConverter.convert($0, mode: effectiveMode) },
                        rubyReading: source.rubyReading.map { ChineseScriptConverter.convert($0, mode: effectiveMode) },
                        canConvert: true
                    )
                }
            }
            let convertedTitle = ChineseScriptConverter.convert(title, mode: effectiveMode)
            guard !Task.isCancelled else { return nil }
            originals = (convertedTitle, texts)
            originalCaches[effectiveMode] = originals
        }
        var displayedTranslations: [Int: NovelScriptTranslatedText] = [:]
        displayedTranslations.reserveCapacity(translations.count)
        for (index, source) in translations {
            guard let text = translation(source, index: index, mode: mode, generation: generation) else { return nil }
            displayedTranslations[index] = NovelScriptTranslatedText(source: source, text: text)
        }
        return NovelScriptPresentation(title: originals.title, originals: originals.texts, translations: displayedTranslations)
    }

    func translation(
        _ source: NovelScriptTranslation,
        index: Int,
        mode: ChineseScriptConversion,
        generation: UInt
    ) -> String? {
        guard self.generation == generation, !Task.isCancelled else { return nil }
        guard mode != .off, ChineseScriptConverter.isChineseTargetLanguage(source.targetLanguage) else {
            return source.text
        }
        if let cached = translationCaches[index], cached.source == source, let result = cached.results[mode] {
            return result
        }
        let result = ChineseScriptConverter.convert(source.text, mode: mode)
        guard !Task.isCancelled else { return nil }
        if translationCaches[index]?.source != source {
            translationCaches[index] = TranslationCache(source: source, results: [mode: result])
        } else {
            translationCaches[index]?.results[mode] = result
        }
        return result
    }
}
