//! The profiler overlay (C-c p): see-through square cards in the top-right corner, showing what
//! the profiler (kit.profiler) recorded. Along the top, a row of numbers; below, charts:
//!
//!   fps   frame   gpu   cpu   memory   glyphs
//!   [frame: work and each section]   [slowest zones]
//!   [gpu time per frame]             [gpu work: glyphs, rects, lines]
//!   [cpu, five minutes]              [memory, five minutes]
//!
//! The mouse over a per-frame chart picks that frame: the slowest list shows it, and a
//! line marks it on every per-frame chart. A click there pauses (or resumes) recording,
//! so a stutter holds still to be looked at.

const std = @import("std");
const kit = @import("kit");
const profiler = kit.profiler;
const theme = @import("theme.zig");

const margin = 12;
/// The panel sits in the top-right corner at this size (smaller in a small window).
const panel_width = 640;
const chart_height = 120;
const gap = 8;
const padding = 10;
/// The numbers along the top are drawn this much bigger than the code font.
const metric_scale = 1.4;
/// Each frame on a per-frame chart is this far apart, in points.
const points_per_frame = 2;
/// The live numbers and list average this many frames, so they don't flicker.
const averaged_frames = 60;
const line_thickness = 1.5;

pub const Fonts = struct {
    code: *const kit.Font,
    bold: *const kit.Font,
};

