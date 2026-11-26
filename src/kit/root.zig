//! The kit: everything an app needs, re-exported from one place.

pub const c = @import("c");
pub const platform = @import("platform.zig");
pub const draw = @import("draw.zig");
pub const font = @import("font.zig");
pub const scroll = @import("scroll.zig");

pub const App = platform.App;
pub const AppOptions = platform.AppOptions;
pub const Renderer = draw.Renderer;
pub const Rect = draw.Rect;
pub const RectStyle = draw.RectStyle;
pub const Color = draw.Color;
pub const Image = draw.Image;
pub const Font = font.Font;
pub const Scroll = scroll.Scroll;
