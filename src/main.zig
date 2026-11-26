const std = @import("std");
const c = @import("c");

const shader_src = @embedFile("shaders/triangle.metal");

fn sdlFail(what: []const u8) error{Sdl} {
    std.log.err("{s}: {s}", .{ what, c.SDL_GetError() });
    return error.Sdl;
}

fn createShader(
    device: *c.SDL_GPUDevice,
    entry: [*:0]const u8,
    stage: c.SDL_GPUShaderStage,
    num_uniform_buffers: u32,
) !*c.SDL_GPUShader {
    const info: c.SDL_GPUShaderCreateInfo = .{
        .code_size = shader_src.len,
        .code = shader_src.ptr,
        .entrypoint = entry,
        .format = c.SDL_GPU_SHADERFORMAT_MSL,
        .stage = stage,
        .num_samplers = 0,
        .num_storage_textures = 0,
        .num_storage_buffers = 0,
        .num_uniform_buffers = num_uniform_buffers,
        .props = 0,
    };
    return c.SDL_CreateGPUShader(device, &info) orelse sdlFail("SDL_CreateGPUShader");
}

pub fn main() !void {
    if (!c.SDL_Init(c.SDL_INIT_VIDEO)) return sdlFail("SDL_Init");
    defer c.SDL_Quit();

    const window = c.SDL_CreateWindow("kit", 960, 640, c.SDL_WINDOW_RESIZABLE | c.SDL_WINDOW_HIGH_PIXEL_DENSITY) orelse
        return sdlFail("SDL_CreateWindow");
    defer c.SDL_DestroyWindow(window);

    // Metal on macOS. Later: compile shaders to SPIR-V/DXIL too for Vulkan/D3D12.
    const device = c.SDL_CreateGPUDevice(c.SDL_GPU_SHADERFORMAT_MSL, true, null) orelse
        return sdlFail("SDL_CreateGPUDevice");
    defer c.SDL_DestroyGPUDevice(device);
    std.log.info("GPU driver: {s}", .{c.SDL_GetGPUDeviceDriver(device)});

    if (!c.SDL_ClaimWindowForGPUDevice(device, window)) return sdlFail("SDL_ClaimWindowForGPUDevice");
    defer c.SDL_ReleaseWindowFromGPUDevice(device, window);

    const vs = try createShader(device, "vs_main", c.SDL_GPU_SHADERSTAGE_VERTEX, 1);
    const fs = try createShader(device, "fs_main", c.SDL_GPU_SHADERSTAGE_FRAGMENT, 0);

    const color_target: c.SDL_GPUColorTargetDescription = .{
        .format = c.SDL_GetGPUSwapchainTextureFormat(device, window),
    };
    var pipeline_info: c.SDL_GPUGraphicsPipelineCreateInfo = std.mem.zeroes(c.SDL_GPUGraphicsPipelineCreateInfo);
    pipeline_info.vertex_shader = vs;
    pipeline_info.fragment_shader = fs;
    pipeline_info.primitive_type = c.SDL_GPU_PRIMITIVETYPE_TRIANGLELIST;
    pipeline_info.target_info.color_target_descriptions = &color_target;
    pipeline_info.target_info.num_color_targets = 1;

    const pipeline = c.SDL_CreateGPUGraphicsPipeline(device, &pipeline_info) orelse
        return sdlFail("SDL_CreateGPUGraphicsPipeline");
    defer c.SDL_ReleaseGPUGraphicsPipeline(device, pipeline);

    // The pipeline holds its own reference to the shaders.
    c.SDL_ReleaseGPUShader(device, vs);
    c.SDL_ReleaseGPUShader(device, fs);

    const start_ns = c.SDL_GetTicksNS();

    main_loop: while (true) {
        var ev: c.SDL_Event = undefined;
        while (c.SDL_PollEvent(&ev)) {
            switch (ev.type) {
                c.SDL_EVENT_QUIT => break :main_loop,
                c.SDL_EVENT_KEY_DOWN => if (ev.key.key == c.SDLK_ESCAPE) break :main_loop,
                else => {},
            }
        }

        const cmd = c.SDL_AcquireGPUCommandBuffer(device) orelse return sdlFail("SDL_AcquireGPUCommandBuffer");

        // Blocks until the next swapchain image is free (vsync paces the loop).
        var swapchain: ?*c.SDL_GPUTexture = null;
        var w: u32 = 0;
        var h: u32 = 0;
        if (!c.SDL_WaitAndAcquireGPUSwapchainTexture(cmd, window, &swapchain, &w, &h))
            return sdlFail("SDL_WaitAndAcquireGPUSwapchainTexture");

        // Null when the window is minimized: submit the empty command buffer and move on.
        if (swapchain) |tex| {
            const t: f32 = @floatCast(@as(f64, @floatFromInt(c.SDL_GetTicksNS() - start_ns)) / 1e9);
            const uniforms = [4]f32{ t, @as(f32, @floatFromInt(w)) / @as(f32, @floatFromInt(@max(h, 1))), 0, 0 };

            var target: c.SDL_GPUColorTargetInfo = std.mem.zeroes(c.SDL_GPUColorTargetInfo);
            target.texture = tex;
            target.clear_color = .{ .r = 0.055, .g = 0.058, .b = 0.075, .a = 1.0 };
            target.load_op = c.SDL_GPU_LOADOP_CLEAR;
            target.store_op = c.SDL_GPU_STOREOP_STORE;

            const pass = c.SDL_BeginGPURenderPass(cmd, &target, 1, null);
            c.SDL_BindGPUGraphicsPipeline(pass, pipeline);
            c.SDL_PushGPUVertexUniformData(cmd, 0, &uniforms, @sizeOf(@TypeOf(uniforms)));
            c.SDL_DrawGPUPrimitives(pass, 3, 1, 0, 0);
            c.SDL_EndGPURenderPass(pass);
        }

        if (!c.SDL_SubmitGPUCommandBuffer(cmd)) return sdlFail("SDL_SubmitGPUCommandBuffer");
    }
}