pub const ProfilerOverlay = struct {
    /// The frame under the mouse on a per-frame chart, as frames back from the newest.
    picked_age: ?usize = null,

    const Layout = struct {
        metrics: [6]kit.Rect,
        frame: kit.Rect,
        slowest: kit.Rect,
        gpu: kit.Rect,
        gpu_work: kit.Rect,
        cpu: kit.Rect,
        memory: kit.Rect,

        fn cards(self: *const Layout) [12]kit.Rect {
            return self.metrics ++ [_]kit.Rect{ self.frame, self.slowest, self.gpu, self.gpu_work, self.cpu, self.memory };
        }
    };

    fn layOut(area: kit.Rect, fonts: Fonts) Layout {
        const shown_width = @min(panel_width, area.width - 2 * margin);
        const inner: kit.Rect = .{ .x = area.x + area.width - margin - shown_width, .y = area.y + margin, .width = shown_width, .height = area.height - 2 * margin };
        const line_height = fonts.code.line_height_in_points;
        const metric_height = 2 * padding + line_height * metric_scale + line_height;
        const metric_width = (inner.width - 5 * gap) / 6;
        var layout: Layout = undefined;
        for (&layout.metrics, 0..) |*metric, index| {
            metric.* = .{ .x = inner.x + @as(f32, @floatFromInt(index)) * (metric_width + gap), .y = inner.y, .width = metric_width, .height = metric_height };
        }
        const grid_top = inner.y + metric_height + gap;
        const column_width = (inner.width - gap) / 2;
        const row_height = @max(4 * line_height, @min(chart_height, (inner.y + inner.height - grid_top - 2 * gap) / 3));
        const cell = struct {
            fn at(left: f32, top: f32, width: f32, height: f32, column: f32, row: f32) kit.Rect {
                return .{ .x = left + column * (width + gap), .y = top + row * (height + gap), .width = width, .height = height };
            }
        }.at;
        layout.frame = cell(inner.x, grid_top, column_width, row_height, 0, 0);
        layout.slowest = cell(inner.x, grid_top, column_width, row_height, 1, 0);
        layout.gpu = cell(inner.x, grid_top, column_width, row_height, 0, 1);
        layout.gpu_work = cell(inner.x, grid_top, column_width, row_height, 1, 1);
        layout.cpu = cell(inner.x, grid_top, column_width, row_height, 0, 2);
        layout.memory = cell(inner.x, grid_top, column_width, row_height, 1, 2);
        return layout;
    }

    /// Whether the mouse is over a card: then it's the overlay's, not the editor's.
    pub fn hasMouse(area: kit.Rect, fonts: Fonts, mouse: kit.Mouse) bool {
        if (!mouse.is_in_window) return false;
        const layout = layOut(area, fonts);
        for (layout.cards()) |card| if (mouse.isOver(card)) return true;
        return false;
    }

    pub fn draw(self: *ProfilerOverlay, renderer: *kit.Renderer, fonts: Fonts, area: kit.Rect, mouse: kit.Mouse, display_refresh_rate: f32) void {
        // What the editor drew, before the overlay adds its own.
        profiler.noteDrawCounts(renderer.drawCounts());
        const layout = layOut(area, fonts);
        for (layout.cards()) |card| drawCard(renderer, card);

        const frame_count = profiler.frameCount();
        if (frame_count == 0) return;
        const plot_frame = framePlotArea(layout.frame, fonts);
        const shown_frames = @min(frame_count, framesThatFit(plot_frame));

        // The mouse over any per-frame chart picks a frame; a click there pauses.
        self.picked_age = null;
        for ([_]kit.Rect{ plot_frame, plotArea(layout.gpu, fonts), plotArea(layout.gpu_work, fonts) }) |plot| {
            if (!mouse.is_in_window or !mouse.isOver(plot)) continue;
            const from_right = plot.x + plot.width - mouse.x_in_points;
            const age: usize = @intFromFloat(@max(0, @round(from_right / points_per_frame)));
            if (age < @min(frame_count, framesThatFit(plot))) self.picked_age = age;
            if (mouse.left_button_was_pressed) profiler.paused = !profiler.paused;
        }

        self.drawMetrics(renderer, fonts, layout.metrics);
        self.drawFrameChart(renderer, fonts, layout.frame, shown_frames, display_refresh_rate);
        self.drawSlowest(renderer, fonts, layout.slowest);
        self.drawGpuChart(renderer, fonts, layout.gpu);
        self.drawGpuWorkChart(renderer, fonts, layout.gpu_work);
        drawCpuChart(renderer, fonts, layout.cpu);
        drawMemoryChart(renderer, fonts, layout.memory);
    }

    fn drawMetrics(self: *const ProfilerOverlay, renderer: *kit.Renderer, fonts: Fonts, cards: [6]kit.Rect) void {
        _ = self;
        var buffers: [6][32]u8 = undefined;
        const newest_sample: ?*const profiler.Sample = if (profiler.sampleCount() > 0) profiler.sampleAt(0) else null;
        const averages = recentAverages();
        const values = [6][]const u8{
            if (newest_sample) |sample| print(&buffers[0], "{d:.0}", .{sample.frames_per_second}) else "-",
            formatMilliseconds(&buffers[1], averages.work_ns),
            if (averages.gpu_ns) |gpu| formatMilliseconds(&buffers[2], gpu) else "-",
            if (newest_sample) |sample| print(&buffers[3], "{d:.0}%", .{sample.cpu_percent}) else "-",
            if (newest_sample) |sample| formatBytes(&buffers[4], sample.memory_bytes) else "-",
            formatCount(&buffers[5], profiler.frameAt(0).draw_counts.glyphs),
        };
        const labels = [6][]const u8{ "fps", "frame", "gpu", "cpu", "memory", "glyphs" };
        const line_height = fonts.code.line_height_in_points;
        for (cards, values, labels) |card, value, label| {
            renderer.setClip(card);
            renderer.drawTextScaled(fonts.bold, value, card.x + padding, card.y + padding, metric_scale, theme.text);
            renderer.drawText(fonts.code, label, card.x + padding, card.y + padding + line_height * metric_scale, theme.annotation);
        }
        renderer.setClip(null);
    }

    fn drawFrameChart(self: *const ProfilerOverlay, renderer: *kit.Renderer, fonts: Fonts, card: kit.Rect, shown: usize, display_refresh_rate: f32) void {
        renderer.setClip(card);
        defer renderer.setClip(null);
        const plot = framePlotArea(card, fonts);
        const entries = profiler.allEntries();

        // The scale: the highest line, with room above it.
        var highest: f32 = 0;
        for (0..shown) |age| {
            const frame = profiler.frameAt(age);
            highest = @max(highest, milliseconds(frame.work_ns));
            for (profiler.totalsAt(age), entries) |total, entry| {
                if (charted(entry)) highest = @max(highest, milliseconds(total));
            }
        }
        const top = niceCeiling(highest * 1.15);

        // The header: what each line is, in its colour.
        _ = frameHeader(renderer, fonts, card);

        const budget = 1000 / display_refresh_rate;
        if (budget < top) drawDashedLevel(renderer, plot, budget / top, theme.profiler_budget_line);
        drawScaleLabel(renderer, fonts, plot, top, "ms");

        var values: [profiler.history_length]f32 = undefined;
        for (entries, 0..) |entry, id| {
            if (!charted(entry)) continue;
            for (values[0..shown], 0..) |*value, age| value.* = milliseconds(profiler.totalsAt(age)[id]);
            drawSeries(renderer, plot, values[0..shown], top, seriesColor(id));
        }
        for (values[0..shown], 0..) |*value, age| value.* = milliseconds(profiler.frameAt(age).work_ns);
        drawSeries(renderer, plot, values[0..shown], top, theme.profiler_work_line);
        self.drawPickedFrame(renderer, plot, shown);
    }

    fn drawSlowest(self: *const ProfilerOverlay, renderer: *kit.Renderer, fonts: Fonts, card: kit.Rect) void {
        renderer.setClip(card);
        defer renderer.setClip(null);
        const picked = self.pickedFrame();
        var header = Header.start(renderer, fonts, card, "slowest");
        var buffer: [48]u8 = undefined;
        if (picked) |age| header.addRight(print(&buffer, "frame {d}", .{profiler.frameAt(age).number}), theme.annotation);

        // Each zone's self time (and calls): in the picked frame, or averaged lately.
        const entries = profiler.allEntries();
        var self_ns: [profiler.max_entries]f32 = @splat(0);
        var calls: [profiler.max_entries]f32 = @splat(0);
        const ages = if (picked) |age| [2]usize{ age, age + 1 } else [2]usize{ 0, @min(averaged_frames, profiler.frameCount()) };
        const frame_span: f32 = @floatFromInt(ages[1] - ages[0]);
        for (ages[0]..ages[1]) |age| {
            for (profiler.selfTimesAt(age), profiler.callsAt(age), 0..) |time, count, id| {
                self_ns[id] += @as(f32, @floatFromInt(time)) / frame_span;
                calls[id] += @as(f32, @floatFromInt(count)) / frame_span;
            }
        }
        var order: [profiler.max_entries]u16 = undefined;
        var order_count: usize = 0;
        for (entries, 0..) |entry, id| {
            if (entry.kind != .zone or calls[id] == 0) continue;
            order[order_count] = @intCast(id);
            order_count += 1;
        }
        std.mem.sort(u16, order[0..order_count], &self_ns, struct {
            fn slower(times: *const [profiler.max_entries]f32, a: u16, b: u16) bool {
                return times[a] > times[b];
            }
        }.slower);

        const line_height = fonts.code.line_height_in_points;
        const character_width = fonts.code.measureLineWidth("m");
        const time_right = card.x + card.width - padding;
        const calls_right = time_right - 8 * character_width;
        var y = card.y + padding + line_height + 6;
        for (order[0..order_count]) |id| {
            if (y + line_height > card.y + card.height - padding) break;
            var time_buffer: [16]u8 = undefined;
            var calls_buffer: [16]u8 = undefined;
            const time = formatMilliseconds(&time_buffer, self_ns[id]);
            const count = print(&calls_buffer, "x{d:.0}", .{calls[id]});
            // Long names are cut short before the count.
            const name = entries[id].name;
            const name_room = calls_right - fonts.code.measureLineWidth(count) - 12 - (card.x + padding);
            const fitting: usize = @intFromFloat(@max(0, name_room / character_width));
            renderer.drawText(fonts.code, name[0..@min(name.len, fitting)], card.x + padding, y, theme.text);
            renderer.drawText(fonts.code, count, calls_right - fonts.code.measureLineWidth(count), y, theme.annotation);
            renderer.drawText(fonts.code, time, time_right - fonts.code.measureLineWidth(time), y, theme.text);
            y += line_height;
        }
    }

    fn drawGpuChart(self: *const ProfilerOverlay, renderer: *kit.Renderer, fonts: Fonts, card: kit.Rect) void {
        renderer.setClip(card);
        defer renderer.setClip(null);
        const plot = plotArea(card, fonts);
        const shown = @min(profiler.frameCount(), framesThatFit(plot));
        var header = Header.start(renderer, fonts, card, "gpu");
        var buffer: [16]u8 = undefined;
        if (profiler.sampleCount() > 0) header.addRight(print(&buffer, "{d:.0}%", .{profiler.sampleAt(0).gpu_percent}), theme.text);

        // Frames the GPU hasn't finished yet keep the line level.
        var values: [profiler.history_length]f32 = undefined;
        var highest: f32 = 0;
        var last_known: f32 = 0;
        var age = shown;
        while (age > 0) {
            age -= 1;
            const gpu_ns = profiler.frameAt(age).gpu_ns;
            if (gpu_ns != profiler.unknown_gpu_time) last_known = milliseconds(gpu_ns);
            values[age] = last_known;
            highest = @max(highest, last_known);
        }
        const top = niceCeiling(highest * 1.15);
        drawScaleLabel(renderer, fonts, plot, top, "ms");
        drawSeries(renderer, plot, values[0..shown], top, theme.profiler_series[2]);
        self.drawPickedFrame(renderer, plot, shown);
    }

    fn drawGpuWorkChart(self: *const ProfilerOverlay, renderer: *kit.Renderer, fonts: Fonts, card: kit.Rect) void {
        renderer.setClip(card);
        defer renderer.setClip(null);
        const plot = plotArea(card, fonts);
        const shown = @min(profiler.frameCount(), framesThatFit(plot));
        const counts = profiler.frameAt(self.pickedFrame() orelse 0).draw_counts;
        var header = Header.start(renderer, fonts, card, "gpu work");
        var buffers: [4][24]u8 = undefined;
        header.add(print(&buffers[0], "glyphs {s}", .{formatCount(&buffers[3], counts.glyphs)}), theme.profiler_series[0]);
        header.add(print(&buffers[1], "rects {s}", .{formatCount(&buffers[3], counts.rects)}), theme.profiler_series[1]);
        header.add(print(&buffers[2], "lines {s}", .{formatCount(&buffers[3], counts.lines)}), theme.profiler_series[2]);
        header.add(print(&buffers[3], "batches {d}", .{counts.batches}), theme.annotation);

        var highest: f32 = 0;
        for (0..shown) |age| {
            const frame_counts = profiler.frameAt(age).draw_counts;
            highest = @max(highest, @as(f32, @floatFromInt(@max(frame_counts.glyphs, frame_counts.rects, frame_counts.lines))));
        }
        const top = niceCeiling(highest * 1.15);
        drawScaleLabel(renderer, fonts, plot, top, "");
        var values: [profiler.history_length]f32 = undefined;
        inline for (.{ "glyphs", "rects", "lines" }, 0..) |field, index| {
            for (values[0..shown], 0..) |*value, age| value.* = @floatFromInt(@field(profiler.frameAt(age).draw_counts, field));
            drawSeries(renderer, plot, values[0..shown], top, theme.profiler_series[index]);
        }
        self.drawPickedFrame(renderer, plot, shown);
    }

    /// The picked frame: under the mouse, if a frame's there.
    fn pickedFrame(self: *const ProfilerOverlay) ?usize {
        const age = self.picked_age orelse return null;
        return if (age < profiler.frameCount()) age else null;
    }

    fn drawPickedFrame(self: *const ProfilerOverlay, renderer: *kit.Renderer, plot: kit.Rect, shown: usize) void {
        const age = self.pickedFrame() orelse return;
        if (age >= shown) return;
        const x = plot.x + plot.width - @as(f32, @floatFromInt(age)) * points_per_frame;
        renderer.drawRect(.{ .x = x, .y = plot.y, .width = 1, .height = plot.height }, .{ .fill_color = theme.annotation });
    }
};

