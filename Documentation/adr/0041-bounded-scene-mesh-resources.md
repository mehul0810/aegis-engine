# ADR 0041 — Register mesh resources by handle

An explicit snapshot can place an uploaded mesh by a caller-assigned UInt16 handle in an immutable
resource table. Renderer initialization uploads the table once using the existing material and geometry
path. Default street rendering still draws the legacy decoration; a snapshot selects table resources
explicitly. Unknown handles fail before any pass is encoded. Batch placement draws by handle in table
order, with the legacy decoration first when selected.

The table accepts up to eight entries and 8 MiB of estimated logical data. Its estimate includes vertex,
index and tangent data, up to twice source texture bytes for mip storage and small fallback textures.
Pipeline state, driver overhead and a legacy decoration are outside the estimate. Per-frame placements
share the existing cap of 32. Handles are interpreted within the renderer's configured table and do not
identify a resource globally or create a streaming contract.

Tests check duplicates, aggregate limits, distinct handles and materials, and failure on an unregistered
handle. Dynamic registrations, global material deduplication, residency and a native authored scene are
separate gates.
