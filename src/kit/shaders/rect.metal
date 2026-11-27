#include <metal_stdlib>
using namespace metal;

// One rect. Must match `GpuRect` in draw.zig byte for byte (96 bytes).
struct GpuRect {
    float4 bounds;          // left, top, right, bottom, in points
    float4 fill_color;      // straight (non-premultiplied) red, green, blue, alpha
    float4 border_color;
    float4 corner_radii;    // top-left, top-right, bottom-right, bottom-left (a line: its two ends, x1 y1 x2 y2)
    float border_width;     // (a line: its thickness)
    float edge_softness;    // how far the edge fades out; 0 = crisp
    float shape;            // 0 = rounded rect, 1 = line with round ends, 2 = ribbon, 3 = gradient
    float unused_padding;
    float4 texture_region;  // which part of the texture to show (UV): left, top, right, bottom
};

// Same for every rect in one draw call. Must match `DrawUniforms` in draw.zig.
struct DrawUniforms {
    float2 target_size_in_pixels;
    float pixels_per_point;
    uint first_rect_index;  // where this draw call's rects start in the rect buffer
};

// What the vertex shader hands to the fragment shader.
// [[flat]] = the same value for every pixel of the rect (no blending between corners).
// texture_uv has no [[flat]], so it IS blended: each pixel gets its own spot in the texture.
struct VertexOutput {
    float4 position [[position]];
    float2 texture_uv;
    float2 center_in_pixels         [[flat]];
    float2 half_size_in_pixels      [[flat]];
    float4 corner_radii_in_pixels   [[flat]];
    float4 fill_color               [[flat]];
    float4 border_color             [[flat]];
    float border_width_in_pixels    [[flat]];
    float edge_softness_in_pixels   [[flat]];
    float shape                     [[flat]];
};

// Runs 6 times per rect (two triangles). Places this vertex at one corner of the rect.
// SDL binds uniform buffers first, then storage buffers: uniforms at 0, rects at 1.
vertex VertexOutput rect_vertex(uint vertex_index [[vertex_id]],
                                uint instance_index [[instance_id]],
                                constant DrawUniforms& uniforms [[buffer(0)]],
                                const device GpuRect* rects [[buffer(1)]]) {
    GpuRect rect = rects[uniforms.first_rect_index + instance_index];
    float pixels_per_point = uniforms.pixels_per_point;

    float2 rect_top_left = rect.bounds.xy * pixels_per_point;
    float2 rect_bottom_right = rect.bounds.zw * pixels_per_point;
    float edge_softness_in_pixels = rect.edge_softness * pixels_per_point;

    // Draw a slightly bigger quad than the rect, so a blurred or antialiased
    // edge that spills outside the rect isn't cut off.
    float quad_padding = edge_softness_in_pixels + 1.0;
    float2 quad_top_left = rect_top_left - quad_padding;
    float2 quad_bottom_right = rect_bottom_right + quad_padding;

    // Which corner of the quad this vertex is: (0,0) top-left ... (1,1) bottom-right.
    const float2 quad_corners[6] = { float2(0, 0), float2(1, 0), float2(0, 1),
                                     float2(1, 0), float2(1, 1), float2(0, 1) };
    float2 corner = quad_corners[vertex_index];
    float2 position_in_pixels = mix(quad_top_left, quad_bottom_right, corner);

    // How far across the rect this vertex is (0..1), mapped into the texture region.
    float2 fraction_across_rect = (position_in_pixels - rect_top_left) / max(rect_bottom_right - rect_top_left, 1e-6);

    // Pixels -> clip space, which runs -1..1 on both axes with y pointing up.
    float2 clip_space_position = position_in_pixels / uniforms.target_size_in_pixels * 2.0 - 1.0;
    clip_space_position.y = -clip_space_position.y;

    VertexOutput output;
    output.position = float4(clip_space_position, 0.0, 1.0);
    output.texture_uv = mix(rect.texture_region.xy, rect.texture_region.zw, fraction_across_rect);
    output.center_in_pixels = (rect_top_left + rect_bottom_right) * 0.5;
    output.half_size_in_pixels = (rect_bottom_right - rect_top_left) * 0.5;
    output.corner_radii_in_pixels = rect.corner_radii * pixels_per_point;
    output.fill_color = rect.fill_color;
    output.border_color = rect.border_color;
    output.border_width_in_pixels = rect.border_width * pixels_per_point;
    output.edge_softness_in_pixels = edge_softness_in_pixels;
    output.shape = rect.shape;
    return output;
}

