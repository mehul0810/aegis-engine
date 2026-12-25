extension CaptionCatalog.Language {
    /// Direction of the supported catalog language. This is metadata for
    /// consumers, not a replacement for native Unicode bidirectional layout.
    public var readingDirection: CaptionCatalog.ReadingDirection {
        self == .ar ? .rightToLeft : .leftToRight
    }
}

extension CaptionCatalog {
    public static var maximumPreferredIdentifiers: Int { 16 }
    public static var maximumLocaleIdentifierBytes: Int { 64 }

    /// Select the first explicitly preferred language present in the catalog.
    /// Accept language tags such as "es-419" and platform-style "en_US".
    /// Only the primary language is matched. Invalid/unsupported identifiers
    /// are skipped; an absence of matches selects the configured fallback.
    /// An oversized preference list is rejected before processing any value.
    ///
    /// This is deliberately a bounded language selector, not a full BCP 47
    /// parser or a script-/region-specific translation resolver.
    public func language(forPreferredIdentifiers identifiers: [String]) -> Language? {
        guard identifiers.count <= Self.maximumPreferredIdentifiers else { return nil }
        for identifier in identifiers {
            if let language = Self.primaryLanguage(identifier), availableLanguages.contains(language) {
                return language
            }
        }
        return fallback
    }

    private static func primaryLanguage(_ identifier: String) -> Language? {
        let bytes = identifier.utf8.prefix(maximumLocaleIdentifierBytes + 1)
        guard (2...maximumLocaleIdentifierBytes).contains(bytes.count) else { return nil }

        let parts = bytes.split(omittingEmptySubsequences: false) { $0 == 45 || $0 == 95 }
        guard let primary = parts.first, primary.count == 2,
              primary.allSatisfy(isASCIILetter),
              parts.dropFirst().allSatisfy({
                  (1...8).contains($0.count)
                      && $0.allSatisfy { isASCIILetter($0) || (48...57).contains($0) }
              }) else { return nil }
        return Language(rawValue: String(decoding: primary, as: UTF8.self).lowercased())
    }

    private static func isASCIILetter(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte)
    }
}
