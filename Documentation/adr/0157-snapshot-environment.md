# ADR 0157: Carry bounded lights and weather in generic scene snapshots

## Context

The CPU light reference, environment transitions and generic opaque renderer had separate inputs. A game needs point and spot lighting and consistent outdoor or sheltered views without installing game rules in Core.

## Decision

The new [snapshot initializer](../../Sources/Core/RenderSceneSnapshot.swift) takes an optional set of up to 256 emitters and a map of atmosphere values keyed by view ID. Each view selects at most 32 matching lights in ID order. Selection rejects excess matches and centers outside the view's local coordinate budget. It converts positions relative to each view origin before converting them to floats. The logical snapshot budget charges every retained key, light copy and atmosphere value. Unknown views fail construction.

The [generic renderer](../../Sources/Render/SceneSnapshotEnvironment.swift) intersects each selection with the submitted layer mask once per view. Metal receives two header vectors and four vectors per light in fragment slot 2, at most 2,080 bytes. A range below one micrometre or a cone cosine interval below 0.000001 fails before acquiring a transform slot. Bounded direct lighting uses squared range fade, softened inverse-square attenuation and a smooth spot cone. Each selected emitter can add work per fragment. There is no clustered culling or local shadow map.

The [atmosphere profile](0156-scene-atmosphere-reference.md) controls Beer–Lambert distance haze and the wet response of upward-facing surfaces. Wetness darkens the diffuse base and reduces roughness on metallic–roughness materials. An omitted atmosphere preserves the old distance fog. An explicit neutral value removes haze and wetness. This is a homogeneous per-view treatment. Games choose exposure and must manage transitions through partially sheltered spaces.

Snapshot shader ABI 4 changes the generic fragment bindings. The default remains source compilation. The optional loader checks the manifest, functions and digest before using the compiled library. Earlier artifacts fall back to source. The street renderer keeps its existing bindings.

## Verification and limits

[Core tests](../../Tests/Unit/SceneLocalLightTests.swift) cover selection and budget boundaries. [Metal tests](../../Tests/Rendering/SceneEnvironmentTests.swift) check light, range, masks, view origins and haze against pixel readback. The [offscreen benchmark](../../Benchmarks/GPU/SceneEnvironmentReference.swift) separates wet-only controls from haze and checks retirement on the [shared ledger](0154-generic-host-working-set.md). The [native sample](../../Samples/NativeWindow/SnapshotLabScene.swift) uses a [heightfield](0155-heightfield-tiles.md) and a 16-second weather cycle. Qualification still needs an independently pinned game workload, visual review, sustained measurements and failure recovery on the declared hardware and OS.
