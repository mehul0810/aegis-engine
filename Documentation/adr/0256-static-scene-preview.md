# ADR 0256 — Preview validated scenes through the snapshot renderer

## Decision

For #15 use the existing scene CLI as a client of AegisMetal.
Only [preview-v1](../development/scene-document.md#inspect-an-authored-view-as-a-png)
asks for a device. The executable gains a link and a SwiftPM resource
bundle. The engine library dependency graph stays unchanged.

Pass the successfully validated document and catalog to the preview
within the same invocation. A separate process that reopened mesh paths
could consume different bytes. A second manifest resolver would also
need to reproduce the descriptor-based containment and catalog limits.

Encode one selected view at the requested size. Wait for the submitted
frame before reading the shared buffer. Keep this wait in the offline
tool. Use the native image encoder and stdout so the CLI never chooses
an output path. Compare decoded sRGB data with the existing checkpoint
reader. A synchronous command can still encounter a driver stall.
An unattended caller should apply its own process deadline.

## Acceptance

On the reference Mac require the 320 × 180 composed fixture to match the
public snapshot consumer's decoded RGBA digest. Require a 3840 × 2160
export of the same three triangles within 10 seconds and 512 MiB peak
RSS. Reject invalid selections, budgets and unresolved assets without
image bytes. Require distinct camera and edit pixels and identical
recovery pixels. These are offline authoring checks only.
