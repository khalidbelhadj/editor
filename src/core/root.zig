//! The core: everything an app needs, re-exported from one place.

pub const c = @import("c");
pub const platform = @import("platform.zig");
pub const draw = @import("draw.zig");
pub const font = @import("font.zig");
pub const scroll = @import("scroll.zig");
pub const input = @import("input.zig");
pub const animation = @import("animation.zig");
pub const fit = @import("fit.zig");
pub const icons = @import("icons.zig");
pub const layout = @import("layout.zig");
pub const profiler = @import("profiler.zig");

pub const App = platform.App;
pub const AppOptions = platform.AppOptions;
pub const WindowFrame = platform.WindowFrame;
pub const Renderer = draw.Renderer;
pub const Rect = draw.Rect;
pub const RectStyle = draw.RectStyle;
pub const Color = draw.Color;
pub const Image = draw.Image;
pub const Font = font.Font;
pub const Scroll = scroll.Scroll;
pub const InputEvent = input.InputEvent;
pub const Key = input.Key;
pub const Mouse = input.Mouse;
pub const Pointer = input.Pointer;
pub const glideTowards = animation.glideTowards;
pub const glideTowardsWithin = animation.glideTowardsWithin;
pub const fitText = fit.fitText;
pub const fitPath = fit.fitPath;
pub const Icon = icons.Icon;
pub const IconSize = icons.Size;
pub const drawIcon = icons.drawIcon;
pub const drawIconInPoints = icons.drawIconInPoints;

test {
    _ = layout;
    _ = profiler;
}
