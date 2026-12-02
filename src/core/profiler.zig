//! The profiler: where each frame's time goes, read straight off the CPU's tick counter.
//!
//! Mark a big chunk of work as a section (it gets its own line on the frame chart), or a
//! function as a zone (it shows in the list of what's slowest):
//!
//!     const section = profiler.section("drawing");
//!     defer section.end();
//!
//!     const zone = profiler.zone(@src());   // named after the function: "text_view.drawRow"
//!     defer zone.end();
//!
//! Only Debug builds have it (zig build -Dprofiling=true or false to choose). Without it,
//! `enabled` is false and all of this compiles to nothing.
//!
//! Each frame keeps, for every section and zone, its total time (counted once however
//! deeply it calls itself), its self time (less what's marked inside it), and how many
//! times it ran. The last `history_length` frames are kept, and every half second the
//! process's CPU, memory and GPU use, for the last five minutes. Only the main thread is
//! timed: zones on other threads are ignored.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");
const build_options = @import("build_options");

pub const enabled = build_options.profiling;

// ---- The clock ----

/// The CPU's tick counter, read directly: about 10 ns to read, and on Apple's M4 one tick
/// is one nanosecond. On ARM it's the virtual timer register (`cntvct_el0`), with `isb`
/// first so the CPU can't read it early (out of order) and blur the edges of what's timed.
/// On x86 it's `rdtsc`.
pub inline fn ticks() u64 {
    switch (builtin.cpu.arch) {
        .aarch64 => return asm volatile ("isb\nmrs %[ticks], cntvct_el0"
            : [ticks] "=r" (-> u64),
            :
            : .{ .memory = true }),
        .x86_64 => {
            var low: u32 = undefined;
            var high: u32 = undefined;
            asm volatile ("lfence\nrdtsc"
                : [low] "={eax}" (low),
                  [high] "={edx}" (high),
                :
                : .{ .memory = true });
            return (@as(u64, high) << 32) | low;
        },
        else => return c.SDL_GetTicksNS(),
    }
}

/// Set by `init`: how many nanoseconds one tick is.
var nanoseconds_per_tick: f64 = 1;

pub fn ticksToNanoseconds(tick_count: u64) u64 {
    return @intFromFloat(@as(f64, @floatFromInt(tick_count)) * nanoseconds_per_tick);
}

fn ticksPerSecond() f64 {
    switch (builtin.cpu.arch) {
        .aarch64 => {
            // The timer says how fast it runs.
            const frequency = asm volatile ("mrs %[frequency], cntfrq_el0"
                : [frequency] "=r" (-> u64),
            );
            return @floatFromInt(frequency);
        },
        .x86_64 => {
            // rdtsc doesn't say, so time it against SDL's clock for a moment.
            const start_ns = c.SDL_GetTicksNS();
            const start = ticks();
            c.SDL_DelayNS(20 * std.time.ns_per_ms);
            const elapsed_ticks: f64 = @floatFromInt(ticks() - start);
            const elapsed_ns: f64 = @floatFromInt(c.SDL_GetTicksNS() - start_ns);
            return elapsed_ticks / elapsed_ns * std.time.ns_per_s;
        },
        else => return std.time.ns_per_s,
    }
}

// ---- Sections and zones ----

/// Whether an `Entry` is a section (a line on the frame chart) or a zone (a function,
/// in the list of what's slowest).
pub const Kind = enum { section, zone };

/// One named section or zone the profiler times: registered the first time it runs and
/// kept for the whole run, at most `max_entries` of them (`allEntries` lists them). Its
/// number indexes each frame's times.
pub const Entry = struct {
    name: []const u8,
    kind: Kind,
};

pub const max_entries = 128;
var entries: [max_entries]Entry = undefined;
var entry_count: u16 = 0;

const unregistered = std.math.maxInt(u16);
/// When `max_entries` are taken: further ones aren't timed.
const no_room = unregistered - 1;

/// What `section` and `zone` hand back: `end` it (with `defer`) where the work ends.
pub const Scope = if (enabled) struct {
    active: bool,

    pub inline fn end(self: Scope) void {
        if (self.active) close();
    }
} else struct {
    pub inline fn end(_: Scope) void {}
};

/// Times a big chunk of work, named `name`. Each section is a line on the frame chart.
pub inline fn section(comptime name: []const u8) Scope {
    return open(name, .section);
}

/// Times the function it's in: `profiler.zone(@src())`. Named after its file and
/// function ("text_view.drawRow"), it shows in the list of what's slowest.
pub inline fn zone(comptime source: std.builtin.SourceLocation) Scope {
    return open(comptime zoneName(source), .zone);
}

