# Game-owned caption locale selection

Implementation slice for [#150](https://github.com/mehul0810/aegis-engine/issues/150).
This adds an opt-in Core API to the existing four-language `CaptionCatalog`;
it does not replace the caption parser or the native overlay.

## Consumer contract

Keep the game-owned TSV in the consumer's packaged resources. Supply its
validated bytes to `CaptionCatalog(tsv:fallback:)`. A game that already uses
`AegisAssets.AssetFileStore` can read that catalog through its authenticated
asset manifest instead of introducing another file loader.

At launch or on an explicit settings change, the game can choose a preferred
language from an ordered list of at most 16 identifiers (64 UTF-8 bytes each).

```swift
func localizedArrival(in catalog: CaptionCatalog) -> CaptionCatalog.ResolvedCaption? {
    let preferences = ["es-419", "en-US"]
    guard let language = catalog.language(forPreferredIdentifiers: preferences) else {
        // Preference list exceeds the limit. Keep the last known selection.
        return nil
    }
    return catalog.resolvedCaption(1, language: language, count: 2)
}
// Pass caption.text to the existing game-owned overlay.
// Use caption.language and caption.direction for native formatting/layout.
```

The first available primary language wins, independent of the process locale.
The selector recognizes case-insensitive English, Spanish, Japanese and Arabic
primary subtags; it permits hyphen/underscore-separated ASCII tag components,
but does not implement full BCP 47 validation or regional/script translations.
Malformed or unsupported tags are skipped. With no match, the catalog's
explicit fallback is selected. Preference arrays over the limit are rejected.

A language can have only some keys translated. A missing key in the chosen
language uses the configured fallback's own plural rule; missing keys in both
return nil. Missing cardinal forms within an otherwise translated key use that
language's authored `other` form. The resolved text includes its actual source
language and direction (Arabic right-to-left; other supported languages
left-to-right), including when the requested language and source differ.
Existing `caption` callers still receive the same authored string, without
interpolation; selection is stateless and immutable.

Selection is performed at launch/settings changes, not on each frame. Lookup
uses the existing bounded dictionaries; the only new persistent data is the
set of at most four available languages. There are no new packages or OS locale
dependencies.

## Verification status

Regression source covers preferences, unsupported/malformed tags, caps,
fallback plural rules, per-caption direction and repeated locale switching:
`swift test --filter CaptionLocaleSelectionTests` on a supported macOS host.
Existing `CaptionCatalogTests` in the rendering suite remain the compatibility
checks for caption pluralization and AppKit overlay paging/resizing.

No test/build was executed for this draft. Native text shaping, mirrored
layout, font resources, regional variants, larger language/plural coverage,
number formatting, measured cost, and independently pinned consumer acceptance
remain outstanding for #150. Direction metadata alone is not proof of visible
bidirectional layout or accessibility. No capability qualification is changed.

### Native overlay direction

Pass the resolved menu language's `readingDirection` to
`SceneOverlayContent`; supply an independent `captionDirection` from the
actual `ResolvedCaption.direction` when a translated key falls back to another
language. The default retains existing left-to-right layout. The AppKit
overlay sets base paragraph direction and alignment for heading, hints,
menu rows and captions, and mirrors the passive HUD anchor for RTL menus.
The game still owns localized text and navigation ordering; it must not
reverse strings manually. Regression source exercises language switches,
mixed-direction fallback captions and the HUD anchor. Visual shaping,
font coverage, performance, localized consumer acceptance and physical
viewpoint checks are not yet qualified.
