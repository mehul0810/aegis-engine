# Independent skeletal measurement comparisons (issue #199)

The version 1 optional [body binding](skinned-mesh.md#diagnostic-body-measurements)
already defines the stable joint layout, local joint axes and coupled limits,
landmark attachment, kilograms and local segment centres. It checks exact
approved profiles for the same rig, and the existing V2 mesh pack carries
that definition into the motion runtime. It deliberately cannot establish the
anatomical accuracy of those authored values.

Consumers can now construct `SkeletalBody.MeasurementReference` from an
independently prepared set of measurements, then compare the existing body
rather than introducing another skeleton or pack format. Version 1 uses
right-handed, Y-up skeleton-space metres, kilograms, and directed axis angles
in radians. The caller must register the reference in that exact coordinate
frame and declare a corresponding pose (the rest pose is the default).
There is no implicit scaling, limb mirroring, or fitting of reference
measurements to the candidate being evaluated.

The reference contains:

- an opaque reference identifier, declared total mass, and total mass tolerance;
- one record per contributing segment, keyed by stable joint ID: joint
  centre, segment centre of mass, mass, and independent tolerances for each;
- one record per landmark, keyed by stable landmark ID and owning joint
  ID: point, directed unit axis, distance and angular tolerances.

Optionally supply an independently measured whole-body centre of mass and
absolute distance tolerance. This additional pose/frame-specific check
compares the actual sampled body centre to an externally declared target;
it does not derive that target or borrow tolerances from the candidate or
individual segment rows. The report distinguishes an absent centre gate
(nil) from an accepted or failed one, and any failure rejects the complete
comparison including the existing opt-in pack admission. This provides an
additional static balance reference, not a dynamics or support-force test.

All tolerances are absolute, finite and nonnegative; a directed angle
tolerance is at most pi. Supply quantitative acceptance limits **before**
checking the candidate. Initialisation rejects unsupported versions,
duplicate IDs, nonfinite points, nonunit axes, nonpositive masses,
inconsistent segment mass sums, and row counts outside 1...256. The existing
binding remains responsible for rejecting invalid skeleton hierarchies,
coupled limits and scaling. No additional dependencies or runtime target
are introduced.

Call `body.compareMeasurements(to: reference)` before accepting an asset.
When checking a measured non-rest pose, supply `pose:` from the same rig
and align the independent reference to that pose. The comparison returns
nil if the candidate cannot be sampled or identifiers and owning joints
do not match completely. Otherwise, the immutable result identifies the
candidate skeleton and authored/measured source, the reference ID,
total-mass error, and ordered per-segment and per-landmark errors. A
comparison is accepted only when **every** bound is met, inclusively.
Comparing each segment separately prevents compensating errors from
hiding behind a plausible total mass. Do not install the candidate on nil
or a rejected report; keep the previous working body. This optional
cook/install diagnostic is complementary to the exact binding check and
does not change existing rigs.

For example, an asset consumer that has already verified the reference's
rights, identity and applicability:

```swift
guard let report = proposedBody.compareMeasurements(to: approvedReference),
      report.accepted else {
    return // retain current body and report the mismatch or residuals
}
// The existing bound profile and pack checks still apply.
```

The existing `SkinnedMeshPack` encode/read/decode APIs also provide opt-in
`measurementReference:` overloads. The writer checks the body before encoding
and checks the reloaded, normalized V2 representation against the same frozen
reference before returning the bytes. The verified readers retain the existing
bounded parser and regular-file policy, but reject a missing body, mismatched
reference or outside-tolerance report before handing back an asset. Ordinary
V1/V2 APIs are unchanged. The opt-in writer incurs a second bounded reload
rather than bypassing the original writer's validation.

The rows are sorted when constructing the reference. Comparisons sample
bounded existing rig tables once, resolve stable IDs once and perform
linear measurement comparisons with no frame-loop requirement. Unit
fixtures in `SkeletalMeasurementReferenceTests` cover two separately
specified asymmetric fictional proportions, individually failing
mass and direction checks, wrong attachments, missing correspondence,
malformed inputs, inclusive limits and opt-in V2 cook/load acceptance. They are analytic controls, not
reference measurements of real adults. No executable checks have been
run for this draft.

Remaining qualification under #199: independently sourced and
rights-cleared adult measurement references with frozen workload-specific
tolerances; balance and contact checks in two pinned consumers (including
asset preparation and playback); physical continuity during detail
transitions, timing, memory and fault/replacement recovery. No Level 3
promotion or anatomical accuracy claim follows from this feature alone.
