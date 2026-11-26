//! Batched 2D renderer. Each frame: begin(), push rects, flush().
//! Every rect, border and shadow goes out in a single draw call.

const std = @import("std");
const c = @import("c");
const platform = @import("platform.zig");
const sdlFail = platform.sdlFail;

const shader_src = @embedFile("shaders/rect.metal");

/// Straight (non-premultiplied) RGBA, 0..1.
pub const Color = [4]f32;

pub fn rgba(r: f32, g: f32, b: f32, a: f32) Color {
    return .{ r, g, b, a };
}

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

/// One rect as the GPU sees it. Must match `struct Rect` in rect.metal.
pub const Instance = extern struct {
    bounds: [4]f32,
    color: [4]f32,
    border_color: [4]f32,
    radii: [4]f32,
    style: [4]f32,
};

comptime {
    std.debug.assert(@sizeOf(Instance) == 80);
}

pub const Renderer = struct {
    device: *c.SDL_GPUDevice,
    pipeline: *c.SDL_GPUGraphicsPipeline,
    /// GPU-only memory the vertex shader reads rects from.
    buffer: *c.SDL_GPUBuffer,
    /// CPU-visible staging memory. We write rects here, then copy into `buffer`.
    transfer: *c.SDL_GPUTransferBuffer,
    /// Points into `transfer` while mapped (between begin and flush).
    instances: []Instance = &.{},
    count: u32 = 0,

    /// Max rects per frame. Extra rects are ignored.
    pub const capacity: u32 = 4096;

    pub fn init(device: *c.SDL_GPUDevice, target_format: c.SDL_GPUTextureFormat) !Renderer {
        const vs = try createShader(device, "vs_main", c.SDL_GPU_SHADERSTAGE_VERTEX, 1, 1);
        defer c.SDL_ReleaseGPUShader(device, vs);
        const fs = try createShader(device, "fs_main", c.SDL_GPU_SHADERSTAGE_FRAGMENT, 0, 0);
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

        return .{ .device = device, .pipeline = pipeline, .buffer = buffer, .transfer = transfer };
    }

    pub fn deinit(self: *Renderer) void {
        c.SDL_ReleaseGPUTransferBuffer(self.device, self.transfer);
        c.SDL_ReleaseGPUBuffer(self.device, self.buffer);
        c.SDL_ReleaseGPUGraphicsPipeline(self.device, self.pipeline);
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
    }

    pub fn rect(self: *Renderer, r: Rect, style: RectStyle) void {
        if (self.count == capacity) return;
        self.instances[self.count] = .{
            .bounds = .{ r.x, r.y, r.x + r.w, r.y + r.h },
            .color = style.color,
            .border_color = style.border_color,
            .radii = style.radii,
            .style = .{ style.border_width, style.softness, 0, 0 },
        };
        self.count += 1;
    }

    /// A soft drop shadow: the same rounded rect, offset and blurred.
    pub fn shadow(self: *Renderer, r: Rect, radii: [4]f32, blur: f32, dy: f32, color: Color) void {
        self.rect(r.offset(0, dy), .{ .color = color, .radii = radii, .softness = blur });
    }

    /// Upload this frame's rects and draw them all, after clearing to `clear`.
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

        // 2. Render pass: clear, then one instanced draw of 6 vertices per rect.
        var color_target = std.mem.zeroes(c.SDL_GPUColorTargetInfo);
        color_target.texture = target;
        color_target.clear_color = .{ .r = clear[0], .g = clear[1], .b = clear[2], .a = clear[3] };
        color_target.load_op = c.SDL_GPU_LOADOP_CLEAR;
        color_target.store_op = c.SDL_GPU_STOREOP_STORE;

        const pass = c.SDL_BeginGPURenderPass(frame.cmd, &color_target, 1, null);
        if (self.count > 0) {
            const uniforms = [4]f32{
                @floatFromInt(frame.pixel_width),
                @floatFromInt(frame.pixel_height),
                frame.scale,
                0,
            };
            c.SDL_BindGPUGraphicsPipeline(pass, self.pipeline);
            c.SDL_PushGPUVertexUniformData(frame.cmd, 0, &uniforms, @sizeOf(@TypeOf(uniforms)));
            c.SDL_BindGPUVertexStorageBuffers(pass, 0, &self.buffer, 1);
            c.SDL_DrawGPUPrimitives(pass, 6, self.count, 0, 0);
        }
        c.SDL_EndGPURenderPass(pass);
    }
};

fn createShader(
    device: *c.SDL_GPUDevice,
    entry: [*:0]const u8,
    stage: c.SDL_GPUShaderStage,
    num_uniform_buffers: u32,
    num_storage_buffers: u32,
) !*c.SDL_GPUShader {
    const info: c.SDL_GPUShaderCreateInfo = .{
        .code_size = shader_src.len,
        .code = shader_src.ptr,
        .entrypoint = entry,
        .format = c.SDL_GPU_SHADERFORMAT_MSL,
        .stage = stage,
        .num_samplers = 0,
        .num_storage_textures = 0,
        .num_storage_buffers = num_storage_buffers,
        .num_uniform_buffers = num_uniform_buffers,
        .props = 0,
    };
    return c.SDL_CreateGPUShader(device, &info) orelse sdlFail("SDL_CreateGPUShader");
}