// Distance from a point to the edge of a rounded rect centered at the origin.
// Negative inside, zero on the edge, positive outside.
// y grows downward, so a positive y is the bottom half.
float signed_distance_to_rounded_rect(float2 point, float2 half_size, float4 corner_radii) {
    // Pick the radius of the corner this point is nearest to.
    float radius = point.x > 0.0 ? (point.y > 0.0 ? corner_radii.z : corner_radii.y)
                                 : (point.y > 0.0 ? corner_radii.w : corner_radii.x);
    radius = min(radius, min(half_size.x, half_size.y));

    // A rounded rect is a smaller rect grown outward by the radius.
    float2 offset_from_smaller_rect = abs(point) - half_size + radius;
    float distance_inside = min(max(offset_from_smaller_rect.x, offset_from_smaller_rect.y), 0.0);
    float distance_outside = length(max(offset_from_smaller_rect, 0.0));
    return distance_inside + distance_outside - radius;
}

// Distance from a point to a line from `start` to `end` with round ends, `thickness` wide.
// Negative inside, like the rounded rect's.
float signed_distance_to_line(float2 point, float2 start, float2 end, float thickness) {
    float2 along = end - start;
    // How far along the line the nearest point is: 0 at `start`, 1 at `end`.
    float fraction = saturate(dot(point - start, along) / max(dot(along, along), 1e-6));
    return length(point - (start + along * fraction)) - thickness * 0.5;
}

// A ribbon: a band across the rect from left to right whose top and bottom edges curve
// smoothly (smoothstep) from their heights on the left to their heights on the right.
// `edges` is left top, left bottom, right top, right bottom. Returns the distance from the
// pixel to the band's nearest edge, at right angles to that edge (negative inside), so
// the edge can be blended over exactly one pixel however steep it is.
float signed_distance_to_ribbon(float2 point, float left_x, float width, float4 edges, float min_thickness) {
    float across = saturate((point.x - left_x) / width);
    float eased = across * across * (3.0 - 2.0 * across);
    float top = mix(edges.x, edges.z, eased);
    float bottom = mix(edges.y, edges.w, eased);

    // The edges' slopes (how far they move down per pixel across): the derivative of
    // smoothstep is 6a(1 - a), scaled by how far each edge travels.
    float eased_slope = 6.0 * across * (1.0 - across) / width;
    float top_slope = (edges.z - edges.x) * eased_slope;
    float bottom_slope = (edges.w - edges.y) * eased_slope;

    // Too thin to see (a deletion's tip): widen it around its middle.
    if (bottom - top < min_thickness) {
        float middle = (top + bottom) * 0.5;
        float middle_slope = (top_slope + bottom_slope) * 0.5;
        top = middle - min_thickness * 0.5;
        bottom = middle + min_thickness * 0.5;
        top_slope = middle_slope;
        bottom_slope = middle_slope;
    }

    // Straight up or down to each edge, then shortened to the distance at right angles:
    // on a steep edge the nearest point is mostly sideways, not up or down.
    float above_top = (top - point.y) / sqrt(1.0 + top_slope * top_slope);
    float below_bottom = (point.y - bottom) / sqrt(1.0 + bottom_slope * bottom_slope);
    return max(above_top, below_bottom);
}

// How thick a ribbon is at `x` (before the minimum thickness widens a thin end).
float ribbon_thickness(float x, float left_x, float width, float4 edges) {
    float across = saturate((x - left_x) / width);
    float eased = across * across * (3.0 - 2.0 * across);
    return mix(edges.y, edges.w, eased) - mix(edges.x, edges.z, eased);
}

