const std = @import("std");
const cursor = @import("cursor.zig");

pub const CursorStyle = cursor.Style;

/// Pixel rectangle in terminal grid space (`(0, 0)` is top-left of cell `(0, 0)`).
pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    pub fn eql(a: Rect, b: Rect) bool {
        return a.x == b.x and a.y == b.y and a.w == b.w and a.h == b.h;
    }

    pub fn maxDelta(a: Rect, b: Rect) f32 {
        return @max(
            @max(@abs(a.x - b.x), @abs(a.y - b.y)),
            @max(@abs(a.w - b.w), @abs(a.h - b.h)),
        );
    }

    pub fn lerp(a: Rect, b: Rect, alpha: f32) Rect {
        return .{
            .x = a.x + (b.x - a.x) * alpha,
            .y = a.y + (b.y - a.y) * alpha,
            .w = a.w + (b.w - a.w) * alpha,
            .h = a.h + (b.h - a.h) * alpha,
        };
    }

    pub fn unionWith(a: Rect, b: Rect) Rect {
        const min_x = @min(a.x, b.x);
        const min_y = @min(a.y, b.y);
        const max_x = @max(a.x + a.w, b.x + b.w);
        const max_y = @max(a.y + a.h, b.y + b.h);
        return .{
            .x = min_x,
            .y = min_y,
            .w = max_x - min_x,
            .h = max_y - min_y,
        };
    }
};

/// Runtime configuration for smooth cursor physics and SDF rendering.
pub const Config = struct {
    enabled: bool = true,
    /// Exponential damping stiffness (lambda, in 1/s). Clamped to [5.0, 120.0].
    speed: f32 = 30.0,
    /// Optional motion trail strength in [0.0, 1.0]. 0.0 = pure rigid glide.
    trail: f32 = 0.0,
    /// SDF corner radius in physical pixels. Clamped to [0.0, 10.0].
    corner_radius: f32 = 1.5,

    pub fn clampedSpeed(self: Config) f32 {
        return std.math.clamp(self.speed, 5.0, 120.0);
    }

    pub fn clampedTrail(self: Config) f32 {
        return std.math.clamp(self.trail, 0.0, 1.0);
    }

    pub fn clampedCornerRadius(self: Config) f32 {
        return std.math.clamp(self.corner_radius, 0.0, 10.0);
    }
};

/// Target cursor state extracted from the terminal grid.
pub const Target = struct {
    rect: Rect = .{},
    color: [4]u8 = .{ 0, 0, 0, 0 },
    style: CursorStyle = .block,
    border_px: f32 = 1.0,
    grid_pos: [2]u16 = .{ std.math.maxInt(u16), std.math.maxInt(u16) },
    wide: bool = false,
    visible: bool = false,
};

/// Per-frame output consumed by the native GPU cursor pipeline.
pub const StepOutput = struct {
    visible: bool = false,
    rect: Rect = .{},
    color: [4]u8 = .{ 0, 0, 0, 0 },
    style: CursorStyle = .block,
    border_px: f32 = 1.0,
    corner_radius: f32 = 0.0,
    /// True when this cursor should be rendered before cell_text (e.g. solid block).
    draw_behind_text: bool = false,
    /// Optional subtle trail hull rect (null when trail == 0 or settled).
    trail_rect: ?Rect = null,
    trail_color: [4]u8 = .{ 0, 0, 0, 0 },
    /// True while more frames are needed to finish settling.
    animating: bool = false,
    /// True on the exact frame the cursor transitioned from animating -> settled.
    just_settled: bool = false,
};