fn drawCpuChart(renderer: *kit.Renderer, fonts: Fonts, card: kit.Rect) void {
    renderer.setClip(card);
    defer renderer.setClip(null);
    const plot = plotArea(card, fonts);
    const shown = profiler.sampleCount();
    var header = Header.start(renderer, fonts, card, "cpu");
    if (shown == 0) return;
    var buffer: [16]u8 = undefined;
    header.addRight(print(&buffer, "{d:.0}%", .{profiler.sampleAt(0).cpu_percent}), theme.text);
    var values: [profiler.sample_history_length]f32 = undefined;
    var highest: f32 = 0;
    for (values[0..shown], 0..) |*value, age| {
        value.* = profiler.sampleAt(age).cpu_percent;
        highest = @max(highest, value.*);
    }
    const top = @max(10, niceCeiling(highest * 1.15));
    drawScaleLabel(renderer, fonts, plot, top, "%");
    drawSamples(renderer, plot, values[0..shown], 0, top, theme.profiler_series[0]);
}

fn drawMemoryChart(renderer: *kit.Renderer, fonts: Fonts, card: kit.Rect) void {
    renderer.setClip(card);
    defer renderer.setClip(null);
    const plot = plotArea(card, fonts);
    const shown = profiler.sampleCount();
    var header = Header.start(renderer, fonts, card, "memory");
    if (shown == 0) return;
    const newest = profiler.sampleAt(0).memory_bytes;
    const oldest = profiler.sampleAt(shown - 1).memory_bytes;
    var buffers: [2][24]u8 = undefined;
    // How much it changed over the chart's span, then how much it is now.
    header.addRight(formatBytes(&buffers[0], newest), theme.text);
    if (newest != oldest) {
        const grew = newest > oldest;
        const change = formatBytes(&buffers[1], if (grew) newest - oldest else oldest - newest);
        var signed_buffer: [26]u8 = undefined;
        header.addRight(print(&signed_buffer, "{s}{s}", .{ if (grew) "+" else "-", change }), if (grew) theme.profiler_increase else theme.profiler_decrease);
    }
    // Memory moves little, so the chart spans just its range (with some room), not from 0.
    var values: [profiler.sample_history_length]f32 = undefined;
    var lowest: f32 = std.math.floatMax(f32);
    var highest: f32 = 0;
    for (values[0..shown], 0..) |*value, age| {
        value.* = @as(f32, @floatFromInt(profiler.sampleAt(age).memory_bytes)) / (1024 * 1024);
        lowest = @min(lowest, value.*);
        highest = @max(highest, value.*);
    }
    const room = @max(1, (highest - lowest) * 0.2);
    drawScaleLabel(renderer, fonts, plot, highest + room, "MB");
    drawSamples(renderer, plot, values[0..shown], @max(0, lowest - room), highest + room, theme.profiler_series[3]);
}