fn zoneName(comptime source: std.builtin.SourceLocation) []const u8 {
    const file = source.file;
    const slash = if (std.mem.lastIndexOfScalar(u8, file, '/')) |at| at + 1 else 0;
    const stem = if (std.mem.endsWith(u8, file, ".zig")) file[slash .. file.len - 4] else file[slash..];
    return stem ++ "." ++ source.fn_name;
}

/// Each section or zone's number, looked up once (the first time it runs) and then
/// kept here: one of these per name. (The struct must mention `name` and `kind`: a
/// struct that captures nothing is the same type for every name.)
fn Slot(comptime name: []const u8, comptime kind: Kind) type {
    return struct {
        const slot_name = name;
        const slot_kind = kind;
        var id: u16 = unregistered;
    };
}

/// The main thread's flag is set by `init`; every other thread's stays false.
threadlocal var on_main_thread = false;

inline fn open(comptime name: []const u8, comptime kind: Kind) Scope {
    if (!enabled) return .{};
    if (!on_main_thread) return .{ .active = false };
    const slot = &Slot(name, kind).id;
    if (slot.* == unregistered) slot.* = register(name, kind);
    if (slot.* == no_room or depth == max_depth) return .{ .active = false };
    push(slot.*);
    return .{ .active = true };
}

fn register(name: []const u8, kind: Kind) u16 {
    for (entries[0..entry_count], 0..) |entry, id| {
        if (entry.kind == kind and std.mem.eql(u8, entry.name, name)) return @intCast(id);
    }
    if (entry_count == max_entries) return no_room;
    entries[entry_count] = .{ .name = name, .kind = kind };
    entry_count += 1;
    return entry_count - 1;
}

/// The sections and zones open right now, innermost last.
const Open = struct {
    id: u16,
    start: u64,
    /// Time spent in sections and zones inside this one, so far.
    inner_ticks: u64,
    /// False when it's inside itself (recursion): only the outermost one adds to its total.
    outermost: bool,
};
const max_depth = 64;
var open_stack: [max_depth]Open = undefined;
var depth: usize = 0;
var open_counts: [max_entries]u16 = @splat(0);

/// This frame so far, in ticks.
var current_total: [max_entries]u64 = @splat(0);
var current_self: [max_entries]u64 = @splat(0);
var current_calls: [max_entries]u32 = @splat(0);

inline fn push(id: u16) void {
    const outermost = open_counts[id] == 0;
    open_counts[id] += 1;
    open_stack[depth] = .{ .id = id, .start = 0, .inner_ticks = 0, .outermost = outermost };
    depth += 1;
    // Read last, so the bookkeeping above isn't counted.
    open_stack[depth - 1].start = ticks();
}

inline fn close() void {
    const now = ticks();
    depth -= 1;
    const closing = open_stack[depth];
    const elapsed = now -% closing.start;
    open_counts[closing.id] -= 1;
    current_self[closing.id] += elapsed -| closing.inner_ticks;
    current_calls[closing.id] += 1;
    if (closing.outermost) current_total[closing.id] += elapsed;
    if (depth > 0) open_stack[depth - 1].inner_ticks += elapsed;
}

// ---- Frames ----

/// What the renderer sent to the GPU in a frame. Every shape is one rect to the GPU.
pub const DrawCounts = struct {
    /// Letters (and images): rects showing part of a texture.
    glyphs: u32 = 0,
    /// Plain rects (backgrounds, cursors, boxes).
    rects: u32 = 0,
    /// Lines (curves are made of these, as are icons and charts).
    lines: u32 = 0,
    /// Everything else: ribbons, gradients.
    other: u32 = 0,
    /// Draw calls: a new one each time the texture or clip changes.
    batches: u32 = 0,
};

pub const unknown_gpu_time = std.math.maxInt(u32);

/// What the profiler kept about one frame: its number, how long it took in all and
/// working, the GPU's time, and what was drawn. The last `history_length` are kept
/// (`frameAt`); each section and zone's times for the frame are kept beside them.
pub const Frame = struct {
    number: u64,
    /// From the end of the frame before to the end of this one: everything, waiting included.
    total_ns: u32,
    /// The time spent working: the total less waiting for the display and drawing the overlay.
    work_ns: u32,
    /// How long the GPU took over it (`unknown_gpu_time` until it's done).
    gpu_ns: u32,
    draw_counts: DrawCounts,
};

/// How many frames are kept: over four seconds at 120 a second.
pub const history_length = 512;
var frames: [history_length]Frame = undefined;
var entry_total_ns: [history_length][max_entries]u32 = undefined;
var entry_self_ns: [history_length][max_entries]u32 = undefined;
var entry_calls: [history_length][max_entries]u16 = undefined;
/// How many frames have been kept so far.
var frames_kept: u64 = 0;
var frame_start: u64 = 0;
var current_draw_counts: DrawCounts = .{};
var draw_counts_noted = false;