/// Stateful continuous 4D exponential damper for native 120Hz cursor motion.
///
/// Tracks continuous pixel geometry `(x, y, w, h)` and RGBA color so both
/// cursor travel and shape morphing (e.g. Vim `block <-> bar`, ASCII <-> CJK
/// double-width) interpolate smoothly without resetting mid-flight.
pub const SmoothCursor = struct {
    initialized: bool = false,
    animating: bool = false,
    needs_snap: bool = false,

    curr: Rect = .{},
    trail: Rect = .{},
    curr_color: [4]f32 = .{ 0, 0, 0, 0 },

    target: Target = .{},
    prev_style: CursorStyle = .block,

    last_step_ns: i128 = 0,
    last_target_change_ns: i128 = 0,
    active_lambda: f32 = 30.0,
    last_focused: bool = true,

    /// Snap threshold in physical pixels (0.25px = 0.125pt on 2x Retina).
    const settle_eps_px: f32 = 0.25;
    /// Color channel settle threshold (in 0..255 space).
    const color_settle_eps: f32 = 1.0;
    /// Rapid keystroke interval threshold (95ms).
    const rapid_key_threshold_ns: i128 = 95 * std.time.ns_per_ms;
    /// Speed multiplier during rapid consecutive keystrokes so the cursor
    /// stays crisp and tightly coupled to typing cadence.
    const rapid_key_boost: f32 = 1.55;
    /// Upper clamp on frame delta (50ms) to guard against suspend/resume jumps.
    const max_dt_s: f32 = 0.05;
    /// Lower clamp on frame delta (0.1ms).
    const min_dt_s: f32 = 0.0001;

    pub fn isAnimating(self: *const SmoothCursor) bool {
        return self.animating;
    }

    /// Force the next `step()` to snap cleanly to the target without animation
    /// (used on window resize, font change, or visibility regain).
    pub fn requestSnap(self: *SmoothCursor) void {
        self.needs_snap = true;
        self.animating = false;
    }

    /// Reset all physics state (e.g. when smooth cursor is disabled or hidden).
    pub fn reset(self: *SmoothCursor) void {
        self.initialized = false;
        self.animating = false;
        self.needs_snap = false;
    }

    /// Translate in-flight geometry vertically (e.g. when the viewport scrolls)
    /// so the cursor stays rigidly anchored to its scrolled row instead of
    /// lagging behind the text.
    pub fn shiftY(self: *SmoothCursor, dy: f32) void {
        if (!self.initialized or dy == 0) return;
        self.curr.y += dy;
        self.trail.y += dy;
        self.target.rect.y += dy;
    }

    /// Update the desired target cursor state from the terminal grid.
    ///
    /// Does NOT reset in-flight interpolation position when the target changes
    /// mid-motion, preventing the stutter/reset artifact of stateless shaders.
    pub fn setTarget(
        self: *SmoothCursor,
        new_target: Target,
        focused: bool,
        config: Config,
        now_ns: i128,
    ) void {
        const focus_changed = self.initialized and (focused != self.last_focused);
        self.last_focused = focused;

        // If cursor is currently invisible (e.g. blink-off, scrolled offscreen,
        // preedit active, or hidden by DECTCEM), preserve `curr` so blink-on
        // doesn't snap from (0, 0), and pause animation.
        if (!new_target.visible) {
            self.target.visible = false;
            self.animating = false;
            return;
        }

        const base_lambda = config.clampedSpeed();
        const prev_target = self.target;
        const became_visible = !prev_target.visible and new_target.visible;

        const geom_changed = !prev_target.rect.eql(new_target.rect);
        const color_changed = !std.mem.eql(u8, &prev_target.color, &new_target.color);
        const style_changed = prev_target.style != new_target.style;

        if (style_changed and self.initialized) {
            self.prev_style = prev_target.style;
        }

        self.target = new_target;

        // Snap immediately when disabled, uninitialized, focus changed, or snap requested.
        if (!config.enabled or !self.initialized or focus_changed or self.needs_snap) {
            self.snapToTarget(now_ns, base_lambda);
            return;
        }

        if (geom_changed or color_changed or style_changed) {
            // Boost damping stiffness during rapid consecutive keystrokes (< 95ms)
            // so fast typing feels instantaneous while single jumps remain silky.
            const since_last_ns = now_ns - self.last_target_change_ns;
            if (self.last_target_change_ns != 0 and
                since_last_ns > 0 and
                since_last_ns < rapid_key_threshold_ns)
            {
                self.active_lambda = base_lambda * rapid_key_boost;
            } else {
                self.active_lambda = base_lambda;
            }
            self.last_target_change_ns = now_ns;

            if (!self.animating) {
                // Start timing from right now so the first animation frame has
                // an accurate frame delta instead of time since the last idle draw.
                self.last_step_ns = now_ns;
            }

            if (self.hasPendingDelta(config)) {
                self.animating = true;
            } else {
                self.snapToTarget(now_ns, base_lambda);
            }
        } else if (became_visible and self.hasPendingDelta(config)) {
            // Cursor was hidden mid-flight (e.g. DECTCEM during TUI redraw or
            // blink-off) and reappeared at the same target before settling:
            // resume converging instead of freezing at the intermediate pos.
            self.last_step_ns = now_ns;
            self.animating = true;
        }
    }

    /// Advance physics by one display frame and produce GPU cursor draw parameters.
    pub fn step(
        self: *SmoothCursor,
        force_snap: bool,
        config: Config,
        now_ns: i128,
    ) StepOutput {
        if (!self.target.visible) {
            self.animating = false;
            return .{ .visible = false };
        }

        const base_lambda = config.clampedSpeed();
        const trail_strength = config.clampedTrail();
        const corner_radius = config.clampedCornerRadius();

        if (!config.enabled or !self.initialized or force_snap or self.needs_snap) {
            const was_animating = self.animating;
            self.snapToTarget(now_ns, base_lambda);
            return self.buildOutput(corner_radius, trail_strength, was_animating);
        }

        const was_animating = self.animating;

        if (self.animating) {
            const raw_dt_ns = now_ns - self.last_step_ns;
            self.last_step_ns = now_ns;

            const dt_s: f32 = if (raw_dt_ns <= 0)
                min_dt_s
            else
                std.math.clamp(
                    @as(f32, @floatFromInt(raw_dt_ns)) / @as(f32, std.time.ns_per_s),
                    min_dt_s,
                    max_dt_s,
                );

            const alpha = 1.0 - @exp(-self.active_lambda * dt_s);
            self.curr = self.curr.lerp(self.target.rect, alpha);

            const target_color = colorToFloat(self.target.color);
            for (0..4) |i| {
                self.curr_color[i] += (target_color[i] - self.curr_color[i]) * alpha;
            }

            if (trail_strength > 0.01) {
                const trail_alpha = 1.0 - @exp(-(self.active_lambda * 0.42) * dt_s);
                self.trail = self.trail.lerp(self.curr, trail_alpha);
            } else {
                self.trail = self.curr;
            }

            if (!self.hasPendingDelta(config)) {
                self.curr = self.target.rect;
                self.trail = self.target.rect;
                self.curr_color = target_color;
                self.prev_style = self.target.style;
                self.animating = false;
            }
        }

        return self.buildOutput(corner_radius, trail_strength, was_animating and !self.animating);
    }

    fn snapToTarget(self: *SmoothCursor, now_ns: i128, base_lambda: f32) void {
        self.curr = self.target.rect;
        self.trail = self.target.rect;
        self.curr_color = colorToFloat(self.target.color);
        self.prev_style = self.target.style;
        self.initialized = true;
        self.needs_snap = false;
        self.animating = false;
        self.last_step_ns = now_ns;
        self.active_lambda = base_lambda;
    }

    fn hasPendingDelta(self: *const SmoothCursor, config: Config) bool {
        if (self.curr.maxDelta(self.target.rect) > settle_eps_px) return true;
        if (config.clampedTrail() > 0.01 and
            self.trail.maxDelta(self.target.rect) > settle_eps_px)
        {
            return true;
        }
        const target_color = colorToFloat(self.target.color);
        for (0..4) |i| {
            if (@abs(self.curr_color[i] - target_color[i]) > color_settle_eps) return true;
        }
        return false;
    }

    fn buildOutput(
        self: *const SmoothCursor,
        corner_radius: f32,
        trail_strength: f32,
        just_settled: bool,
    ) StepOutput {
        const rgba = floatToColor(self.curr_color);

        // Draw behind text for solid block cursors, and also while shrinking from
        // block -> bar so the glyph under the shrinking block stays legible.
        const draw_behind_text =
            self.target.style == .block or
            (self.prev_style == .block and self.curr.w > self.target.rect.w * 1.5);

        var trail_rect: ?Rect = null;
        var trail_color: [4]u8 = .{ 0, 0, 0, 0 };
        if (trail_strength > 0.01 and self.animating) {
            const sep = self.trail.maxDelta(self.curr);
            if (sep > 0.75) {
                const norm = std.math.clamp(sep / @max(self.target.rect.h, 8.0), 0.15, 1.0);
                const alpha_f = @as(f32, @floatFromInt(rgba[3])) * trail_strength * 0.32 * norm;
                const trail_a: u8 = @intFromFloat(std.math.clamp(@round(alpha_f), 0.0, 255.0));
                if (trail_a > 0) {
                    trail_rect = self.trail.unionWith(self.curr);
                    trail_color = .{ rgba[0], rgba[1], rgba[2], trail_a };
                }
            }
        }

        return .{
            .visible = true,
            .rect = self.curr,
            .color = rgba,
            .style = self.target.style,
            .border_px = self.target.border_px,
            .corner_radius = corner_radius,
            .draw_behind_text = draw_behind_text,
            .trail_rect = trail_rect,
            .trail_color = trail_color,
            .animating = self.animating,
            .just_settled = just_settled,
        };
    }

    fn colorToFloat(c: [4]u8) [4]f32 {
        return .{
            @floatFromInt(c[0]),
            @floatFromInt(c[1]),
            @floatFromInt(c[2]),
            @floatFromInt(c[3]),
        };
    }

    fn floatToColor(c: [4]f32) [4]u8 {
        return .{
            @intFromFloat(std.math.clamp(@round(c[0]), 0.0, 255.0)),
            @intFromFloat(std.math.clamp(@round(c[1]), 0.0, 255.0)),
            @intFromFloat(std.math.clamp(@round(c[2]), 0.0, 255.0)),
            @intFromFloat(std.math.clamp(@round(c[3]), 0.0, 255.0)),
        };
    }
};

