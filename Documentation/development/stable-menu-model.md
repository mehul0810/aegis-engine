# Stable-ID dynamic menus

Implementation slice for [#89](https://github.com/mehul0810/aegis-engine/issues/89).
The existing native overlay accepts bounded text and index selection, and
`SceneMenuNavigation` retains indices for static menus. The optional
`SceneMenuModel` adds stable page/action identifiers and availability for games
whose options change while a menu is open. The existing positional APIs keep
their behavior for enabled rows.

A game enters a validated page with 1...12 uniquely identified nonzero rows.
The stack has at most eight distinct page IDs. Every label is validated by
the existing overlay contract. A game can replace its current page with a
new version bearing the same page ID. Selection follows the stable action
ID after relabel/reorder, falls back to the first enabled row if that action
is unavailable, or remains nil when every option is disabled. Back restores
the previous page and its selection. Next/previous wraps past disabled rows.

Render `model.content(...)` through the existing `NativeSceneOverlay` and its
native buttons. Bind the game's existing keyboard/controller action adapter
to model movement and selectedID. Set `onActivateItemID` for pointer
activation, checking the displayed page ID and using
`model.activation(pageID:itemID:)` before invoking game-owned actions.
Republish content when a page changes; preserve the displayed page ID with
the callback. Disabled rows are visibly muted and native buttons are disabled;
they cannot be focused by logical menu navigation or activated by the
overlay. An all-disabled menu is not a passive HUD. Native input first
responder ownership is unchanged. The overlay rejects stale laid-out
content, including reordered rows that have identical labels. The stable-ID
callback takes precedence over the legacy index callback where IDs exist.

This path remains bounded by the existing menu/label/depth limits and does
not prescribe game actions or alter localization. Test source covers
navigation, replacements, all-disabled states, bounds, pointer activation
and stale layout. Suggested commands on a supported host:
`swift test --filter SceneMenuModelTests` and
`swift test --filter NativeSceneOverlayTests`. No tests/build executed in this
draft. Physical input, rendered resizing and contrast checks, independent
consumer evidence and measured performance remain open under #89. Screen-reader
checks are excluded by owner direction, not passed; no accessibility
conformance is claimed.

### Dynamic ancestor updates

Use `replaceOpenPage(with:)` to update an existing ancestor during a
submenu without changing the current navigation depth or focus. Available
selection is preserved by stable row ID; if that row disappears or becomes
disabled, returning selects the first enabled row (or none). This is useful
for capability and locale changes while settings are open. Pages carry
the overlay's explicit reading direction; an optional independent caption
direction supports fallback language captions. Existing callers remain
left-to-right by default. Tests are authored but not executed; physical
controller, rendering and consumer evidence remain open.