// ---- Drawing pieces ----

fn drawCard(renderer: *kit.Renderer, card: kit.Rect) void {
    renderer.drawRect(card, .{ .fill_color = theme.profiler_card_background, .border_color = theme.profiler_card_border, .border_width = 1 });
}

/// A card's title on the left, then names in their colours after it; values from the right.
/// Names that don't fit on the line go on to the next, lined up after the title.
/// Without a renderer it only measures (for where the chart goes).
const Header = struct {
    renderer: ?*kit.Renderer,
    font: *const kit.Font,
    /// Where names start, after the title.
    names_left: f32,
    x: f32,
    right: f32,
    y: f32,

    fn start(renderer: ?*kit.Renderer, fonts: Fonts, card: kit.Rect, title: []const u8) Header {
        const y = card.y + padding;
        if (renderer) |to| to.drawText(fonts.code, title, card.x + padding, y, theme.annotation);
        const names_left = card.x + padding + fonts.code.measureLineWidth(title) + 16;
        return .{ .renderer = renderer, .font = fonts.code, .names_left = names_left, .x = names_left, .right = card.x + card.width - padding, .y = y };
    }

    fn add(self: *Header, text: []const u8, color: kit.Color) void {
        const width = self.font.measureLineWidth(text);
        if (self.x > self.names_left and self.x + width > self.right) {
            self.x = self.names_left;
            self.y += self.font.line_height_in_points;
        }
        if (self.renderer) |to| to.drawText(self.font, text, self.x, self.y, color);
        self.x += width + 12;
    }

    fn addRight(self: *Header, text: []const u8, color: kit.Color) void {
        self.right -= self.font.measureLineWidth(text);
        if (self.renderer) |to| to.drawText(self.font, text, self.right, self.y, color);
        self.right -= 12;
    }

    /// Where the header ends: the chart goes below it.
    fn bottom(self: *const Header) f32 {
        return self.y + self.font.line_height_in_points;
    }
};