//-------------------------------------------------------------------
// Unit Tests
//-------------------------------------------------------------------

test "smooth_cursor: first frame snaps cleanly without animation" {
    const testing = std.testing;
    var sc: SmoothCursor = .{};
    const cfg: Config = .{};
    const t0: i128 = 1_000_000_000;

    sc.setTarget(.{
        .rect = .{ .x = 100, .y = 200, .w = 4, .h = 40 },
        .color = .{ 255, 255, 255, 255 },
        .style = .bar,
        .visible = true,
    }, true, cfg, t0);

    try testing.expect(!sc.isAnimating());
    const out = sc.step(false, cfg, t0);
    try testing.expect(out.visible);
    try testing.expect(!out.animating);
    try testing.expectEqual(@as(f32, 100), out.rect.x);
    try testing.expectEqual(@as(f32, 200), out.rect.y);
    try testing.expectEqual(@as(f32, 4), out.rect.w);
    try testing.expect(out.trail_rect == null);
}

test "smooth_cursor: rigid glide converges cleanly and settles to 0% idle" {
    const testing = std.testing;
    var sc: SmoothCursor = .{};
    const cfg: Config = .{ .speed = 30.0, .trail = 0.0 };
    var now: i128 = 1_000_000_000;

    sc.setTarget(.{
        .rect = .{ .x = 0, .y = 0, .w = 4, .h = 40 },
        .color = .{ 255, 255, 255, 255 },
        .style = .bar,
        .visible = true,
    }, true, cfg, now);
    _ = sc.step(false, cfg, now);

    // Move cursor 200px right.
    now += 200 * std.time.ns_per_ms;
    sc.setTarget(.{
        .rect = .{ .x = 200, .y = 0, .w = 4, .h = 40 },
        .color = .{ 255, 255, 255, 255 },
        .style = .bar,
        .visible = true,
    }, true, cfg, now);

    try testing.expect(sc.isAnimating());

    // Step at 120Hz (8.33ms per frame).
    const frame_ns: i128 = 8_333_333;
    var prev_x: f32 = 0;
    var frames: usize = 0;
    var saw_just_settled = false;
    while (frames < 120) : (frames += 1) {
        now += frame_ns;
        const out = sc.step(false, cfg, now);
        try testing.expect(out.rect.x >= prev_x);
        try testing.expect(out.rect.x <= 200.0);
        try testing.expect(out.trail_rect == null);
        prev_x = out.rect.x;
        if (out.just_settled) {
            saw_just_settled = true;
            break;
        }
    }

    try testing.expect(saw_just_settled);
    try testing.expect(!sc.isAnimating());
    try testing.expectEqual(@as(f32, 200.0), sc.curr.x);
    try testing.expect(frames > 5 and frames < 50);
}

