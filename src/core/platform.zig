//! The app: window, GPU device, renderer, and the per-frame handshake with the display.

const std = @import("std");
const c = @import("c");
const draw = @import("draw.zig");
const Font = @import("font.zig").Font;
const input = @import("input.zig");
const profiler = @import("profiler.zig");

/// Logs SDL's description of what went wrong, then returns an error.
pub fn reportSdlFailure(failed_function_name: []const u8) error{SdlFailure} {
    std.log.err("{s} failed: {s}", .{ failed_function_name, c.SDL_GetError() });
    return error.SdlFailure;
}

/// How to set up the window, given once to `App.init`: its title, size and place, the
/// colour it's cleared to, and a couple of macOS choices (a custom title bar, freeing the
/// Cmd keys from the menu).
pub const AppOptions = struct {
    title: [*:0]const u8 = "editor",
    width_in_points: i32 = 960,
    height_in_points: i32 = 640,
    /// Where the window's top-left goes on screen. Null: wherever the system puts it.
    x_in_points: ?i32 = null,
    y_in_points: ?i32 = null,
    /// The color the window is cleared to every frame.
    background_color: draw.Color = .{ 0.93, 0.93, 0.95, 1 },
    /// Draw under the title bar so the app can make its own. macOS still draws the
    /// close/minimise/zoom buttons, and dragging the top of the window still moves it.
    custom_title_bar: bool = false,
    /// Take the shortcuts off the macOS menu, so every Cmd key reaches the app. For apps that
    /// use Cmd as a modifier (an Emacs-style editor using it as Meta). Quit via the app instead.
    remove_menu_shortcuts: bool = false,
};

/// A window's place on screen and its size, in points (see `App.windowFrame`).
pub const WindowFrame = struct { x: i32 = 0, y: i32 = 0, width: i32 = 0, height: i32 = 0 };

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

/// More than enough for one frame, even with fast typing and key repeat.
const max_input_events_per_frame = 256;