/// The frame chart's header: the pause sign while paused, then each line's name.
fn frameHeader(renderer: ?*kit.Renderer, fonts: Fonts, card: kit.Rect) Header {
    var header = Header.start(renderer, fonts, card, "frame");
    if (profiler.paused) {
        const icon_size = kit.IconSize.small.points();
        if (renderer) |to| kit.drawIcon(to, .pause, header.x, header.y + (fonts.code.line_height_in_points - icon_size) / 2, .small, theme.text);
        header.x += icon_size + 8;
    }
    header.add("work", theme.profiler_work_line);
    for (profiler.allEntries(), 0..) |entry, id| if (charted(entry)) header.add(entry.name, seriesColor(id));
    return header;
}

/// Where a card's chart goes: below its header (one line of it, if not said).
fn plotArea(card: kit.Rect, fonts: Fonts) kit.Rect {
    return plotBelow(card, card.y + padding + fonts.code.line_height_in_points);
}

fn plotBelow(card: kit.Rect, header_bottom: f32) kit.Rect {
    const top = header_bottom + 8;
    return .{ .x = card.x + padding, .y = top, .width = card.width - 2 * padding, .height = @max(1, card.y + card.height - padding - top) };
}

fn framePlotArea(card: kit.Rect, fonts: Fonts) kit.Rect {
    return plotBelow(card, frameHeader(null, fonts, card).bottom());
}

