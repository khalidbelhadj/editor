//! Batched 2D renderer. Each frame: begin(), push rects and images, flush().
//! Rects that share a texture go out together in one draw call.

const std = @import("std");
const c = @import("c");
const platform = @import("platform.zig");
const sdlFail = platform.sdlFail;

const shader_src = @embedFile("shaders/rect.metal");

/// Straight (non-premultiplied) RGBA, 0..1.
pub const Color = [4]f32;

/// A rectangle in points.
pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn offset(self: Rect, dx: f32, dy: f32) Rect {
        return .{ .x = self.x + dx, .y = self.y + dy, .w = self.w, .h = self.h };
    }
};

pub const RectStyle = struct {
    color: Color,
    /// Corner radii: top-left, top-right, bottom-right, bottom-left.
    radii: [4]f32 = .{ 0, 0, 0, 0 },
    border_width: f32 = 0,
    border_color: Color = .{ 0, 0, 0, 0 },
    /// Blurs the edge over this many points. 0 = crisp.
    softness: f32 = 0,
};

pub fn radius(r: f32) [4]f32 {
    return .{ r, r, r, r };
}

/// A picture that lives on the GPU. Make one with `loadImage`.
pub const Image = struct {
    texture: *c.SDL_GPUTexture,
    width: u32,
    height: u32,
};

/// One rect as the GPU sees it. Must match `struct Rect` in rect.metal.
pub const Instance = extern struct {
    bounds: [4]f32,
    color: [4]f32,
    border_color: [4]f32,
    radii: [4]f32,
    style: [4]f32,
    uv: [4]f32,
};

/// Must match `struct Uniforms` in rect.metal.
const Uniforms = extern struct {
    size: [2]f32,
    scale: f32,
    first: u32,
};

comptime {
    std.debug.assert(@sizeOf(Instance) == 96);
    std.debug.assert(@sizeOf(Uniforms) == 16);
}

/// A run of consecutive rects that all use the same texture: one draw call.
const Batch = struct {
    texture: *c.SDL_GPUTexture,
    first: u32,
    count: u32,
};

