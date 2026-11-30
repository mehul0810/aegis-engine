# ADR 0027: Bounded static GLB import

## Status

Accepted. Implemented as a container adapter for the existing static glTF subset.

## Context

The offline importer supported a narrow static glTF JSON file with an embedded Base64 buffer. That worked for a synthetic compile-to-render check but did not accept a common single-file export form. A whole GLB parser or broader glTF support would exceed the current runtime pack and fixture coverage.

## Decision

Add `GLTFStaticMeshCompiler.compileGLB(_:)` and a separate `--compile-static-glb` command. Accept a GLB 2.0 file containing one JSON chunk and one BIN chunk, then feed the extracted JSON and declared binary buffer through the same static subset validation and V5 encoder as JSON glTF. Keep the 2 MiB input and 1 MiB declared buffer bounds. Validate the header's magic, version and exact total length; JSON-first chunk order; chunk type, alignment and bounds; and at most three zero bytes of BIN padding. Reject external URIs, unknown/additional chunks, transforms, texture features, unsupported scene data and all other unsupported glTF features.

The JSON glTF command, output pack, and V1–V5 runtime decoder remain unchanged.

## Alternatives considered

- Keep accepting JSON-only: no importer change, but AI/Blender workflows must convert a standard single-file export first.
- Add unrestricted GLB/glTF coverage: much larger parser and runtime data-model change, without representative fixture or consumer evidence.
- Adopt a parser dependency: new dependency and support surface for this deliberately narrow static path.

## Consequences

- Original static meshes can reach the existing V5 compile-to-render path from JSON glTF or a simple binary GLB export.
- Binary and JSON inputs produce byte-identical V5 output for equivalent fixtures.
- This is not full glTF conformance or a production asset compiler. External buffers, textures, transforms, scenes, skins, animation, morph targets, extensions and material maps remain unsupported.
- The compiler remains bounded by the format and engine-pack safety limits.

## Validation

Synthetic Swift and CLI fixtures cover equivalent JSON/GLB output, deterministic V5 encoding, chunk/header rejection, GLB padding, malformed input, size limits, external-resource rejection, no-overwrite behavior, and existing Metal rendering of the compiled multi-material mesh.

## Specification basis

GLB header and chunk checks follow the [Khronos glTF 2.0 specification](https://registry.khronos.org/glTF/specs/2.0/glTF-2.0.html): JSON precedes BIN, chunks are four-byte aligned, and the BIN chunk can exceed the declared buffer length by at most three padding bytes.

## Revisit when

A real cleared production asset requires additional glTF features. Extend one feature at a time with a representative consumer fixture, explicit conversion semantics, input budgets, decoder tests, and compile-to-runtime validation.