fn framesThatFit(plot: kit.Rect) usize {
    return @min(profiler.history_length, @as(usize, @intFromFloat(plot.width / points_per_frame)) + 1);
}

/// One line through `values` (newest first), each `points_per_frame` apart from the
/// right edge, scaled so `top` is the plot's top.
fn drawSeries(renderer: *kit.Renderer, plot: kit.Rect, values: []const f32, top: f32, color: kit.Color) void {
    if (values.len < 2) return;
    var previous_x = plot.x + plot.width;
    var previous_y = levelY(plot, values[0], 0, top);
    for (values[1..], 1..) |value, age| {
        const x = plot.x + plot.width - @as(f32, @floatFromInt(age)) * points_per_frame;
        const y = levelY(plot, value, 0, top);
        renderer.drawLine(previous_x, previous_y, x, y, line_thickness, color);
        previous_x = x;
        previous_y = y;
    }
}

/// Like `drawSeries`, but spread over the plot's whole width (for the five-minute charts),
/// scaled from `bottom` to `top`.
fn drawSamples(renderer: *kit.Renderer, plot: kit.Rect, values: []const f32, bottom: f32, top: f32, color: kit.Color) void {
    if (values.len < 2) return;
    const step = plot.width / @as(f32, profiler.sample_history_length - 1);
    var previous_x = plot.x + plot.width;
    var previous_y = levelY(plot, values[0], bottom, top);
    for (values[1..], 1..) |value, age| {
        const x = plot.x + plot.width - @as(f32, @floatFromInt(age)) * step;
        const y = levelY(plot, value, bottom, top);
        renderer.drawLine(previous_x, previous_y, x, y, line_thickness, color);
        previous_x = x;
        previous_y = y;
    }
}

fn levelY(plot: kit.Rect, value: f32, bottom: f32, top: f32) f32 {
    const fraction = std.math.clamp((value - bottom) / @max(top - bottom, 1e-6), 0, 1);
    return plot.y + plot.height - fraction * plot.height;
}