/// The running app: one per program (main.zig makes it), owning the window, the GPU
/// device and the `Renderer`, and running the frame loop (`run`).
///
/// Besides those, it holds what the app reads each frame: the window's size and focus,
/// the mouse, scrolling, the key presses and typed characters since the last frame
/// (`inputEvents`), and the time since the last frame. It also loads images and fonts,
/// and sets the mouse pointer.
pub const App = struct {
    window: *c.SDL_Window,
    gpu_device: *c.SDL_GPUDevice,
    renderer: draw.Renderer,
    background_color: draw.Color,

    /// The app's frame function and state, given to `run`.
    frame_function: ?*const fn (*anyopaque, *draw.Renderer, *App) bool = null,
    frame_context: ?*anyopaque = null,
    keep_running: bool = true,
    /// Whether this window has keyboard focus (is the one you're typing into).
    window_is_focused: bool = true,

    /// The window's size, updated every frame.
    window_width_in_points: f32 = 0,
    window_height_in_points: f32 = 0,
    /// How far the mouse wheel or trackpad scrolled since the last frame, in points.
    /// Positive means the user scrolled up (towards the start of the content).
    scroll_delta_y_in_points: f32 = 0,
    /// The same sideways (a trackpad, or Shift with a wheel). Positive means the user
    /// scrolled left (towards the start of a line).
    scroll_delta_x_in_points: f32 = 0,
    /// With `custom_title_bar`: the height of the strip at the top where the title bar was,
    /// and where the close/minimise/zoom buttons end. Both 0 without a custom title bar.
    title_bar_height_in_points: f32 = 0,
    title_bar_buttons_right_edge_in_points: f32 = 0,
    /// Whether the last key pressed had Ctrl or Cmd held (its text input is then ignored).
    last_key_had_command_modifier: bool = false,
    /// The mouse's position and left button, updated every frame.
    mouse: input.Mouse = .{},
    /// The system pointers (made on first use), and which one is showing.
    pointers: [@typeInfo(input.Pointer).@"enum".fields.len]?*c.SDL_Cursor = @splat(null),
    current_pointer: input.Pointer = .arrow,
    /// Key presses and typed characters since the last frame, in the order they happened.
    input_events: [max_input_events_per_frame]input.InputEvent = undefined,
    input_event_count: usize = 0,
    /// Time between this frame and the previous one. Use it to make motion frame-rate independent.
    seconds_since_last_frame: f32 = 0,
    /// How many times a second the window's display refreshes (60 if it won't say).
    display_refresh_rate: f32 = 60,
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
        if (options.x_in_points) |x| if (options.y_in_points) |y| {
            _ = c.SDL_SetWindowPosition(window, x, y);
        };

        // The NSWindow: macOS's own window object, for the tweaks SDL doesn't offer.
        const ns_window = c.SDL_GetPointerProperty(c.SDL_GetWindowProperties(window), c.SDL_PROP_WINDOW_COCOA_WINDOW_POINTER, null) orelse
            return reportSdlFailure("SDL_GetPointerProperty(cocoa window)");
        var title_bar_size: c.CoreTitleBarSize = .{ .height_in_points = 0, .buttons_right_edge_in_points = 0 };
        if (options.custom_title_bar) title_bar_size = c.core_extend_content_into_title_bar(ns_window);

        // Our shaders are written in Metal's language, so SDL picks the Metal backend.
        const enable_gpu_debug_checks = true;
        const gpu_device = c.SDL_CreateGPUDevice(c.SDL_GPU_SHADERFORMAT_MSL, enable_gpu_debug_checks, null) orelse
            return reportSdlFailure("SDL_CreateGPUDevice");
        errdefer c.SDL_DestroyGPUDevice(gpu_device);

        // Gives the window a swapchain: the images the GPU draws into.
        if (!c.SDL_ClaimWindowForGPUDevice(gpu_device, window)) return reportSdlFailure("SDL_ClaimWindowForGPUDevice");
        errdefer c.SDL_ReleaseWindowFromGPUDevice(gpu_device, window);

        // Without this, SDL doesn't send the characters you type (text input events).
        if (!c.SDL_StartTextInput(window)) return reportSdlFailure("SDL_StartTextInput");

        // Claiming the window created the Metal surface, so now we can stop it stretching on resize.
        const background = options.background_color;
        c.core_pin_window_contents_to_top_left(ns_window, background[0], background[1], background[2]);
        if (options.remove_menu_shortcuts) c.core_remove_menu_shortcuts();

        const swapchain_format = c.SDL_GetGPUSwapchainTextureFormat(gpu_device, window);
        const renderer = try draw.Renderer.init(gpu_device, swapchain_format);
        profiler.init(gpu_device);

        return .{
            .window = window,
            .gpu_device = gpu_device,
            .renderer = renderer,
            .background_color = options.background_color,
            .window_is_focused = c.SDL_GetWindowFlags(window) & c.SDL_WINDOW_INPUT_FOCUS != 0,
            .title_bar_height_in_points = title_bar_size.height_in_points,
            .title_bar_buttons_right_edge_in_points = title_bar_size.buttons_right_edge_in_points,
            .display_refresh_rate = refreshRateOf(window),
        };
    }

    pub fn deinit(self: *App) void {
        for (self.pointers) |pointer| if (pointer) |cursor| c.SDL_DestroyCursor(cursor);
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

    /// Shows the arrow, or the I-beam used over text. Cheap to call every frame.
    pub fn setPointer(self: *App, pointer: input.Pointer) void {
        if (pointer == self.current_pointer) return;
        const slot = &self.pointers[@intFromEnum(pointer)];
        if (slot.* == null) {
            slot.* = c.SDL_CreateSystemCursor(switch (pointer) {
                .arrow => c.SDL_SYSTEM_CURSOR_DEFAULT,
                .text => c.SDL_SYSTEM_CURSOR_TEXT,
                .resize_left_right => c.SDL_SYSTEM_CURSOR_EW_RESIZE,
                .resize_up_down => c.SDL_SYSTEM_CURSOR_NS_RESIZE,
                .resize_diagonal => c.SDL_SYSTEM_CURSOR_NWSE_RESIZE,
            });
        }
        if (slot.*) |cursor| _ = c.SDL_SetCursor(cursor);
        self.current_pointer = pointer;
    }

    fn refreshRateOf(window: *c.SDL_Window) f32 {
        const mode = c.SDL_GetCurrentDisplayMode(c.SDL_GetDisplayForWindow(window)) orelse return 60;
        return if (mode.*.refresh_rate > 0) mode.*.refresh_rate else 60;
    }

    /// Where the window is on screen, and its size, in points.
    pub fn windowFrame(self: *const App) WindowFrame {
        var frame: WindowFrame = .{};
        _ = c.SDL_GetWindowPosition(self.window, &frame.x, &frame.y);
        _ = c.SDL_GetWindowSize(self.window, &frame.width, &frame.height);
        return frame;
    }

    /// This frame's key presses and typed characters, in order.
    pub fn inputEvents(self: *const App) []const input.InputEvent {
        return self.input_events[0..self.input_event_count];
    }

    fn addInputEvent(self: *App, event: input.InputEvent) void {
        if (self.input_event_count == max_input_events_per_frame) return;
        self.input_events[self.input_event_count] = event;
        self.input_event_count += 1;
    }

    /// Runs the app: calls `drawFrame(context, renderer, app)` once per frame until the
    /// window is closed or `drawFrame` returns false. `context` is a pointer to the
    /// app's own state, like `&editor`.
    ///
    /// The core owns the loop (rather than the app) so it can also draw while the window is
    /// being resized. During a resize macOS runs its own loop and ours is paused; SDL
    /// then asks for redraws from inside that loop, and we call `drawFrame` from there.
    pub fn run(
        self: *App,
        context: anytype,
        comptime drawFrame: fn (@TypeOf(context), *draw.Renderer, *App) bool,
    ) !void {
        // Store the frame function without its type, so the resize callback can call it.
        const TypeErased = struct {
            fn call(erased_context: *anyopaque, renderer: *draw.Renderer, app: *App) bool {
                return drawFrame(@ptrCast(@alignCast(erased_context)), renderer, app);
            }
        };
        self.frame_context = @ptrCast(context);
        self.frame_function = TypeErased.call;

        if (!c.SDL_AddEventWatch(redrawDuringResize, self)) return reportSdlFailure("SDL_AddEventWatch");
        defer c.SDL_RemoveEventWatch(redrawDuringResize, self);

        while (self.keep_running) {
            const window_is_open = collecting: {
                const events = profiler.section("events");
                defer events.end();
                break :collecting self.collectEvents();
            };
            if (!window_is_open) break;
            try self.drawOneFrame();
        }
    }

    /// Called by SDL for every event as it happens (an "event watch"). While the window is
    /// being resized, SDL sends "exposed" events with data1 = 1 from inside macOS's resize
    /// loop, so we draw a frame right then, at the new size.
    fn redrawDuringResize(userdata: ?*anyopaque, event: [*c]c.SDL_Event) callconv(.c) bool {
        const self: *App = @ptrCast(@alignCast(userdata));
        const is_live_resize_redraw = event.*.type == c.SDL_EVENT_WINDOW_EXPOSED and event.*.window.data1 == 1;
        if (is_live_resize_redraw and self.frame_function != null) {
            self.drawOneFrame() catch |err| std.log.err("drawing during resize failed: {s}", .{@errorName(err)});
        }
        return true; // ignored for event watches
    }

    /// Gathers key presses, typing and scrolling since the last frame.
    /// Returns false once the window has been closed (or Cmd+Q pressed).
    fn collectEvents(self: *App) bool {
        var event: c.SDL_Event = undefined;
        defer self.mouse.command_held = c.SDL_GetModState() & c.SDL_KMOD_GUI != 0;
        defer self.mouse.space_held = c.SDL_GetKeyboardState(null)[c.SDL_SCANCODE_SPACE];
        while (c.SDL_PollEvent(&event)) {
            if (event.type == c.SDL_EVENT_QUIT) return false;
            // Text produced by a key pressed with Ctrl or Cmd held (say, a space from
            // Ctrl+Space) isn't typing; the key press itself is what counts.
            if (event.type == c.SDL_EVENT_KEY_DOWN) {
                self.last_key_had_command_modifier = event.key.mod & (c.SDL_KMOD_CTRL | c.SDL_KMOD_GUI) != 0;
            }
            if (event.type == c.SDL_EVENT_WINDOW_FOCUS_GAINED) self.window_is_focused = true;
            if (event.type == c.SDL_EVENT_WINDOW_DISPLAY_CHANGED) self.display_refresh_rate = refreshRateOf(self.window);
            if (event.type == c.SDL_EVENT_WINDOW_FOCUS_LOST) self.window_is_focused = false;
            if (event.type == c.SDL_EVENT_KEY_DOWN) {
                if (input.keyFromSdlKeyEvent(event.key)) |key| self.addInputEvent(.{ .key_press = key });
            }
            if (event.type == c.SDL_EVENT_TEXT_INPUT and !self.last_key_had_command_modifier) {
                for (std.mem.span(event.text.text)) |character| {
                    if (input.isTypeableCharacter(character)) self.addInputEvent(.{ .typed_character = character });
                }
            }
            if (event.type == c.SDL_EVENT_MOUSE_MOTION) {
                self.mouse.x_in_points = event.motion.x;
                self.mouse.y_in_points = event.motion.y;
                self.mouse.is_in_window = true;
            }
            if (event.type == c.SDL_EVENT_WINDOW_MOUSE_ENTER) self.mouse.is_in_window = true;
            if (event.type == c.SDL_EVENT_WINDOW_MOUSE_LEAVE) self.mouse.is_in_window = false;
            if (event.type == c.SDL_EVENT_MOUSE_BUTTON_DOWN and event.button.button == c.SDL_BUTTON_LEFT) {
                self.mouse.x_in_points = event.button.x;
                self.mouse.y_in_points = event.button.y;
                self.mouse.left_button_is_down = true;
                self.mouse.left_button_was_pressed = true;
                self.mouse.click_count = event.button.clicks;
                self.mouse.shift_held = c.SDL_GetModState() & c.SDL_KMOD_SHIFT != 0;
            }
            if (event.type == c.SDL_EVENT_MOUSE_BUTTON_UP and event.button.button == c.SDL_BUTTON_LEFT) {
                self.mouse.left_button_is_down = false;
            }
            if (event.type == c.SDL_EVENT_PINCH_UPDATE) self.mouse.pinch_scale *= event.pinch.scale;
            if (event.type == c.SDL_EVENT_MOUSE_WHEEL) {
                // On macOS, SDL reports trackpad scrolling as the distance in points times 0.1.
                // Undo that so content moves exactly as far as your fingers do.
                const sdl_wheel_units_to_points = 10;
                self.scroll_delta_y_in_points += event.wheel.y * sdl_wheel_units_to_points;
                // SDL's x is positive to the right: the other way round from ours.
                self.scroll_delta_x_in_points -= event.wheel.x * sdl_wheel_units_to_points;
            }
        }
        return true;
    }

    /// Draws one frame: gets an image from the display, lets the app fill the renderer,
    /// then sends it all to the GPU.
    fn drawOneFrame(self: *App) !void {
        profiler.collectGpuTimes();
        // 1. Start a list of GPU commands, and wait until the display gives us an image to draw into.
        const command_buffer = c.SDL_AcquireGPUCommandBuffer(self.gpu_device) orelse
            return reportSdlFailure("SDL_AcquireGPUCommandBuffer");
        var swapchain_texture: ?*c.SDL_GPUTexture = null;
        var width_in_pixels: u32 = 0;
        var height_in_pixels: u32 = 0;
        {
            const waiting = profiler.section("waiting");
            defer waiting.end();
            if (!c.SDL_WaitAndAcquireGPUSwapchainTexture(command_buffer, self.window, &swapchain_texture, &width_in_pixels, &height_in_pixels))
                return reportSdlFailure("SDL_WaitAndAcquireGPUSwapchainTexture");
        }

        // The window's width in points vs. the image's width in pixels gives pixels per point.
        var window_width_in_points: c_int = 0;
        var window_height_in_points: c_int = 0;
        _ = c.SDL_GetWindowSize(self.window, &window_width_in_points, &window_height_in_points);
        const pixels_per_point: f32 = if (window_width_in_points > 0)
            @as(f32, @floatFromInt(width_in_pixels)) / @as(f32, @floatFromInt(window_width_in_points))
        else
            1;

        const frame: Frame = .{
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

        // 2. Hand the app an empty renderer to fill. It skips anything outside the window.
        const whole_window: draw.Rect = .{
            .x = 0,
            .y = 0,
            .width = self.window_width_in_points,
            .height = self.window_height_in_points,
        };
        try self.renderer.beginFrame(whole_window, pixels_per_point);
        const keep_running = self.frame_function.?(self.frame_context.?, &self.renderer, self);
        if (!keep_running) self.keep_running = false;

        // The app has now seen this input, so don't hand it out again next frame.
        self.input_event_count = 0;
        self.scroll_delta_y_in_points = 0;
        self.scroll_delta_x_in_points = 0;
        self.mouse.pinch_scale = 1;
        self.mouse.left_button_was_pressed = false;

        // 3. Draw everything the app added and send it to the screen.
        {
            profiler.noteDrawCounts(self.renderer.drawCounts());
            {
                const upload = profiler.section("upload");
                defer upload.end();
                self.renderer.uploadAndDraw(&frame, self.background_color);
            }
            const submitting = profiler.section("submit");
            defer submitting.end();
            // With the profiler, this also keeps a fence to learn the GPU's time later.
            if (!profiler.submit(command_buffer)) return reportSdlFailure("SDL_SubmitGPUCommandBuffer");
        }
        profiler.nextFrame();
    }
};