test "smooth_cursor: rapid keystrokes boost stiffness and never reset mid-flight" {
    const testing = std.testing;
    var sc: SmoothCursor = .{};
    const cfg: Config = .{ .speed = 30.0 };
    var now: i128 = 1_000_000_000;

    sc.setTarget(.{
        .rect = .{ .x = 0, .y = 0, .w = 4, .h = 40 },
        .color = .{ 255, 255, 255, 255 },
        .style = .bar,
        .visible = true,
    }, true, cfg, now);

    now += 200 * std.time.ns_per_ms;
    sc.setTarget(.{
        .rect = .{ .x = 20, .y = 0, .w = 4, .h = 40 },
        .color = .{ 255, 255, 255, 255 },
        .style = .bar,
        .visible = true,
    }, true, cfg, now);
    try testing.expectEqual(@as(f32, 30.0), sc.active_lambda);

    now += 16 * std.time.ns_per_ms;
    const mid = sc.step(false, cfg, now);
    try testing.expect(mid.rect.x > 5.0 and mid.rect.x < 19.0);

    // Second rapid keystroke 40ms later (< 95ms threshold):
    // must boost lambda and preserve in-flight position without jumping back.
    now += 40 * std.time.ns_per_ms;
    sc.setTarget(.{
        .rect = .{ .x = 40, .y = 0, .w = 4, .h = 40 },
        .color = .{ 255, 255, 255, 255 },
        .style = .bar,
        .visible = true,
    }, true, cfg, now);

    try testing.expect(sc.active_lambda > 45.0);
    try testing.expectEqual(mid.rect.x, sc.curr.x);
}

