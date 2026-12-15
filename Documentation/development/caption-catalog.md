# Game-owned caption catalogs

Package an original UTF-8 table with the consumer, for example with
`.copy("cinema.tsv")` in its SwiftPM target. The consumer bounds the read
to 262,145 bytes to detect oversize input before decoding. Pass the resulting
Data to `AegisCore.CaptionCatalog(tsv:fallback:)`. Keep the prior immutable
catalog if validation fails. The game chooses the language, stores the
setting, maps regional preferences to supported languages and refreshes
`SceneOverlayContent` when it changes.

Use LF rows with four tab-separated fields, no header or escaping.

```text
en	1	one	One stop
en	1	other	Platform 12
es	1	other	Andén 12
ja	1	other	ホーム 12
ar	1	other	الرصيف 12 A
```

Use a canonical unsigned 32-bit decimal ID. A language and ID pair requires
one `other` row and may add unique `zero`, `one`, `two`, `few` and `many`
rows. Empty lines are ignored. Limit input to 256 KiB, 256 language and ID
pairs and 256 UTF-8 bytes per nonempty caption. C0 and C1 controls, DEL
and directional embedding or override controls U+202A through U+202E fail
admission. The fallback language must have at least one entry. Package only
reviewed text. Admission cannot detect misleading visually similar strings.

`caption(_:language:count:)` uses the fallback language when the requested
pair is missing. If both are missing it returns nil, allowing the caller to
retain its prior caption or choose a localized placeholder. An absent count
or missing form selects `other`. Forms are authored strings with no format
substitution. For unsigned integers English and Spanish select one at 1,
Spanish also selects many at positive multiples of a million. Japanese uses
other. Arabic uses zero, one and two at those exact numbers, then few for
final two digits 03–10 and many for 11–99. All remaining values select
other. Fractions, ordinals, number formatting and automatic locale
negotiation are outside scope.

Use the same IDs for [shot bindings](cinematic-timeline.md) and localized
dialogue lines. Keep the frame counts and choice order fixed across languages.
Apply the overlay's separate heading and item byte limits before publishing.
AppKit owns shaping, natural text direction and system font fallback. The
fixture embeds no downloadable fonts. Test new scripts on target systems.

## Regression and measurement

Run `AEGIS_TEST_CAPTION_COST=1 swift test -j 2 --filter CaptionCatalogTests`.
After four warmups the frozen 640 × 400 offscreen fixture requires p95 below
10 ms for 80 lookup, presentation and layout swaps at 150% scale. Check
selected control labels, focus behavior, text bounds, high contrast and
long mixed Arabic and Latin text paging at 320 × 200. The engine-owned
SwiftPM client reads a bundled table and measures lookup and presentation
without layout. The byte ceiling covers source data, excluding dictionary
overhead, fonts and AppKit caches. String and layout assertions do not
verify every glyph, visual reading order, physical presentation or independent
consumer qualification.
