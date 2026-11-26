//! The kit: everything an app needs, re-exported from one place.

pub const c = @import("c");
pub const platform = @import("platform.zig");
pub const draw = @import("draw.zig");

pub const App = platform.App;
pub const Options = platform.Options;
pub const Renderer = draw.Renderer;
pub const Rect = draw.Rect;
pub const Color = draw.Color;
pub const Image = draw.Image;