test "smooth_cursor: block to bar morphs width behind text while shrinking" {
    const testing = std.testing;
    var sc: SmoothCursor = .{};
    const cfg: Config = .{ .speed = 30.0 };
    var now: i128 = 1_000_000_000;

    sc.setTarget(.{
        .rect = .{ .x = 0, .y = 400, .w = 20, .h = 40 },
        .color = .{ 240, 240, 240, 255 },
        .style = .block,
        .visible = true,
    }, true, cfg, now);
    const s0 = sc.step(false, cfg, now);
    try testing.expect(s0.draw_behind_text);

    now += 200 * std.time.ns_per_ms;
    sc.setTarget(.{
        .rect = .{ .x = -2, .y = 400, .w = 4, .h = 40 },
        .color = .{ 240, 240, 240, 255 },
        .style = .bar,
        .visible = true,
    }, true, cfg, now);
    now += 8 * std.time.ns_per_ms;
    const s_morph = sc.step(false, cfg, now);
    try testing.expect(s_morph.animating);
    try testing.expect(s_morph.rect.w > 4.0 and s_morph.rect.w < 20.0);
    try testing.expect(s_morph.draw_behind_text);

    const s_done = sc.step(true, cfg, now);
    try testing.expect(!s_done.draw_behind_text);
}

