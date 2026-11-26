//! The app: window, GPU device, renderer, and the per-frame handshake with the display.

const std = @import("std");
const c = @import("c");
const draw = @import("draw.zig");
const Font = @import("font.zig").Font;

/// Logs SDL's description of what went wrong, then returns an error.
pub fn reportSdlFailure(failed_function_name: []const u8) error{SdlFailure} {
    std.log.err("{s} failed: {s}", .{ failed_function_name, c.SDL_GetError() });
    return error.SdlFailure;
}

pub const AppOptions = struct {
    title: [*:0]const u8 = "kit",
    width_in_points: i32 = 960,
    height_in_points: i32 = 640,
    /// The color the window is cleared to every frame.
    background_color: draw.Color = .{ 0.93, 0.93, 0.95, 1 },
};

/// What the renderer needs to know about the frame being drawn.
pub const Frame = struct {
    /// The list of GPU commands for this frame. Sent to the GPU at the end of the frame.
    command_buffer: *c.SDL_GPUCommandBuffer,
    /// The window image to draw into. Null while the window is minimized.
    swapchain_texture: ?*c.SDL_GPUTexture,
    /// 2 on Retina screens. Apps work in points; the renderer converts to pixels.
    pixels_per_point: f32,
    width_in_pixels: u32,
    height_in_pixels: u32,
};