/// A dashed line across the plot, `fraction` of the way up.
fn drawDashedLevel(renderer: *kit.Renderer, plot: kit.Rect, fraction: f32, color: kit.Color) void {
    const y = plot.y + plot.height - fraction * plot.height;
    var x = plot.x;
    while (x < plot.x + plot.width) : (x += 8) {
        renderer.drawLine(x, y, @min(x + 4, plot.x + plot.width), y, 1, color);
    }
}

/// The value at the plot's top, faintly, in its top right corner.
fn drawScaleLabel(renderer: *kit.Renderer, fonts: Fonts, plot: kit.Rect, top: f32, unit: []const u8) void {
    var buffer: [24]u8 = undefined;
    const text = if (unit.len == 0) formatCount(&buffer, @intFromFloat(top)) else print(&buffer, "{d} {s}", .{ trimmed(top), unit });
    const width = fonts.code.measureLineWidth(text);
    renderer.drawText(fonts.code, text, plot.x + plot.width - width, plot.y, theme.line_number);
}

// ---- Numbers ----

/// Sections get a line on the frame chart, except waiting for the display (that's idle
/// time, and would flatten the rest) and the overlay itself.
fn charted(entry: profiler.Entry) bool {
    return entry.kind == .section and !std.mem.eql(u8, entry.name, "waiting") and !std.mem.eql(u8, entry.name, "overlay");
}

fn seriesColor(id: usize) kit.Color {
    return theme.profiler_series[id % theme.profiler_series.len];
}

fn milliseconds(nanoseconds: u32) f32 {
    return @as(f32, @floatFromInt(nanoseconds)) / std.time.ns_per_ms;
}

/// The work and GPU time, averaged over recent frames.
fn recentAverages() struct { work_ns: f32, gpu_ns: ?f32 } {
    const count = @min(averaged_frames, profiler.frameCount());
    var work: f32 = 0;
    var gpu: f32 = 0;
    var gpu_count: f32 = 0;
    for (0..count) |age| {
        const frame = profiler.frameAt(age);
        work += @floatFromInt(frame.work_ns);
        if (frame.gpu_ns != profiler.unknown_gpu_time) {
            gpu += @floatFromInt(frame.gpu_ns);
            gpu_count += 1;
        }
    }
    return .{ .work_ns = work / @as(f32, @floatFromInt(@max(count, 1))), .gpu_ns = if (gpu_count > 0) gpu / gpu_count else null };
}

/// A round number at or above `value` (1, 2 or 5 times a power of ten), for a chart's top.
fn niceCeiling(value: f32) f32 {
    if (value <= 0) return 1;
    const power = std.math.pow(f32, 10, @floor(std.math.log10(value)));
    for ([_]f32{ 1, 2, 5, 10 }) |step| if (value <= step * power) return step * power;
    return 10 * power;
}

fn trimmed(value: f32) f32 {
    return if (value >= 1) @round(value) else @round(value * 100) / 100;
}

fn print(buffer: []u8, comptime format: []const u8, arguments: anytype) []const u8 {
    return std.fmt.bufPrint(buffer, format, arguments) catch "?";
}

fn formatMilliseconds(buffer: []u8, nanoseconds: f32) []const u8 {
    const ms = nanoseconds / std.time.ns_per_ms;
    return if (ms < 10) print(buffer, "{d:.2} ms", .{ms}) else print(buffer, "{d:.1} ms", .{ms});
}

fn formatCount(buffer: []u8, count: u32) []const u8 {
    if (count < 1000) return print(buffer, "{d}", .{count});
    return print(buffer, "{d:.1}k", .{@as(f32, @floatFromInt(count)) / 1000});
}

fn formatBytes(buffer: []u8, bytes: u64) []const u8 {
    const megabytes = @as(f64, @floatFromInt(bytes)) / (1024 * 1024);
    if (megabytes < 10) return print(buffer, "{d:.1} MB", .{megabytes});
    return print(buffer, "{d:.0} MB", .{megabytes});
}

test "nice ceilings" {
    try std.testing.expectEqual(@as(f32, 5), niceCeiling(4.1));
    try std.testing.expectEqual(@as(f32, 0.2), niceCeiling(0.13));
    try std.testing.expectEqual(@as(f32, 100), niceCeiling(87));
}
