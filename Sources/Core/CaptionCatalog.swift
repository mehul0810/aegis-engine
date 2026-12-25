import Foundation

/// Bounded, game-packaged UTF-8 table. One row per language, numeric key
/// and cardinal form. The game owns the selected language and fallback.
public struct CaptionCatalog: Sendable {
    public enum Language: String, Sendable {
        case en, es, ja, ar
    }

    public enum ReadingDirection: Sendable, Equatable {
        case leftToRight, rightToLeft
    }

    /// The language of the returned text, not necessarily the requested one.
    /// This lets mixed-language overlays choose a direction per caption.
    public struct ResolvedCaption: Sendable, Equatable {
        public let text: String
        public let language: Language

        public var direction: ReadingDirection { language.readingDirection }
    }

    private enum Form: String, Sendable {
        case zero, one, two, few, many, other
    }

    private struct Key: Hashable, Sendable {
        let language: Language
        let id: UInt32
    }

    private let entries: [Key: [Form: String]]
    public let fallback: Language
    public let availableLanguages: Set<Language>
    public let byteCount: Int

    public init?(tsv: Data, fallback: Language) {
        guard (1...262144).contains(tsv.count), let text = String(data: tsv, encoding: .utf8) else { return nil }
        var table = [Key: [Form: String]]()
        for row in text.split(separator: "\n", maxSplits: 1536) {
            let fields = row.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false)
            guard fields.count == 4, fields[0].utf8.count == 2,
                  let language = Language(rawValue: String(fields[0])),
                  (1...10).contains(fields[1].utf8.count), let id = UInt32(fields[1]),
                  String(id) == fields[1], fields[2].utf8.count <= 5,
                  let form = Form(rawValue: String(fields[2])),
                  (1...256).contains(fields[3].utf8.count),
                  fields[3].unicodeScalars.allSatisfy({ $0.value >= 32 && !(127...159).contains($0.value) &&
                    !(0x202A...0x202E).contains($0.value) }) else { return nil }
            let key = Key(language: language, id: id)
            guard table[key]?[form] == nil, table.count < 256 || table[key] != nil else { return nil }
            table[key, default: [:]][form] = String(fields[3])
        }
        guard table.keys.contains(where: { $0.language == fallback }),
              table.values.allSatisfy({ $0[.other] != nil }) else { return nil }
        self.fallback = fallback
        entries = table
        availableLanguages = Set(table.keys.map(\.language))
        byteCount = tsv.count
    }

    /// Return the authored form verbatim. No format strings or substitution.
    /// A missing language/key pair uses the fallback's own plural rule.
    public func caption(_ id: UInt32, language: Language, count: UInt32? = nil) -> String? {
        resolvedCaption(id, language: language, count: count)?.text
    }

    /// Resolve text and its actual source language together. Preserves the
    /// existing fallback and cardinal-form rules for callers of caption().
    public func resolvedCaption(_ id: UInt32, language: Language, count: UInt32? = nil) -> ResolvedCaption? {
        var selected = language
        if entries[Key(language: language, id: id)] == nil { selected = fallback }
        guard let forms = entries[Key(language: selected, id: id)] else { return nil }
        guard let n = count else {
            return forms[.other].map { ResolvedCaption(text: $0, language: selected) }
        }
        let form: Form
        switch selected {
        case .en: form = n == 1 ? .one : .other
        case .es: form = n == 1 ? .one : (n > 0 && n % 1_000_000 == 0 ? .many : .other)
        case .ja: form = .other
        case .ar:
            switch n {
            case 0: form = .zero
            case 1: form = .one
            case 2: form = .two
            default:
                switch n % 100 {
                case 3...10: form = .few
                case 11...99: form = .many
                default: form = .other
                }
            }
        }
        return (forms[form] ?? forms[.other]).map { ResolvedCaption(text: $0, language: selected) }
    }
}
