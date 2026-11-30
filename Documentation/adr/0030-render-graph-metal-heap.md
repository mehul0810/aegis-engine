# ADR 0030: bounded Metal texture allocation for the render graph

**Status:** accepted as an experimental graph-owned allocation path for the fixed directional shadow target. It does not complete REN-003 or REN-004.

## Context

ADR 0029 added a deterministic pass plan but used a hand-entered byte count and left every Metal allocation in `StreetRenderer`. Before adding output targets, the graph needs a bounded texture contract that can validate size and usage before asking the device to allocate memory.

## Decision

`RenderGraphTextureDescriptor` supports private, tracked, single-sample 2D textures with one mip level and an allowlist of color and depth formats. Width and height are individually capped at 16,384, format-specific logical byte counts use checked multiplication, and the compiled graph includes owned texture bytes in its budget.

At allocation time, the graph converts the specification to an `MTLTextureDescriptor`, asks the selected `MTLDevice` for heap size and alignment, aligns each running heap offset with checked arithmetic, and verifies the total together with declared non-texture allocations against the graph's 2 MiB allocation budget before creating the heap. The street graph sets this to twice the shadow texture's 1 MiB logical size so device-specific heap alignment and allocation rounding fit inside an explicit bound. It creates a tracked automatic heap and retains both heap and textures for the renderer lifetime. It does not mark resources aliasable. The allocator then checks the created texture metadata and the heap's reported size, used size and current allocation against the same combined budget.

The street graph now owns its 512×512 depth32Float directional shadow texture. `StreetRenderer` checks external camera color/depth format, selected mip dimensions, sample count, usage, resolve state, additional color attachments, stencil state, and selected array/cube slices or 3D depth planes before resolving the camera or encoding. Matching nonzero mip levels and valid subresources remain available to ordinary scene rendering. Layered rendering is rejected because the renderer's pipelines do not select render-target array indices. The motion diagnostic retains its stricter full-size 2D target requirements. The caller still owns the camera attachments. The shadow pass encoder and scene pass encoder remain manually constructed and ordered.

This version does not model buffer resources, color/depth output allocation, motion targets, multisampling, arrays, mip chains, dynamic resizing, resource pooling, aliasing, device memory-pressure policy, or total renderer memory. The logical format size is a preflight value; device heap size/alignment and reported allocation are also checked. The 16,384 dimension cap is a local texture safety limit, not a world-size limit.

## Validation

`RenderGraphPlanTests` covers supported format byte counts, dimension/usage rejection, budget rejection before allocation, running-offset heap alignment, mixed texture/non-texture budget accounting, and the street graph's shadow descriptor. Device-independent subresource checks cover cube/cube-array slices, 3D depth-plane bounds at nonzero mips, and layered-render rejection. The initial command-runner pass had no Metal device, so its Metal allocation and image checks were skipped at that time.

**Validation update, 2026-11-30:** On an Apple M1 Max, the graph test now allocates the actual 512×512 depth target and checks the reported heap against the 2 MiB bound. The complete Swift suite passed 78 tests (one opt-in non-foreground AppKit probe skipped), and `swift build -c release` succeeded. `aegis-benchmark --shadow-check` passed its synthetic receiver, contact, moving-caster, vehicle-tire, room-doorway, queued-frame, and readback controls. This is offscreen engineering evidence, not production-art or presentation proof.

The native `aegis-demo --window-smoke --shadow-lab` path allocated the graph target, submitted and completed 307 GPU command buffers, but the window was reported as not visible and all presentation timestamps were zero. Its presentation smoke therefore timed out; visible native-window presentation remains unverified in this session.

## Follow-up

The graph-owned scene target generation is now recorded in [ADR 0033](0033-graph-owned-scene-target-generations.md). Capture a generic scene in a visible native window and measure sustained presentation, unified memory, live resize hitches, and thermal behavior on the reference route. Do not add pooling or aliasing until failure cleanup, overlap, queue ordering, aggregate residency, and memory-pressure behavior have deterministic coverage.
