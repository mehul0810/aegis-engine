#include <metal_stdlib>
using namespace metal;

struct ContactUniforms {
    float4 projection; // X/Y projection scales, near and far planes
    float2 limits; // Radius and maximum view distance
};

vertex float4 contactOcclusionVertex(uint id [[vertex_id]]) {
    return float4(id == 1 ? 3.0 : -1.0, id == 2 ? 3.0 : -1.0, 0.0, 1.0);
}

float contactViewDepth(float depth, float4 projection) {
    return (projection.z * projection.w) /
        (projection.z + (1.0 - depth) * (projection.w - projection.z));
}

float3 contactViewPoint(int2 pixel, float viewDepth, float2 size, float2 scale) {
    float2 ndc = (float2(pixel) + 0.5) / size * float2(2.0, -2.0) + float2(-1.0, 1.0);
    return float3(ndc * viewDepth / scale, -viewDepth);
}

float contactAdjacentDepth(depth2d<float, access::read> depth, int2 pixel, int2 size,
                           float center, constant ContactUniforms &u) {
    if (any(pixel < 0) || any(pixel >= size)) return center;
    float sample = depth.read(uint2(pixel));
    if (sample >= 1.0) return center;
    return contactViewDepth(sample, u.projection);
}

fragment half2 contactOcclusionFragment(float4 position [[position]],
                                        depth2d<float, access::read> depth [[texture(0)]],
                                        constant ContactUniforms &u [[buffer(0)]]) {
    int2 pixel = int2(position.xy);
    int2 size = int2(depth.get_width(), depth.get_height());
    float raw = depth.read(uint2(pixel));
    if (!(raw >= 0.0 && raw < 1.0)) return half2(1.0, 0.0);
    float z = contactViewDepth(raw, u.projection);
    if (z >= u.limits.y) return half2(1.0, 0.0);
    float2 scale = u.projection.xy;
    float radius = u.limits.x;
    float2 spread = min(72.0, 0.5 * float2(size) * scale * radius / z);
    if (min(spread.x, spread.y) < 1.35) return half2(1.0, half(z));

    int2 left = pixel - int2(1, 0), right = pixel + int2(1, 0);
    int2 up = pixel - int2(0, 1), down = pixel + int2(0, 1);
    float zl = contactAdjacentDepth(depth, left, size, z, u);
    float zr = contactAdjacentDepth(depth, right, size, z, u);
    float zu = contactAdjacentDepth(depth, up, size, z, u);
    float zd = contactAdjacentDepth(depth, down, size, z, u);
    float3 center = contactViewPoint(pixel, z, float2(size), scale);
    float3 dx = abs(zl - z) < abs(zr - z)
        ? center - contactViewPoint(left, abs(zl - z) < radius ? zl : z, float2(size), scale)
        : contactViewPoint(right, abs(zr - z) < radius ? zr : z, float2(size), scale) - center;
    float3 dy = abs(zu - z) < abs(zd - z)
        ? center - contactViewPoint(up, abs(zu - z) < radius ? zu : z, float2(size), scale)
        : contactViewPoint(down, abs(zd - z) < radius ? zd : z, float2(size), scale) - center;
    float3 normal = cross(dx, dy);
    float area = dot(normal, normal);
    if (area < 1e-18) return half2(1.0, half(z));
    normal *= rsqrt(area);
    if (dot(normal, -center) < 0.0) normal = -normal;

    constexpr float2 directions[8] = {
        {1,0}, {.7071,.7071}, {0,1}, {-.7071,.7071},
        {-1,0}, {-.7071,-.7071}, {0,-1}, {.7071,-.7071}
    };
    constexpr float fractions[2] = {0.36, 0.78};
    float sum = 0.0;
    for (float2 direction : directions) {
        float horizon = 0.0;
        for (float fraction : fractions) {
            int2 neighbor = pixel + int2(round(direction * spread * fraction));
            if (all(neighbor == pixel) || any(neighbor < 0) || any(neighbor >= size)) continue;
            float sample = depth.read(uint2(neighbor));
            if (!(sample >= 0.0 && sample < 1.0)) continue;
            float nz = contactViewDepth(sample, u.projection);
            if (abs(nz - z) >= radius) continue;
            float3 delta = contactViewPoint(neighbor, nz, float2(size), scale) - center;
            float distance = length(delta);
            if (distance < 0.012 || distance >= radius) continue;
            float elevation = dot(normal, delta) / distance;
            float obscurance = smoothstep(0.10, 0.75, elevation) *
                (1.0 - smoothstep(0.12 * radius, radius, distance));
            horizon = max(horizon, obscurance);
        }
        sum += horizon;
    }
    float fade = 1.0 - smoothstep(u.limits.y * 0.75, u.limits.y, z);
    return half2(half(1.0 - 0.87 * fade * sum / 8.0), half(z));
}