/// While true, frames aren't kept, so what's shown holds still to be looked at.
pub var paused = false;

/// Call once, on the main thread, before the first frame. `gpu_device` is for letting go
/// of the GPU's frame fences.
pub fn init(gpu_device: *c.SDL_GPUDevice) void {
    if (!enabled) return;
    on_main_thread = true;
    nanoseconds_per_tick = std.time.ns_per_s / ticksPerSecond();
    device = gpu_device;
    frame_start = ticks();
    last_sample_ticks = frame_start;
    var footprint: u64 = 0;
    _ = c.core_process_usage(&last_cpu_ns, &footprint);
}

/// What the renderer sent to the GPU this frame. The first call each frame counts, so the
/// overlay notes them before it draws itself.
pub fn noteDrawCounts(counts: DrawCounts) void {
    if (!enabled or draw_counts_noted) return;
    current_draw_counts = counts;
    draw_counts_noted = true;
}

/// Ends this frame and starts the next. Call once a frame, after handing it to the GPU.
pub fn nextFrame() void {
    if (!enabled) return;
    const now = ticks();
    const total = now -% frame_start;
    const waiting = totalOf("waiting");
    const overlay = totalOf("overlay");
    frames_since_sample += 1;
    if (!paused) {
        const slot = frames_kept % history_length;
        frames[slot] = .{
            .number = frames_kept,
            .total_ns = nanoseconds32(total),
            .work_ns = nanoseconds32(total -| waiting -| overlay),
            .gpu_ns = unknown_gpu_time,
            .draw_counts = current_draw_counts,
        };
        for (0..entry_count) |id| {
            entry_total_ns[slot][id] = nanoseconds32(current_total[id]);
            entry_self_ns[slot][id] = nanoseconds32(current_self[id]);
            entry_calls[slot][id] = @intCast(@min(current_calls[id], std.math.maxInt(u16)));
        }
        frames_kept += 1;
    }
    @memset(current_total[0..entry_count], 0);
    @memset(current_self[0..entry_count], 0);
    @memset(current_calls[0..entry_count], 0);
    // Anything still open (the frame ended inside it) starts again from here.
    for (open_stack[0..depth]) |*still_open| {
        still_open.start = now;
        still_open.inner_ticks = 0;
    }
    current_draw_counts = .{};
    draw_counts_noted = false;
    frame_start = now;
    if (ticksToNanoseconds(now -% last_sample_ticks) >= sample_interval_ns) takeSample(now);
}

fn totalOf(comptime name: []const u8) u64 {
    const id = Slot(name, .section).id;
    return if (id < entry_count) current_total[id] else 0;
}

fn nanoseconds32(tick_count: u64) u32 {
    return @intCast(@min(ticksToNanoseconds(tick_count), std.math.maxInt(u32) - 1));
}

/// The sections and zones seen so far, by number.
pub fn allEntries() []const Entry {
    return entries[0..entry_count];
}

/// How many frames there are to look at (up to `history_length`).
pub fn frameCount() usize {
    return @intCast(@min(frames_kept, history_length));
}

/// A kept frame: 0 is the newest.
pub fn frameAt(age: usize) *const Frame {
    return &frames[slotOf(age)];
}

/// Each entry's total time, self time and run count in a kept frame (0 is the newest),
/// indexed by entry number.
pub fn totalsAt(age: usize) []const u32 {
    return entry_total_ns[slotOf(age)][0..entry_count];
}

pub fn selfTimesAt(age: usize) []const u32 {
    return entry_self_ns[slotOf(age)][0..entry_count];
}

pub fn callsAt(age: usize) []const u16 {
    return entry_calls[slotOf(age)][0..entry_count];
}

fn slotOf(age: usize) usize {
    return @intCast((frames_kept - 1 - age) % history_length);
}

// ---- The GPU ----

var device: ?*c.SDL_GPUDevice = null;

/// Frames handed to the GPU whose time isn't known yet.
const PendingFence = struct {
    fence: *c.SDL_GPUFence,
    /// Which kept frame it is (none if it wasn't kept, while paused).
    frame_number: ?u64,
};
var pending_fences: [8]PendingFence = undefined;
var pending_count: usize = 0;
var gpu_ns_since_sample: u64 = 0;

