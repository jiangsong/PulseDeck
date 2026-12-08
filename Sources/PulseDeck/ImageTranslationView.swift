import NaturalLanguage
import SwiftUI
import Translation

enum TranslationLanguage: String, CaseIterable, Hashable, Identifiable {
    case auto = "auto"
    case simplifiedChinese = "zh-Hans"
    case traditionalChinese = "zh-Hant"
    case english = "en"
    case japanese = "ja"
    case korean = "ko"
    case french = "fr"
    case german = "de"
    case spanish = "es"

    var id: String { rawValue }

    static let targetLanguages: [TranslationLanguage] = allCases.filter { $0 != .auto }

    var title: LocalizedStringKey {
        switch self {
        case .auto: return "Auto Detect"
        case .simplifiedChinese: return "Simplified Chinese"
        case .traditionalChinese: return "Traditional Chinese"
        case .english: return "English"
        case .japanese: return "Japanese"
        case .korean: return "Korean"
        case .french: return "French"
        case .german: return "German"
        case .spanish: return "Spanish"
        }
    }

    func resolvedSource(for text: String) -> Locale.Language {
        if self != .auto { return Locale.Language(identifier: rawValue) }
        switch NLLanguageRecognizer.dominantLanguage(for: text) {
        case .simplifiedChinese: return Locale.Language(identifier: "zh-Hans")
        case .traditionalChinese: return Locale.Language(identifier: "zh-Hant")
        case .japanese: return Locale.Language(identifier: "ja")
        case .korean: return Locale.Language(identifier: "ko")
        case .french: return Locale.Language(identifier: "fr")
        case .german: return Locale.Language(identifier: "de")
        case .spanish: return Locale.Language(identifier: "es")
        case .english: return Locale.Language(identifier: "en")
        default:
            if text.range(of: #"\p{Han}"#, options: .regularExpression) != nil {
                return Locale.Language(identifier: "zh-Hans")
            }
            return Locale.Language(identifier: "en")
        }
    }

    var targetLocale: Locale.Language {
        Locale.Language(identifier: self == .auto ? "en" : rawValue)
    }
}

enum ImageTranslationDirection: CaseIterable, Hashable {
    case chineseToEnglish
    case englishToChinese
    case englishToTraditionalChinese

    var title: LocalizedStringKey {
        switch self {
        case .chineseToEnglish: return "Chinese to English"
        case .englishToChinese: return "English to Simplified Chinese"
        case .englishToTraditionalChinese: return "English to Traditional Chinese"
        }
    }

    static func suggested(for text: String) -> Self {
        switch NLLanguageRecognizer.dominantLanguage(for: text) {
        case .simplifiedChinese, .traditionalChinese: return .chineseToEnglish
        case .english: return preferredChinese
        default:
            let hasHanText = text.range(of: #"\p{Han}"#, options: .regularExpression) != nil
            return hasHanText ? .chineseToEnglish : preferredChinese
        }
    }

    static func suggestedTarget(for text: String) -> TranslationLanguage {
        switch suggested(for: text) {
        case .chineseToEnglish: return .english
        case .englishToChinese: return .simplifiedChinese
        case .englishToTraditionalChinese: return .traditionalChinese
        }
    }

    func languages(for text: String) -> (source: Locale.Language, target: Locale.Language) {
        let english = Locale.Language(identifier: "en")
        switch self {
        case .chineseToEnglish:
            let chinese = NLLanguageRecognizer.dominantLanguage(for: text) == .traditionalChinese ? "zh-Hant" : "zh-Hans"
            return (Locale.Language(identifier: chinese), english)
        case .englishToChinese:
            return (english, Locale.Language(identifier: "zh-Hans"))
        case .englishToTraditionalChinese:
            return (english, Locale.Language(identifier: "zh-Hant"))
        }
    }

    private static var preferredChinese: Self {
        let language = Locale.Language(identifier: Locale.preferredLanguages.first ?? "zh-Hans")
        return language.script?.identifier == "Hant" ? .englishToTraditionalChinese : .englishToChinese
    }
}

@available(macOS 15.0, *)
struct ImageTranslationView: View {
    private struct Request {
        let id = UUID()
        let text: String
        let source: Locale.Language
        let target: Locale.Language
    }

