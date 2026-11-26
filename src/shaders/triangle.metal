#include <metal_stdlib>
using namespace metal;

// SDL_GPU binds vertex-stage uniform slot 0 to [[buffer(0)]].
struct Uniforms {
    float4 params; // x = time (seconds), y = aspect (w/h)
};

struct VSOut {
    float4 position [[position]];
    float3 color;
};

// No vertex buffer yet: positions and colors are generated from the vertex index.
vertex VSOut vs_main(uint vid [[vertex_id]], constant Uniforms& u [[buffer(0)]]) {
    const float2 pos[3] = { float2(0.0, 0.6), float2(-0.52, -0.3), float2(0.52, -0.3) };
    const float3 col[3] = { float3(1.0, 0.32, 0.42), float3(0.30, 0.95, 0.55), float3(0.30, 0.52, 1.0) };

    float t = u.params.x;
    float c = cos(t), s = sin(t);
    float2 p = float2x2(c, s, -s, c) * pos[vid];
    p.x /= u.params.y; // keep the triangle undistorted when the window isn't square

    VSOut o;
    o.position = float4(p, 0.0, 1.0);
    o.color = col[vid];
    return o;
}

fragment float4 fs_main(VSOut in [[stage_in]]) {
    return float4(in.color, 1.0);
}
