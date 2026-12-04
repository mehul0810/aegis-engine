# ADR 0022: Bounded multi-material static mesh

**Status:** Accepted as a bootstrap extension; not a production asset system.

**Context:** The V1–V4 static mesh pack can describe only one material for its shared index buffer. That prevents even a synthetic vehicle or building mesh from assigning separate surfaces without duplicating geometry or extending the single-material shader with content-specific rules. A full glTF compiler, global material registry and streaming lifecycle would be a much larger change and do not yet have an engine-owned production consumer.

**Decision:** Add pack V5 with one bounded material table and ordered contiguous submesh index ranges. `SceneMesh.MaterialHandle` identifies a material within that mesh. V5 accepts at most 16 materials and 64 submeshes under the existing vertex, index, texture, and 768 KiB pack caps. Each material reuses the validated V2–V4 map formats and shader variants. V1–V4 retain their serialized formats and their existing source-compatible initializer maps each mesh to one material and one submesh.

The renderer uploads the shared vertex/index buffers once and draws each ordered range with its selected material resources. The native host accepts the same immutable `SceneMesh` value; it adds no asset discovery or mandatory UI flow. The offline preflight reports nested V5 map dimensions/payloads and validates the final pack with the runtime decoder.

**Validation:** `SceneMeshMaterialTests` cover handle reuse, table/reference/partition bounds and tangent requirements. `StaticMeshPackTests` cover valid V5 data and invalid IDs/ranges. `StreetMultiMaterialTests` uses a synthetic two-submesh fixture on Metal, checks distinct red and blue output pixels, and requires byte-identical host/direct-renderer readbacks for the same scene. `Scripts/test-static-mesh-preflight.py` checks that nested maps are accounted for before runtime acceptance. Legacy material rendering remains represented by the existing single-material regression suite.

**Consequences and limits:** Handles are mesh-local; there is no deduplicated material registry shared across meshes. The path is opaque static geometry only and does not add transparency, occlusion maps, texture streaming, glTF ingest, authoring tools or production assets. Tangents are a shared vertex stream, so if any V5 material uses a normal map all vertices use the validated tangent row. A public synthetic pass is not evidence of photorealism, a production vehicle/building or a representative 4K frame rate.