pub const App = struct {
    window: *c.SDL_Window,
    gpu_device: *c.SDL_GPUDevice,
    renderer: draw.Renderer,
    background_color: draw.Color,
    current_frame: Frame = undefined,

    /// The window's size, updated every frame.
    window_width_in_points: f32 = 0,
    window_height_in_points: f32 = 0,
    /// How far the mouse wheel or trackpad scrolled since the last frame, in points.
    /// Positive means the user scrolled up (towards the start of the content).
    scroll_delta_y_in_points: f32 = 0,
    /// Time between this frame and the previous one. Use it to make motion frame-rate independent.
    seconds_since_last_frame: f32 = 0,
    previous_frame_time_in_nanoseconds: u64 = 0,

    pub fn init(options: AppOptions) !App {
        // macOS keeps scrolling for a moment after you lift your fingers off the trackpad
        // (momentum). SDL throws those events away unless this is turned on before SDL_Init.
        _ = c.SDL_SetHint(c.SDL_HINT_MAC_SCROLL_MOMENTUM, "1");

        if (!c.SDL_Init(c.SDL_INIT_VIDEO)) return reportSdlFailure("SDL_Init");
        errdefer c.SDL_Quit();

        const window_flags = c.SDL_WINDOW_RESIZABLE | c.SDL_WINDOW_HIGH_PIXEL_DENSITY;
        const window = c.SDL_CreateWindow(options.title, options.width_in_points, options.height_in_points, window_flags) orelse
            return reportSdlFailure("SDL_CreateWindow");
        errdefer c.SDL_DestroyWindow(window);

        // Our shaders are written in Metal's language, so SDL picks the Metal backend.
        const enable_gpu_debug_checks = true;
        const gpu_device = c.SDL_CreateGPUDevice(c.SDL_GPU_SHADERFORMAT_MSL, enable_gpu_debug_checks, null) orelse
            return reportSdlFailure("SDL_CreateGPUDevice");
        errdefer c.SDL_DestroyGPUDevice(gpu_device);

        // Gives the window a swapchain: the images the GPU draws into.
        if (!c.SDL_ClaimWindowForGPUDevice(gpu_device, window)) return reportSdlFailure("SDL_ClaimWindowForGPUDevice");
        errdefer c.SDL_ReleaseWindowFromGPUDevice(gpu_device, window);

        const swapchain_format = c.SDL_GetGPUSwapchainTextureFormat(gpu_device, window);
        const renderer = try draw.Renderer.init(gpu_device, swapchain_format);

        return .{
            .window = window,
            .gpu_device = gpu_device,
            .renderer = renderer,
            .background_color = options.background_color,
        };
    }

    pub fn deinit(self: *App) void {
        self.renderer.deinit();
        c.SDL_ReleaseWindowFromGPUDevice(self.gpu_device, self.window);
        c.SDL_DestroyGPUDevice(self.gpu_device);
        c.SDL_DestroyWindow(self.window);
        c.SDL_Quit();
    }

    /// Loads a PNG file onto the GPU. Free it with `freeImage` when done.
    pub fn loadImage(self: *App, file_path: [*:0]const u8) !draw.Image {
        return self.renderer.loadImage(file_path);
    }

    pub fn freeImage(self: *App, image: draw.Image) void {
        self.renderer.freeImage(image);
    }

    /// Loads a .ttf font at a size in points. Free it with `freeFont` when done.
    pub fn loadFont(self: *App, file_path: [*:0]const u8, size_in_points: f32) !Font {
        // Bake the letters at the screen's real pixel size (2x on Retina) so they're sharp.
        const pixel_density = c.SDL_GetWindowPixelDensity(self.window);
        const pixels_per_point = if (pixel_density > 0) pixel_density else 1;
        return Font.loadFromFile(self.gpu_device, file_path, size_in_points, pixels_per_point);
    }

    pub fn freeFont(self: *App, font: *Font) void {
        font.deinit(self.gpu_device);
    }

    /// Starts a frame and returns the renderer to draw it with,
    /// or null once the window has been closed (or Esc pressed).
    pub fn beginFrame(self: *App) !?*draw.Renderer {
        // 1. Handle window events.
        self.scroll_delta_y_in_points = 0;
        var event: c.SDL_Event = undefined;
        while (c.SDL_PollEvent(&event)) {
            const window_closed = event.type == c.SDL_EVENT_QUIT;
            const escape_pressed = event.type == c.SDL_EVENT_KEY_DOWN and event.key.key == c.SDLK_ESCAPE;
            if (window_closed or escape_pressed) return null;
            if (event.type == c.SDL_EVENT_MOUSE_WHEEL) {
                // On macOS, SDL reports trackpad scrolling as the distance in points times 0.1.
                // Undo that so content moves exactly as far as your fingers do.
                const sdl_wheel_units_to_points = 10;
                self.scroll_delta_y_in_points += event.wheel.y * sdl_wheel_units_to_points;
            }
        }

        // 2. Start a list of GPU commands, and wait until the display gives us an image to draw into.
        const command_buffer = c.SDL_AcquireGPUCommandBuffer(self.gpu_device) orelse
            return reportSdlFailure("SDL_AcquireGPUCommandBuffer");
        var swapchain_texture: ?*c.SDL_GPUTexture = null;
        var width_in_pixels: u32 = 0;
        var height_in_pixels: u32 = 0;
        if (!c.SDL_WaitAndAcquireGPUSwapchainTexture(command_buffer, self.window, &swapchain_texture, &width_in_pixels, &height_in_pixels))
            return reportSdlFailure("SDL_WaitAndAcquireGPUSwapchainTexture");

        // The window's width in points vs. the image's width in pixels gives pixels per point.
        var window_width_in_points: c_int = 0;
        var window_height_in_points: c_int = 0;
        _ = c.SDL_GetWindowSize(self.window, &window_width_in_points, &window_height_in_points);
        const pixels_per_point: f32 = if (window_width_in_points > 0)
            @as(f32, @floatFromInt(width_in_pixels)) / @as(f32, @floatFromInt(window_width_in_points))
        else
            1;

        self.current_frame = .{
            .command_buffer = command_buffer,
            .swapchain_texture = swapchain_texture,
            .pixels_per_point = pixels_per_point,
            .width_in_pixels = width_in_pixels,
            .height_in_pixels = height_in_pixels,
        };

        // Measured after waiting for the display, so it follows the screen's refresh rate.
        // Capped so a long pause (like dragging the window) doesn't cause a big jump.
        const now_in_nanoseconds = c.SDL_GetTicksNS();
        if (self.previous_frame_time_in_nanoseconds != 0) {
            const nanoseconds_since_last_frame: f32 = @floatFromInt(now_in_nanoseconds - self.previous_frame_time_in_nanoseconds);
            self.seconds_since_last_frame = @min(nanoseconds_since_last_frame / std.time.ns_per_s, 0.1);
        }
        self.previous_frame_time_in_nanoseconds = now_in_nanoseconds;

        self.window_width_in_points = @floatFromInt(window_width_in_points);
        self.window_height_in_points = @floatFromInt(window_height_in_points);

        // 3. Hand the app an empty renderer to fill. It skips anything outside the window.
        const whole_window: draw.Rect = .{
            .x = 0,
            .y = 0,
            .width = self.window_width_in_points,
            .height = self.window_height_in_points,
        };
        try self.renderer.beginFrame(whole_window);
        return &self.renderer;
    }

    /// Draws everything the app added this frame and sends it to the screen.
    pub fn endFrame(self: *App) !void {
        self.renderer.uploadAndDraw(&self.current_frame, self.background_color);
        if (!c.SDL_SubmitGPUCommandBuffer(self.current_frame.command_buffer))
            return reportSdlFailure("SDL_SubmitGPUCommandBuffer");
    }
};
