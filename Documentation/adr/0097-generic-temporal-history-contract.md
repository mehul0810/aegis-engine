# ADR 0097: Generic temporal history validity contract

Previously numbered 0075. [Record before renumbering](https://github.com/mehul0810/aegis-engine/blob/5ff0bcb3dd9cd96111b6eb93a24837da600dc633/Documentation/adr/0075-generic-temporal-history-contract.md).

**Status:** accepted as a renderer-neutral validation foundation; no production resolve is integrated.

## Decision

Provide one pure Swift contract for frame continuity and per-sample history eligibility. A frame key identifies the view, target extent, chosen world origin, and explicit camera-cut epoch. A changed view, resize, origin, or cut epoch must use the current frame until a new frame has completed. Owners pass `nil` after a skipped or failed frame, or pass the matching explicit invalidation reason. Only the most recently completed key may be supplied as `previous`.

A surface sample passes sampled geometric eligibility only when the current and previous nonzero instance-generation-primitive identities match, the reprojected point lies inside the previous viewport and within 0.125 pixels per axis of its selected pixel center, and projected previous depth matches the sampled depth within 0.00001 in normalized Metal depth. Newly revealed surfaces without matching prior support, identifier reuse, viewport exits, malformed values, and depth or subpixel mismatches must use current-frame output. Consumers increment the surface generation when an instance identifier is reused or its mesh, LOD, or primitive mapping changes.

## Scope and limits

This contract does not guarantee disocclusion rejection: a thin occluder between sample centers can be missed. A passing sample is not proof of visibility and does not authorize color reuse. The contract does not calculate jitter, motion vectors, previous static/rigid/skinned transforms, material reactivity, or color accumulation. Separately, `HDRTemporalUpscalePass.RigidDraw` accepts a caller-supplied prior deformed-position buffer with matching topology, index stream, count, and stride. The caller owns deformation history and buffer lifetime in that low-level API. [ADR 0267](0267-snapshot-skin-motion.md) covers renderer-owned skinned motion for one opt-in opaque snapshot mesh. The existing street and registered-mesh diagnostics remain separate references. No image error, ghosting, GPU cost, or capability-tier result follows from these CPU eligibility rules.

Integrate this contract only after the generic render graph and resource lifetime paths can provide matching current and completed previous attachments. Add motion for static, rigid, and skinned submissions with the visibility and animation work; then run matched fixed-route comparisons against the native reference on two capability tiers before any opt-in promotion.

## Validation

`TemporalHistoryContractTests` covers initial, matching, view change, resize, origin change, camera cut, skipped and failed frames, newly revealed surfaces, reused identifiers with a new generation, viewport exits, subpixel mismatch, and invalid or mismatched depth. These are CPU contract checks; they do not establish GPU reprojection or visible reconstruction behavior.