test "smooth_cursor: blink-off preserves position and focus snaps cleanly" {
    const testing = std.testing;
    var sc: SmoothCursor = .{};
    const cfg: Config = .{};
    var now: i128 = 1_000_000_000;

    sc.setTarget(.{
        .rect = .{ .x = 120, .y = 80, .w = 4, .h = 40 },
        .color = .{ 255, 255, 255, 255 },
        .style = .bar,
        .visible = true,
    }, true, cfg, now);

    // Blink off while settled: hidden, animating false, curr preserved.
    now += 500 * std.time.ns_per_ms;
    sc.setTarget(.{ .visible = false }, true, cfg, now);
    const hidden = sc.step(false, cfg, now);
    try testing.expect(!hidden.visible);
    try testing.expect(!hidden.animating);
    try testing.expectEqual(@as(f32, 120), sc.curr.x);

    // Blink back on at same spot: should NOT animate.
    now += 500 * std.time.ns_per_ms;
    sc.setTarget(.{
        .rect = .{ .x = 120, .y = 80, .w = 4, .h = 40 },
        .color = .{ 255, 255, 255, 255 },
        .style = .bar,
        .visible = true,
    }, true, cfg, now);
    try testing.expect(!sc.isAnimating());

    // Focus change snaps immediately.
    now += 200 * std.time.ns_per_ms;
    sc.setTarget(.{
        .rect = .{ .x = 300, .y = 80, .w = 20, .h = 40 },
        .color = .{ 255, 255, 255, 255 },
        .style = .block_hollow,
        .visible = true,
    }, false, cfg, now);
    try testing.expect(!sc.isAnimating());
    try testing.expectEqual(@as(f32, 300), sc.curr.x);
}

test "smooth_cursor: mid-flight hide and show resumes converging" {
    const testing = std.testing;
    var sc: SmoothCursor = .{};
    const cfg: Config = .{ .speed = 30.0 };
    var now: i128 = 1_000_000_000;

    sc.setTarget(.{
        .rect = .{ .x = 0, .y = 0, .w = 20, .h = 40 },
        .color = .{ 255, 255, 255, 255 },
        .style = .block,
        .visible = true,
    }, true, cfg, now);
    _ = sc.step(false, cfg, now);

    // Begin gliding toward x=200.
    now += 100 * std.time.ns_per_ms;
    sc.setTarget(.{
        .rect = .{ .x = 200, .y = 0, .w = 20, .h = 40 },
        .color = .{ 255, 255, 255, 255 },
        .style = .block,
        .visible = true,
    }, true, cfg, now);
    now += 8 * std.time.ns_per_ms;
    const mid = sc.step(false, cfg, now);
    try testing.expect(mid.animating);
    try testing.expect(mid.rect.x < 150.0);

    // Hide mid-flight (e.g. DECTCEM during TUI redraw) and show again at the same target.
    now += 4 * std.time.ns_per_ms;
    sc.setTarget(.{ .visible = false }, true, cfg, now);
    try testing.expect(!sc.isAnimating());

    now += 4 * std.time.ns_per_ms;
    sc.setTarget(.{
        .rect = .{ .x = 200, .y = 0, .w = 20, .h = 40 },
        .color = .{ 255, 255, 255, 255 },
        .style = .block,
        .visible = true,
    }, true, cfg, now);
    try testing.expect(sc.isAnimating());

    // Stepping resumes smoothly toward x=200 instead of staying frozen.
    now += 16 * std.time.ns_per_ms;
    const resumed = sc.step(false, cfg, now);
    try testing.expect(resumed.rect.x > mid.rect.x);
}

test "smooth_cursor: shiftY anchors cursor on viewport scroll without animating" {
    const testing = std.testing;
    var sc: SmoothCursor = .{};
    const cfg: Config = .{ .speed = 30.0 };
    var now: i128 = 1_000_000_000;

    sc.setTarget(.{
        .rect = .{ .x = 40, .y = 200, .w = 20, .h = 40 },
        .color = .{ 255, 255, 255, 255 },
        .style = .block,
        .visible = true,
    }, true, cfg, now);
    _ = sc.step(false, cfg, now);

    // Viewport scrolls up by 3 rows (+120px): cursor shifts in lockstep.
    now += 16 * std.time.ns_per_ms;
    sc.shiftY(120);
    sc.setTarget(.{
        .rect = .{ .x = 40, .y = 320, .w = 20, .h = 40 },
        .color = .{ 255, 255, 255, 255 },
        .style = .block,
        .visible = true,
    }, true, cfg, now);

    try testing.expect(!sc.isAnimating());
    const out = sc.step(false, cfg, now);
    try testing.expectEqual(@as(f32, 320), out.rect.y);
}
