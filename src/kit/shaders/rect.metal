#include <metal_stdlib>
using namespace metal;

// Must match `Instance` in draw.zig byte for byte (6 x float4 = 96 bytes).
struct Rect {
    float4 bounds;        // x0, y0, x1, y1 in points
    float4 color;         // fill, straight (non-premultiplied) RGBA
    float4 border_color;
    float4 radii;         // corner radius: top-left, top-right, bottom-right, bottom-left
    float4 style;         // x = border width, y = softness (blur), zw unused
    float4 uv;            // which part of the texture to show: u0, v0, u1, v1 (0..1)
};

// Must match `Uniforms` in draw.zig.
struct Uniforms {
    float2 size;          // target size in pixels
    float scale;          // pixels per point
    uint first;           // index of this batch's first rect in the buffer
};

// [[flat]] = don't blend between corners: every pixel of a rect gets the same value.
// uv has no [[flat]], so it IS blended: each pixel gets its own spot in the texture.
struct VSOut {
    float4 position     [[position]];
    float2 uv;
    float2 center       [[flat]]; // in pixels
    float2 half_size    [[flat]];
    float4 radii        [[flat]];
    float4 color        [[flat]];
    float4 border_color [[flat]];
    float2 style        [[flat]]; // border width, softness, in pixels
};

// Uniform buffers come first, then storage buffers: uniforms at 0, rects at 1.
vertex VSOut vs_main(uint vid [[vertex_id]],
                     uint iid [[instance_id]],
                     constant Uniforms& u [[buffer(0)]],
                     const device Rect* rects [[buffer(1)]]) {
    Rect r = rects[u.first + iid];

    // Points -> pixels.
    float2 p0 = r.bounds.xy * u.scale;
    float2 p1 = r.bounds.zw * u.scale;
    float softness = r.style.y * u.scale;

    // Grow the quad so blur and antialiasing outside the edge aren't cut off.
    float pad = softness + 1.0;
    float2 q0 = p0 - pad;
    float2 q1 = p1 + pad;

    // Six vertices = two triangles = one quad. Pick this vertex's corner.
    const float2 corners[6] = { float2(0, 0), float2(1, 0), float2(0, 1),
                                float2(1, 0), float2(1, 1), float2(0, 1) };
    float2 pixel = mix(q0, q1, corners[vid]);

    // Where this corner sits across the rect (0..1), mapped into the texture area.
    float2 t = (pixel - p0) / max(p1 - p0, 1e-6);

    // Pixels -> clip space (-1..1, y up).
    float2 ndc = pixel / u.size * 2.0 - 1.0;
    ndc.y = -ndc.y;

    VSOut o;
    o.position = float4(ndc, 0.0, 1.0);
    o.uv = mix(r.uv.xy, r.uv.zw, t);
    o.center = (p0 + p1) * 0.5;
    o.half_size = (p1 - p0) * 0.5;
    o.radii = r.radii * u.scale;
    o.color = r.color;
    o.border_color = r.border_color;
    o.style = r.style.xy * u.scale;
    return o;
}

// Signed distance from point p to a rounded box centered at the origin.
// Negative inside, zero on the edge, positive outside.
// p.y grows downward, so p.y > 0 is the bottom half.
float sd_rounded_box(float2 p, float2 half_size, float4 radii) {
    float r = p.x > 0.0 ? (p.y > 0.0 ? radii.z : radii.y)
                        : (p.y > 0.0 ? radii.w : radii.x);
    r = min(r, min(half_size.x, half_size.y));
    float2 q = abs(p) - half_size + r;
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

// How much of this pixel is covered by the shape, from its distance to the edge.
float coverage(float d, float softness) {
    if (softness > 0.0) return 1.0 - smoothstep(-softness, softness, d); // blurry edge
    return saturate(0.5 - d); // crisp edge, antialiased over one pixel
}

fragment float4 fs_main(VSOut in [[stage_in]],
                        texture2d<float> tex [[texture(0)]],
                        sampler smp [[sampler(0)]]) {
    // in.position.xy is this pixel's center in window pixels.
    float2 p = in.position.xy - in.center;
    float d = sd_rounded_box(p, in.half_size, in.radii);

    float border = in.style.x;
    float softness = in.style.y;

    // Read the texture at this pixel's uv. Plain rects use a 1x1 white texture,
    // so for them this multiplies by 1 and changes nothing.
    float4 color = in.color * tex.sample(smp, in.uv);
    if (border > 0.0) {
        // Distance to the border's inner edge is just d shifted inward by the width.
        float inner = saturate(0.5 - (d + border));
        color = mix(in.border_color, color, inner);
    }

    float alpha = color.a * coverage(d, softness);
    // Premultiplied alpha output: the blend state is (ONE, ONE_MINUS_SRC_ALPHA).
    return float4(color.rgb * alpha, alpha);
}