// How much of a pixel the shape covers (0..1), from the pixel's distance to the edge.
float edge_coverage(float distance_to_edge, float edge_softness) {
    if (edge_softness > 0.0) {
        return 1.0 - smoothstep(-edge_softness, edge_softness, distance_to_edge); // blurry edge
    }
    return saturate(0.5 - distance_to_edge); // crisp edge, smoothed over one pixel
}

// Runs once per pixel of the quad. Decides that pixel's color.
fragment float4 rect_fragment(VertexOutput input [[stage_in]],
                              texture2d<float> texture [[texture(0)]],
                              sampler texture_sampler [[sampler(0)]]) {
    // input.position.xy is this pixel's center in window pixels.
    if (input.shape > 2.5) {
        // A rect fading from its border colour on the left to its fill colour on the right.
        float left_x = input.center_in_pixels.x - input.half_size_in_pixels.x;
        float across = saturate((input.position.x - left_x) / max(2.0 * input.half_size_in_pixels.x, 1.0));
        float4 gradient_color = mix(input.border_color, input.fill_color, across);
        float gradient_alpha = gradient_color.a * edge_coverage(
            signed_distance_to_rounded_rect(input.position.xy - input.center_in_pixels, input.half_size_in_pixels, float4(0.0)), 0.0);
        return float4(gradient_color.rgb * gradient_alpha, gradient_alpha);
    }
    if (input.shape > 1.5) {
        // A ribbon: its four edge heights were passed in the corner radii, its minimum
        // thickness in the border width. The rect's left and right are where it starts and ends.
        float left_x = input.center_in_pixels.x - input.half_size_in_pixels.x;
        float width = 2.0 * input.half_size_in_pixels.x;
        if (input.position.x < left_x || input.position.x > left_x + width) return float4(0.0);
        float distance_to_ribbon = signed_distance_to_ribbon(input.position.xy, left_x, width,
                                                             input.corner_radii_in_pixels, input.border_width_in_pixels);
        // Where the ribbon is as thin as a line it takes the line's colour (its border
        // colour), fading into its fill colour all the way to its widest end, so a line
        // meeting its thin end flows into it.
        float4 edges = input.corner_radii_in_pixels;
        float thickness = ribbon_thickness(input.position.x, left_x, width, edges);
        float min_thickness = input.border_width_in_pixels;
        float widest = max(edges.y - edges.x, edges.w - edges.z);
        float widened = saturate((thickness - min_thickness) / max(widest - min_thickness, 1.0));
        float4 color = mix(input.border_color, input.fill_color, widened);
        float ribbon_alpha = color.a * saturate(0.5 - distance_to_ribbon);
        return float4(color.rgb * ribbon_alpha, ribbon_alpha);
    }
    if (input.shape > 0.5) {
        // A line: its ends were passed in the corner radii, its thickness in the border width.
        float distance_to_line = signed_distance_to_line(input.position.xy, input.corner_radii_in_pixels.xy,
                                                         input.corner_radii_in_pixels.zw, input.border_width_in_pixels);
        float line_alpha = input.fill_color.a * edge_coverage(distance_to_line, input.edge_softness_in_pixels);
        return float4(input.fill_color.rgb * line_alpha, line_alpha);
    }
    float2 offset_from_center = input.position.xy - input.center_in_pixels;
    float distance_to_edge = signed_distance_to_rounded_rect(offset_from_center, input.half_size_in_pixels, input.corner_radii_in_pixels);

    // Plain rects use a 1x1 white texture, so this multiplies by 1 and changes nothing.
    float4 color = input.fill_color * texture.sample(texture_sampler, input.texture_uv);

    if (input.border_width_in_pixels > 0.0) {
        // The border's inner edge is the outer edge moved inward by the border width.
        float inside_border = saturate(0.5 - (distance_to_edge + input.border_width_in_pixels));
        color = mix(input.border_color, color, inside_border);
    }

    float alpha = color.a * edge_coverage(distance_to_edge, input.edge_softness_in_pixels);
    // Premultiplied alpha: the blend state expects the color already multiplied by alpha.
    return float4(color.rgb * alpha, alpha);
}
