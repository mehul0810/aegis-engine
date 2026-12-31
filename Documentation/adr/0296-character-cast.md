# ADR 0296: Generate editable actors in the native lab

## Decision

For the facial variation work in [#79](https://github.com/mehul0810/aegis-engine/issues/79),
keep the reusable [sampler](0275-character-variation.md) in Core. Put the
[Cast V1 profile](../../Samples/NativeWindow/CharacterCast.swift) beside
the lab's sculpt controls. Its six body builds share a column across
shoulders, chest, waist, hips, depth, thighs, calves and neck. Stature,
pigment, hair and clothing use separate groups. Keep the face sampler
unchanged. Scale its offsets for this profile to limit compounded changes
at the jaw, orbits and cheeks. Changing these coefficients, keys or
columns requires a new cast calibration version.

Lock a control by copying its current signed value after sampling, even
when the value is zero. All sculpt point offsets stay fixed. Other
controls depend only on the version, seed and stable positive actor ID.
Store those numbers as decimal strings so tools with smaller integer
ranges can still read them exactly. Each project remains a V1 project
pinned to one source digest. The cast manifest records the template and
locks used to generate it. Opening a project loads the individual edits.
Locks belong to the current editor session.

## Consequences

Preview and export use the same mapping as New person and a single extra
portrait renderer on the lab's existing resource ledger. A failure cannot
leave a partially edited character in the viewport or a half-published
cast in the destination. A cast contains at most 32 actors. Reject repeated
settings within that batch. Do not reroll a stable ID. Two designs can
still look alike, especially when most traits are locked. Validate fit,
visibility and motion on the chosen asset. This workflow supplies editable
designs and pictures. The game owns its actor IDs, runtime assets, LOD
and population budget.
