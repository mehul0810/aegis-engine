# ADR 0029 — Import linear metallic–roughness textures

V5 and the native shader already agree with glTF on green for roughness and blue for metalness. Extend the offline JSON glTF and GLB compiler to emit the existing V5 linear map field. Preserve scalar factors and use the existing Metal texture and mip path.

Use embedded, single-image, 8-bit truecolor PNG with opaque decoded pixels for linear data. Retag RGB samples before drawing into the matching linear space so a display transfer function does not change material parameters. Reject a shared image used as both color and linear data, unsupported UV and sampler settings, and mismatched MIME types. Materials using the mapped shader must request its trilinear minification and clamp-to-edge sampling. The shared decoded image budget stays at 384 KiB, and V5 repeated Base64 payloads are charged before encoding.

The compiler tests verify exact channel bytes, container parity and invalid inputs. The release CLI checks the packed linear bytes. The offscreen XCTest changes roughness and metalness separately on the same geometry and checks the neighboring material for parity. This does not cover authored texture quality, normal map import, texture streaming or interactive performance.
