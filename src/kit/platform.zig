//! The app: window, GPU device, renderer, and the per-frame handshake with the display.

const std = @import("std");
const c = @import("c");
const draw = @import("draw.zig");

pub fn sdlFail(what: []const u8) error{Sdl} {
    std.log.err("{s}: {s}", .{ what, c.SDL_GetError() });
    return error.Sdl;
}

pub const Options = struct {
    title: [*:0]const u8 = "kit",
    width: i32 = 960,
    height: i32 = 640,
    /// The color the window is cleared to every frame.
    background: draw.Color = .{ 0.93, 0.93, 0.95, 1 },
};

/// What the renderer needs to know about the current frame.
pub const Frame = struct {
    cmd: *c.SDL_GPUCommandBuffer,
    /// The image to draw into. Null while the window is minimized.
    target: ?*c.SDL_GPUTexture,
    /// Pixels per point (2 on Retina). Apps use points; the renderer converts.
    scale: f32,
    pixel_width: u32,
    pixel_height: u32,
};

pub const App = struct {
    window: *c.SDL_Window,
    device: *c.SDL_GPUDevice,
    renderer: draw.Renderer,
    background: draw.Color,
    frame: Frame = undefined,

    pub fn init(options: Options) !App {
        if (!c.SDL_Init(c.SDL_INIT_VIDEO)) return sdlFail("SDL_Init");
        errdefer c.SDL_Quit();

        const window = c.SDL_CreateWindow(options.title, options.width, options.height, c.SDL_WINDOW_RESIZABLE | c.SDL_WINDOW_HIGH_PIXEL_DENSITY) orelse
            return sdlFail("SDL_CreateWindow");
        errdefer c.SDL_DestroyWindow(window);

        // Metal on macOS.
        const device = c.SDL_CreateGPUDevice(c.SDL_GPU_SHADERFORMAT_MSL, true, null) orelse
            return sdlFail("SDL_CreateGPUDevice");
        errdefer c.SDL_DestroyGPUDevice(device);

        if (!c.SDL_ClaimWindowForGPUDevice(device, window)) return sdlFail("SDL_ClaimWindowForGPUDevice");
        errdefer c.SDL_ReleaseWindowFromGPUDevice(device, window);

        const renderer = try draw.Renderer.init(device, c.SDL_GetGPUSwapchainTextureFormat(device, window));

        return .{ .window = window, .device = device, .renderer = renderer, .background = options.background };
    }

    pub fn deinit(self: *App) void {
        self.renderer.deinit();
        c.SDL_ReleaseWindowFromGPUDevice(self.device, self.window);
        c.SDL_DestroyGPUDevice(self.device);
        c.SDL_DestroyWindow(self.window);
        c.SDL_Quit();
    }

    /// Loads a PNG file onto the GPU. Free it with `freeImage` when done.
    pub fn loadImage(self: *App, path: [*:0]const u8) !draw.Image {
        return self.renderer.loadImage(path);
    }

    pub fn freeImage(self: *App, image: draw.Image) void {
        self.renderer.freeImage(image);
    }

    /// Starts a frame and returns the renderer to draw it with,
    /// or null once the window has been closed (or Esc pressed).
    pub fn beginFrame(self: *App) !?*draw.Renderer {
        // 1. Handle window events.
        var ev: c.SDL_Event = undefined;
        while (c.SDL_PollEvent(&ev)) {
            if (ev.type == c.SDL_EVENT_QUIT) return null;
            if (ev.type == c.SDL_EVENT_KEY_DOWN and ev.key.key == c.SDLK_ESCAPE) return null;
        }

        // 2. Start a list of GPU commands, and wait for an image to draw into.
        const cmd = c.SDL_AcquireGPUCommandBuffer(self.device) orelse return sdlFail("SDL_AcquireGPUCommandBuffer");
        var target: ?*c.SDL_GPUTexture = null;
        var pw: u32 = 0;
        var ph: u32 = 0;
        if (!c.SDL_WaitAndAcquireGPUSwapchainTexture(cmd, self.window, &target, &pw, &ph))
            return sdlFail("SDL_WaitAndAcquireGPUSwapchainTexture");

        // Window width in points vs. image width in pixels gives the scale.
        var w: c_int = 0;
        var h: c_int = 0;
        _ = c.SDL_GetWindowSize(self.window, &w, &h);
        const scale: f32 = if (w > 0) @as(f32, @floatFromInt(pw)) / @as(f32, @floatFromInt(w)) else 1;
        self.frame = .{ .cmd = cmd, .target = target, .scale = scale, .pixel_width = pw, .pixel_height = ph };

        // 3. Hand the app an empty renderer to fill.
        try self.renderer.begin();
        return &self.renderer;
    }

    /// Draws everything the app added this frame and sends it to the screen.
    pub fn endFrame(self: *App) !void {
        self.renderer.flush(&self.frame, self.background);
        if (!c.SDL_SubmitGPUCommandBuffer(self.frame.cmd)) return sdlFail("SDL_SubmitGPUCommandBuffer");
    }
};