    let source: String
    @State private var sourceLanguage: TranslationLanguage = .auto
    @State private var targetLanguage: TranslationLanguage
    @State private var configuration: TranslationSession.Configuration?
    @State private var request: Request?
    @State private var translation = ""
    @State private var message: String?
    @State private var isPreparingLanguage = false

    init(source: String) {
        self.source = source
        _targetLanguage = State(initialValue: ImageTranslationDirection.suggestedTarget(for: source))
    }

    var body: some View {
        let activeRequest = request
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Picker("Source Language", selection: $sourceLanguage) {
                    ForEach(TranslationLanguage.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                Image(systemName: "arrow.right")
                    .foregroundStyle(.secondary)
                Picker("Target Language", selection: $targetLanguage) {
                    ForEach(TranslationLanguage.targetLanguages) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                Button("Translate", action: start)
                    .disabled(source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || request != nil)
                Spacer()
                CopyImageTextButton(title: "Copy Translation", text: translation)
            }
            if request != nil {
                HStack {
                    ProgressView(isPreparingLanguage ? "Preparing translation languages…" : "Translating…")
                        .controlSize(.small)
                    Button("Cancel", action: clear)
                }
            }
            if let message {
                Text(message).foregroundStyle(.secondary)
            }
            if !translation.isEmpty {
                ScrollView {
                    Text(translation)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 70)
                .accessibilityLabel("Translation")
            }
        }
        .onChange(of: source) { _ in clear() }
        .onChange(of: sourceLanguage) { _ in clear() }
        .onChange(of: targetLanguage) { _ in clear() }
        .translationTask(configuration) { session in
            guard let activeRequest else { return }
            await translate(activeRequest, session: session)
        }
    }

    private func start() {
        let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, request == nil else { return }
        let src = sourceLanguage.resolvedSource(for: text)
        let dst = targetLanguage.targetLocale
        message = nil
        translation = ""
        request = Request(text: text, source: src, target: dst)
        if configuration?.source == src, configuration?.target == dst {
            configuration?.invalidate()
        } else {
            configuration = TranslationSession.Configuration(source: src, target: dst)
        }
    }

    private func clear() {
        request = nil
        configuration = nil
        translation = ""
        message = nil
        isPreparingLanguage = false
    }

    @MainActor private func translate(_ job: Request, session: TranslationSession) async {
        guard request?.id == job.id else { return }
        defer {
            if request?.id == job.id {
                request = nil
                isPreparingLanguage = false
            }
        }
        let availability = await LanguageAvailability().status(from: job.source, to: job.target)
        guard request?.id == job.id, !Task.isCancelled else { return }
        guard availability != .unsupported else {
            message = String(localized: "This translation direction is unavailable on this Mac.")
            return
        }
        do {
            if availability == .supported {
                isPreparingLanguage = true
                try await session.prepareTranslation()
                guard request?.id == job.id, !Task.isCancelled else { return }
                isPreparingLanguage = false
            }
            try Task.checkCancellation()
            let response = try await session.translate(job.text)
            guard request?.id == job.id, !Task.isCancelled else { return }
            translation = response.targetText
        } catch {
            guard request?.id == job.id, !Task.isCancelled else { return }
            message = error.localizedDescription
        }
    }
}

@available(macOS 14.4, *)
struct ImageTranslationPopover: View {
    let source: String
    @State private var presentsTranslation = false

    var body: some View {
        Button("Translate…") { presentsTranslation = true }
            .disabled(source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .translationPresentation(isPresented: $presentsTranslation, text: source)
    }
}
