# ADR 0254 — Place contacts in a ring’s local frame

## Decision

For #80 and #76, expose a round rail as a local analytic surface in
`AegisCore`. Each query returns a position, an outward normal and a tangent
in constant work. A caller can keep its arc and section coordinates through
rotation or a world rebase. Transform the contact to the rig’s local frame
before using [two-segment reach](0080-local-two-bone-reach.md).

A tangent line drifts away from the rail as fingers spread. Sampling a
render mesh would instead couple targets to tessellation and LOD. Keep the
surface parameters independent of the drawn mesh. The consuming fixture
owns digit lengths, thumb opposition, contact schedule and joint limits.

## Limits

Use local metre-scale inputs. This target represents a circular centerline
and circular cross section only. It does not certify mesh collision, force
closure or physiological joint limits. The [drive lab](../development/interaction-lab.md#replay-and-inspect)
checks sampled digit geometry against the ideal rail as a separate step.
