# ADR 0069 — Bounded legacy JSON pack decoding

## Problem

`StaticMeshPack` and the bundled `StreetPack` capped source bytes and checked decoded collection counts, but their synthesized `Decodable` models built typed arrays before those count checks. Neither path checked structural depth before calling `JSONDecoder`. A small file cap limited the input size, but it did not make the intended collection limits effective during typed decoding.

## Decision

Add one allocation-free JSON shape scan for depth and token limits. It checks Unicode scalars before Foundation decoding, handling UTF-8, UTF-16 and UTF-32 structural bytes while retaining the existing glTF compiler policy of depth 16 and 100,000 scanner tokens. Foundation remains responsible for accepting the source encoding. Static mesh JSON uses the same 100,000-token budget. The street fixture's 32 KiB byte limit already keeps its possible token count below that threshold. Add an internal bounded-array decoder that rejects a known excessive count before decoding elements and checks the limit before each element when the decoder does not expose a count.

Use bounded array types for legacy mesh vertex rows, vertices, indices, color vectors, materials and submeshes. Use the same decoder for the lab-only street bounds, points, buildings and interiors. Keep the existing JSON versions, per-file byte caps and geometry checks. Collection limit errors keep their existing public categories (`invalidMesh` or `invalidGeometry`); malformed structural shape remains `malformed`.

## Alternatives considered

- Keep checking counts after synthesized decoding. This leaves the typed model work outside the documented collection budgets.
- Replace legacy JSON immediately with the binary pack. That would break existing inputs and still would not protect the bundled street fixture.
- Use a general schema validator or parser dependency. No additional parser is justified for these two bounded internal formats.

## Consequences

- Invalid legacy arrays and excessive nesting are rejected before typed collection elements are decoded. Valid documents within the existing limits keep their serialized formats.
- The scanner adds a linear pass over input bytes. It does not allocate a parsed representation.
- Foundation may still retain bounded parser state proportional to the source bytes. The byte caps, depth cap and collection caps do not establish a physical-memory ceiling, parser timing guarantee, or measured denial-of-service resistance.
- The street limits remain specific to a bundled lab fixture. They do not constrain a consuming game's world extent or general asset APIs.

## Validation

Security tests cover over-limit vertex rows, row widths, indices, materials, submeshes, street buildings/interiors/points, and nested unknown fields within the existing source-byte caps. Existing valid JSON fixtures and the glTF compiler suite exercise compatibility with the shared scanner.