/// Hands this frame's commands to the GPU, keeping a fence to learn later how long the
/// GPU took over them. Returns false if SDL couldn't submit them.
pub fn submit(command_buffer: *c.SDL_GPUCommandBuffer) bool {
    if (!enabled) return c.SDL_SubmitGPUCommandBuffer(command_buffer);
    const fence = c.SDL_SubmitGPUCommandBufferAndAcquireFence(command_buffer) orelse return false;
    if (pending_count == pending_fences.len) {
        // The GPU is far behind: give up on the oldest.
        c.SDL_ReleaseGPUFence(device, pending_fences[0].fence);
        std.mem.copyForwards(PendingFence, pending_fences[0 .. pending_count - 1], pending_fences[1..pending_count]);
        pending_count -= 1;
    }
    pending_fences[pending_count] = .{ .fence = fence, .frame_number = if (paused) null else frames_kept };
    pending_count += 1;
    return true;
}

/// Collects the GPU times of frames the GPU has finished. Call once a frame.
pub fn collectGpuTimes() void {
    if (!enabled) return;
    var kept: usize = 0;
    for (pending_fences[0..pending_count]) |pending| {
        const nanoseconds = c.core_gpu_fence_nanoseconds(pending.fence);
        if (nanoseconds < 0) {
            pending_fences[kept] = pending;
            kept += 1;
            continue;
        }
        gpu_ns_since_sample += @intCast(nanoseconds);
        if (pending.frame_number) |number| {
            if (number < frames_kept and frames_kept - number <= history_length) {
                frames[number % history_length].gpu_ns = @intCast(@min(nanoseconds, std.math.maxInt(u32) - 1));
            }
        }
        c.SDL_ReleaseGPUFence(device, pending.fence);
    }
    pending_count = kept;
}

// ---- The process, every half second ----

/// The process's CPU, memory and GPU use and the frame rate, measured every half second;
/// the last five minutes of them are kept (`sampleAt`), for the overlay's long charts.
pub const Sample = struct {
    /// Of one core: 100 is one core busy the whole time.
    cpu_percent: f32,
    memory_bytes: u64,
    /// How much of the time the GPU spent on our frames.
    gpu_percent: f32,
    frames_per_second: f32,
};

pub const sample_interval_ns = 500 * std.time.ns_per_ms;
/// Five minutes of them.
pub const sample_history_length = 600;
var samples: [sample_history_length]Sample = undefined;
var samples_taken: u64 = 0;
var last_sample_ticks: u64 = 0;
var last_cpu_ns: u64 = 0;
var frames_since_sample: u32 = 0;

fn takeSample(now: u64) void {
    const elapsed_ns: f32 = @floatFromInt(@max(1, ticksToNanoseconds(now -% last_sample_ticks)));
    var cpu_ns: u64 = 0;
    var footprint: u64 = 0;
    if (!c.core_process_usage(&cpu_ns, &footprint)) return;
    samples[samples_taken % sample_history_length] = .{
        .cpu_percent = @as(f32, @floatFromInt(cpu_ns -| last_cpu_ns)) / elapsed_ns * 100,
        .memory_bytes = footprint,
        .gpu_percent = @as(f32, @floatFromInt(gpu_ns_since_sample)) / elapsed_ns * 100,
        .frames_per_second = @as(f32, @floatFromInt(frames_since_sample)) / elapsed_ns * std.time.ns_per_s,
    };
    samples_taken += 1;
    last_sample_ticks = now;
    last_cpu_ns = cpu_ns;
    gpu_ns_since_sample = 0;
    frames_since_sample = 0;
}

pub fn sampleCount() usize {
    return @intCast(@min(samples_taken, sample_history_length));
}

/// A sample: 0 is the newest.
pub fn sampleAt(age: usize) *const Sample {
    return &samples[@intCast((samples_taken - 1 - age) % sample_history_length)];
}

test "ticks move forward" {
    const first = ticks();
    var sum: u64 = 0;
    for (0..1000) |i| sum +%= i;
    std.mem.doNotOptimizeAway(sum);
    try std.testing.expect(ticks() > first);
}

test "zones nest: self time leaves out what's inside" {
    if (!enabled) return;
    on_main_thread = true;
    defer on_main_thread = false;
    const outer = section("test outer");
    const inner = section("test inner");
    var sum: u64 = 0;
    for (0..10_000) |i| sum +%= i;
    std.mem.doNotOptimizeAway(sum);
    inner.end();
    outer.end();
    const outer_id = Slot("test outer", .section).id;
    const inner_id = Slot("test inner", .section).id;
    try std.testing.expect(current_total[outer_id] >= current_total[inner_id]);
    try std.testing.expect(current_self[outer_id] < current_total[outer_id]);
    try std.testing.expectEqual(@as(u32, 1), current_calls[inner_id]);
}