pub const Renderer = struct {
    device: *c.SDL_GPUDevice,
    pipeline: *c.SDL_GPUGraphicsPipeline,
    /// GPU-only memory the vertex shader reads rects from.
    buffer: *c.SDL_GPUBuffer,
    /// CPU-visible staging memory. We write rects here, then copy into `buffer`.
    transfer: *c.SDL_GPUTransferBuffer,
    /// How textures are read: smooth (linear) filtering, edges clamped.
    sampler: *c.SDL_GPUSampler,
    /// A 1x1 white texture. Plain rects "sample" it, which leaves their color unchanged.
    white: *c.SDL_GPUTexture,
    /// Points into `transfer` while mapped (between begin and flush).
    instances: []Instance = &.{},
    count: u32 = 0,
    batches: [max_batches]Batch = undefined,
    batch_count: u32 = 0,

    /// Max rects per frame. Extra rects are ignored.
    pub const capacity: u32 = 4096;
    /// Max texture switches per frame.
    const max_batches = 256;

    pub fn init(device: *c.SDL_GPUDevice, target_format: c.SDL_GPUTextureFormat) !Renderer {
        const vs = try createShader(device, "vs_main", c.SDL_GPU_SHADERSTAGE_VERTEX, 0, 1, 1);
        defer c.SDL_ReleaseGPUShader(device, vs);
        const fs = try createShader(device, "fs_main", c.SDL_GPU_SHADERSTAGE_FRAGMENT, 1, 0, 0);
        defer c.SDL_ReleaseGPUShader(device, fs);

        // Premultiplied alpha blending: out = src + dst * (1 - src.a).
        var color_target = std.mem.zeroes(c.SDL_GPUColorTargetDescription);
        color_target.format = target_format;
        color_target.blend_state = .{
            .src_color_blendfactor = c.SDL_GPU_BLENDFACTOR_ONE,
            .dst_color_blendfactor = c.SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
            .color_blend_op = c.SDL_GPU_BLENDOP_ADD,
            .src_alpha_blendfactor = c.SDL_GPU_BLENDFACTOR_ONE,
            .dst_alpha_blendfactor = c.SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
            .alpha_blend_op = c.SDL_GPU_BLENDOP_ADD,
            .color_write_mask = 0,
            .enable_blend = true,
            .enable_color_write_mask = false,
            .padding1 = 0,
            .padding2 = 0,
        };

        var info = std.mem.zeroes(c.SDL_GPUGraphicsPipelineCreateInfo);
        info.vertex_shader = vs;
        info.fragment_shader = fs;
        info.primitive_type = c.SDL_GPU_PRIMITIVETYPE_TRIANGLELIST;
        info.target_info.color_target_descriptions = &color_target;
        info.target_info.num_color_targets = 1;
        const pipeline = c.SDL_CreateGPUGraphicsPipeline(device, &info) orelse
            return sdlFail("SDL_CreateGPUGraphicsPipeline");
        errdefer c.SDL_ReleaseGPUGraphicsPipeline(device, pipeline);

        const size = capacity * @sizeOf(Instance);
        const buffer = c.SDL_CreateGPUBuffer(device, &.{
            .usage = c.SDL_GPU_BUFFERUSAGE_GRAPHICS_STORAGE_READ,
            .size = size,
            .props = 0,
        }) orelse return sdlFail("SDL_CreateGPUBuffer");
        errdefer c.SDL_ReleaseGPUBuffer(device, buffer);

        const transfer = c.SDL_CreateGPUTransferBuffer(device, &.{
            .usage = c.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD,
            .size = size,
            .props = 0,
        }) orelse return sdlFail("SDL_CreateGPUTransferBuffer");
        errdefer c.SDL_ReleaseGPUTransferBuffer(device, transfer);

        var sampler_info = std.mem.zeroes(c.SDL_GPUSamplerCreateInfo);
        sampler_info.min_filter = c.SDL_GPU_FILTER_LINEAR;
        sampler_info.mag_filter = c.SDL_GPU_FILTER_LINEAR;
        sampler_info.mipmap_mode = c.SDL_GPU_SAMPLERMIPMAPMODE_NEAREST;
        sampler_info.address_mode_u = c.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE;
        sampler_info.address_mode_v = c.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE;
        sampler_info.address_mode_w = c.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE;
        const sampler = c.SDL_CreateGPUSampler(device, &sampler_info) orelse return sdlFail("SDL_CreateGPUSampler");
        errdefer c.SDL_ReleaseGPUSampler(device, sampler);

        const white_pixel = [4]u8{ 255, 255, 255, 255 };
        const white = try createTexture(device, 1, 1, &white_pixel, 4);

        return .{
            .device = device,
            .pipeline = pipeline,
            .buffer = buffer,
            .transfer = transfer,
            .sampler = sampler,
            .white = white,
        };
    }

    pub fn deinit(self: *Renderer) void {
        c.SDL_ReleaseGPUTexture(self.device, self.white);
        c.SDL_ReleaseGPUSampler(self.device, self.sampler);
        c.SDL_ReleaseGPUTransferBuffer(self.device, self.transfer);
        c.SDL_ReleaseGPUBuffer(self.device, self.buffer);
        c.SDL_ReleaseGPUGraphicsPipeline(self.device, self.pipeline);
    }

    /// Loads a PNG file and uploads it to the GPU.
    pub fn loadImage(self: *Renderer, path: [*:0]const u8) !Image {
        const loaded = c.SDL_LoadPNG(path) orelse return sdlFail("SDL_LoadPNG");
        defer c.SDL_DestroySurface(loaded);

        // Whatever layout the PNG uses, convert to 4 bytes per pixel: R, G, B, A.
        const rgba = c.SDL_ConvertSurface(loaded, c.SDL_PIXELFORMAT_RGBA32) orelse return sdlFail("SDL_ConvertSurface");
        defer c.SDL_DestroySurface(rgba);

        const width: u32 = @intCast(rgba.*.w);
        const height: u32 = @intCast(rgba.*.h);
        const pixels: [*]const u8 = @ptrCast(rgba.*.pixels.?);
        const texture = try createTexture(self.device, width, height, pixels, @intCast(rgba.*.pitch));
        return .{ .texture = texture, .width = width, .height = height };
    }

    pub fn freeImage(self: *Renderer, image_: Image) void {
        c.SDL_ReleaseGPUTexture(self.device, image_.texture);
    }

    /// Start a frame: map the staging buffer so rects are written straight into it.
    pub fn begin(self: *Renderer) !void {
        // cycle = true: if the GPU is still reading last frame's copy, SDL hands us
        // a fresh one instead of making us wait or overwriting data in flight.
        const ptr = c.SDL_MapGPUTransferBuffer(self.device, self.transfer, true) orelse
            return sdlFail("SDL_MapGPUTransferBuffer");
        const many: [*]Instance = @ptrCast(@alignCast(ptr));
        self.instances = many[0..capacity];
        self.count = 0;
        self.batch_count = 0;
    }

    pub fn rect(self: *Renderer, r: Rect, style: RectStyle) void {
        self.push(self.white, .{
            .bounds = .{ r.x, r.y, r.x + r.w, r.y + r.h },
            .color = style.color,
            .border_color = style.border_color,
            .radii = style.radii,
            .style = .{ style.border_width, style.softness, 0, 0 },
            .uv = .{ 0, 0, 1, 1 },
        });
    }

    /// Draws a whole image stretched to fill `r`, with optional rounded corners.
    pub fn image(self: *Renderer, img: Image, r: Rect, radii: [4]f32) void {
        self.push(img.texture, .{
            .bounds = .{ r.x, r.y, r.x + r.w, r.y + r.h },
            .color = .{ 1, 1, 1, 1 }, // white = show the image's own colors
            .border_color = .{ 0, 0, 0, 0 },
            .radii = radii,
            .style = .{ 0, 0, 0, 0 },
            .uv = .{ 0, 0, 1, 1 }, // the whole image, top-left to bottom-right
        });
    }

    /// A soft drop shadow: the same rounded rect, offset and blurred.
    pub fn shadow(self: *Renderer, r: Rect, radii: [4]f32, blur: f32, dy: f32, color: Color) void {
        self.rect(r.offset(0, dy), .{ .color = color, .radii = radii, .softness = blur });
    }

    /// Adds a rect, starting a new batch whenever the texture changes.
    fn push(self: *Renderer, texture: *c.SDL_GPUTexture, instance: Instance) void {
        if (self.count == capacity) return;
        const same_texture = self.batch_count > 0 and self.batches[self.batch_count - 1].texture == texture;
        if (!same_texture) {
            if (self.batch_count == max_batches) return;
            self.batches[self.batch_count] = .{ .texture = texture, .first = self.count, .count = 0 };
            self.batch_count += 1;
        }
        self.instances[self.count] = instance;
        self.count += 1;
        self.batches[self.batch_count - 1].count += 1;
    }

    /// Upload this frame's rects and draw them, after clearing to `clear`.
    pub fn flush(self: *Renderer, frame: *const platform.Frame, clear: Color) void {
        c.SDL_UnmapGPUTransferBuffer(self.device, self.transfer);
        self.instances = &.{};

        const target = frame.target orelse return; // minimized: nothing to draw into

        // 1. Copy pass: staging buffer -> GPU buffer.
        if (self.count > 0) {
            const copy = c.SDL_BeginGPUCopyPass(frame.cmd);
            c.SDL_UploadToGPUBuffer(
                copy,
                &.{ .transfer_buffer = self.transfer, .offset = 0 },
                &.{ .buffer = self.buffer, .offset = 0, .size = self.count * @sizeOf(Instance) },
                true, // cycle: don't overwrite the buffer while last frame's draw may still read it
            );
            c.SDL_EndGPUCopyPass(copy);
        }

        // 2. Render pass: clear, then one instanced draw (6 vertices per rect) per batch.
        var color_target = std.mem.zeroes(c.SDL_GPUColorTargetInfo);
        color_target.texture = target;
        color_target.clear_color = .{ .r = clear[0], .g = clear[1], .b = clear[2], .a = clear[3] };
        color_target.load_op = c.SDL_GPU_LOADOP_CLEAR;
        color_target.store_op = c.SDL_GPU_STOREOP_STORE;

        const pass = c.SDL_BeginGPURenderPass(frame.cmd, &color_target, 1, null);
        c.SDL_BindGPUGraphicsPipeline(pass, self.pipeline);
        c.SDL_BindGPUVertexStorageBuffers(pass, 0, &self.buffer, 1);
        for (self.batches[0..self.batch_count]) |batch| {
            const uniforms: Uniforms = .{
                .size = .{ @floatFromInt(frame.pixel_width), @floatFromInt(frame.pixel_height) },
                .scale = frame.scale,
                .first = batch.first,
            };
            c.SDL_PushGPUVertexUniformData(frame.cmd, 0, &uniforms, @sizeOf(Uniforms));
            c.SDL_BindGPUFragmentSamplers(pass, 0, &.{ .texture = batch.texture, .sampler = self.sampler }, 1);
            c.SDL_DrawGPUPrimitives(pass, 6, batch.count, 0, 0);
        }
        c.SDL_EndGPURenderPass(pass);
    }
};

