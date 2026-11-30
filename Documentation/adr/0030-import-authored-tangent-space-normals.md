# ADR 0030 — Import normal maps with authored tangents

The offline static glTF and GLB compiler now accepts one normal texture per material. It reuses the V5 linear RGBA field and the Metal tangent frame. Both use the glTF convention of multiplying the cross product of normal and tangent by the authored tangent sign.

Normal mapped primitives must supply float VEC4 tangents and UV set 0. V5 validates unit length, perpendicularity, signs and per-triangle handedness. For a mixed mesh, an unmapped primitive can omit its tangent. The compiler fills that primitive's shared V5 vertex rows with orthogonal tangents that the material does not sample. Generating a tangent basis for mapped geometry and non-unit normal map scale are outside this subset.

The normal image shares the linear image rules and budgets from ADR 0029. It must be an embedded truecolor 8-bit PNG with opaque decoded pixels and nonnegative tangent-space Z. The compiler reuses the shader's clamp-to-edge trilinear sampler requirements. Existing files with no normal maps keep their eight-component vertex layout.

The compiler regressions cover JSON/GLB byte parity, exact linear pixels, authored and unused tangent fields, and rejected inputs. The Metal regression checks that flipping the tangent sign agrees with inverting the green channel and isolates the effect to the assigned material.