/// Creates a texture and copies RGBA pixels into it.
/// `pitch` is the number of bytes from one row of `pixels` to the next.
fn createTexture(device: *c.SDL_GPUDevice, width: u32, height: u32, pixels: [*]const u8, pitch: usize) !*c.SDL_GPUTexture {
    const texture = c.SDL_CreateGPUTexture(device, &.{
        .type = c.SDL_GPU_TEXTURETYPE_2D,
        .format = c.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM,
        .usage = c.SDL_GPU_TEXTUREUSAGE_SAMPLER,
        .width = width,
        .height = height,
        .layer_count_or_depth = 1,
        .num_levels = 1,
        .sample_count = c.SDL_GPU_SAMPLECOUNT_1,
        .props = 0,
    }) orelse return sdlFail("SDL_CreateGPUTexture");
    errdefer c.SDL_ReleaseGPUTexture(device, texture);

    // 1. Copy the pixels into upload memory, row by row (4 bytes per pixel, no gaps).
    const row_bytes: usize = @as(usize, width) * 4;
    const transfer = c.SDL_CreateGPUTransferBuffer(device, &.{
        .usage = c.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD,
        .size = @intCast(row_bytes * height),
        .props = 0,
    }) orelse return sdlFail("SDL_CreateGPUTransferBuffer");
    defer c.SDL_ReleaseGPUTransferBuffer(device, transfer); // freed once the GPU is done with it

    const mapped = c.SDL_MapGPUTransferBuffer(device, transfer, false) orelse return sdlFail("SDL_MapGPUTransferBuffer");
    const dst: [*]u8 = @ptrCast(mapped);
    for (0..height) |y| {
        @memcpy(dst[y * row_bytes ..][0..row_bytes], pixels[y * pitch ..][0..row_bytes]);
    }
    c.SDL_UnmapGPUTransferBuffer(device, transfer);

    // 2. Have the GPU copy upload memory into the texture, with a one-off command buffer.
    const cmd = c.SDL_AcquireGPUCommandBuffer(device) orelse return sdlFail("SDL_AcquireGPUCommandBuffer");
    const copy = c.SDL_BeginGPUCopyPass(cmd);
    c.SDL_UploadToGPUTexture(
        copy,
        &.{ .transfer_buffer = transfer, .offset = 0, .pixels_per_row = width, .rows_per_layer = height },
        &.{ .texture = texture, .mip_level = 0, .layer = 0, .x = 0, .y = 0, .z = 0, .w = width, .h = height, .d = 1 },
        false,
    );
    c.SDL_EndGPUCopyPass(copy);
    if (!c.SDL_SubmitGPUCommandBuffer(cmd)) return sdlFail("SDL_SubmitGPUCommandBuffer");

    return texture;
}

fn createShader(
    device: *c.SDL_GPUDevice,
    entry: [*:0]const u8,
    stage: c.SDL_GPUShaderStage,
    num_samplers: u32,
    num_uniform_buffers: u32,
    num_storage_buffers: u32,
) !*c.SDL_GPUShader {
    const info: c.SDL_GPUShaderCreateInfo = .{
        .code_size = shader_src.len,
        .code = shader_src.ptr,
        .entrypoint = entry,
        .format = c.SDL_GPU_SHADERFORMAT_MSL,
        .stage = stage,
        .num_samplers = num_samplers,
        .num_storage_textures = 0,
        .num_storage_buffers = num_storage_buffers,
        .num_uniform_buffers = num_uniform_buffers,
        .props = 0,
    };
    return c.SDL_CreateGPUShader(device, &info) orelse sdlFail("SDL_CreateGPUShader");
}
