//! Shared CLI state and small rendering helpers used by both the per-probe
//! output (output.zig) and the final reports (stats.zig). Kept in one place
//! so those modules depend on this rather than on each other or on main.zig.

const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const fping = @import("zig_fping");
const options_mod = @import("options.zig");

/// fping exit codes: 0 all reachable, 1 some unreachable, 2 addresses not
/// found, 4 internal error. The man page documents exit 3 for invalid
/// arguments, but the binary calls usage(1)/exit(1) on every usage error;
/// we match the binary (verified against fping develop@780ec46).
pub const exit_unreachable = 1;
pub const exit_noaddress = 2;
pub const exit_usage = 1;
pub const exit_internal = 4;

/// Milliseconds rendering identical to fping's sprint_tm().
pub fn fmtMs(w: *Io.Writer, ns: u64) Io.Writer.Error!void {
    const t = @as(f64, @floatFromInt(ns)) / 1e6;
    if (t < 1.0) {
        try w.print("{d:.3}", .{t});
    } else if (t < 10.0) {
        try w.print("{d:.2}", .{t});
    } else if (t < 100.0) {
        try w.print("{d:.1}", .{t});
    } else if (t < 1000000.0) {
        try w.print("{d:.0}", .{t});
    } else {
        try w.print("{e:.3}", .{t});
    }
}

pub fn realNowNs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    return @as(i64, ts.sec) * std.time.ns_per_s + ts.nsec;
}

/// Per-target CLI bookkeeping on top of the engine statistics.
pub const TargetState = struct {
    /// Display name: the target as the user gave it, or its address with -A.
    name: []const u8,
    /// Netdata chart id (-N): display name with non-alphanumeric characters
    /// replaced by '_', like fping's add_addr() sanitization.
    netdata_id: []const u8 = "",
    /// Resolved counts (reply/timeout/error) — fping computes per-line loss
    /// from resolved probes only, not from packets already in flight.
    resolved: u32 = 0,
    recv_total: u32 = 0,
    alive_announced: bool = false,
    // Interval (-Q) counters, reset after each report unless cumulative.
    sent_i: u32 = 0,
    recv_i: u32 = 0,
    min_i: u64 = 0,
    max_i: u64 = 0,
    total_i: u64 = 0,
    /// Per-probe RTTs for -C report (null = lost).
    vcount_rtts: []?u64 = &.{},
};

pub const Ctx = struct {
    gpa: std.mem.Allocator,
    opts: options_mod.Options,
    out: *Io.Writer,
    err: *Io.Writer,
    pinger: *fping.Pinger,
    states: []TargetState,
    name_pad: usize = 0,
    per_recv: bool,
    verbose: bool,
    // Global aggregates for -s.
    g_timeouts: u64 = 0,
    g_recv: u64 = 0,
    g_min: u64 = 0,
    g_max: u64 = 0,
    g_sum: u64 = 0,
    num_alive: u32 = 0,
    num_noaddress: u32 = 0,
    start_real_ns: i64 = 0,
    // -Q interval reporting.
    next_report_ns: i64 = 0,
    netdata_charts_sent: bool = false,
    /// Local timezone for -D/-Q rendering (fping uses localtime()).
    tz: *const fping.LocalTz,

    pub fn state(self: *Ctx, id: fping.TargetId) *TargetState {
        return &self.states[id];
    }
};

pub fn printPaddedName(ctx: *Ctx, w: *Io.Writer, name: []const u8) !void {
    try w.print("{s}", .{name});
    var pad = ctx.name_pad -| name.len;
    while (pad > 0) : (pad -= 1) try w.writeAll(" ");
}

// ---- Percentages and outage (fping src/stats.c, upstream 344fcdc) ----------

/// (part * 100) / total in [0, 100], truncated; 0 if total <= 0 or part <= 0.
/// 64-bit arithmetic, so counts beyond ~42.9M probes do not overflow.
pub fn calcPct(part: i64, total: i64) u8 {
    if (total <= 0 or part <= 0) return 0;
    if (part >= total) return 100;
    return @intCast(@divTrunc(part * 100, total));
}

/// Packet loss percentage in [0, 100], truncated (fping calc_loss_pct).
pub fn calcLossPct(sent: i64, recv: i64) u8 {
    if (sent <= 0 or recv >= sent) return 0;
    if (recv <= 0) return 100;
    return calcPct(sent - recv, sent);
}

/// Estimated outage in ms for (sent - recv) lost packets, truncated
/// (fping calc_outage_ms). The sub-millisecond part of the period is kept.
pub fn calcOutageMs(sent: i64, recv: i64, period_ns: i64) i64 {
    if (sent <= recv or recv < 0 or period_ns <= 0) return 0;
    const lost = sent - recv;
    return lost * @divTrunc(period_ns, 1_000_000) +
        @divTrunc(lost * @rem(period_ns, 1_000_000), 1_000_000);
}

/// Outage for the CLI's unsigned counters (period in ns as parsed by -p).
pub fn outageMs(sent: u64, recv: u64, period_ns: u64) i64 {
    return calcOutageMs(@intCast(sent), @intCast(recv), @intCast(period_ns));
}

// ---- JSON strings (fping print_json_string, upstream c2b0542) ---------------

/// Writes `s` as a quoted JSON string: `"` `\` and the control bytes below
/// 0x20 are escaped (short forms for \b \f \n \r \t, lowercase \u00xx for the
/// rest); every other byte, including 0x7f and UTF-8, passes through verbatim.
pub fn writeJsonString(w: *Io.Writer, s: []const u8) Io.Writer.Error!void {
    try w.writeAll("\"");
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        0x08 => try w.writeAll("\\b"),
        0x0c => try w.writeAll("\\f"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        0...0x07, 0x0b, 0x0e...0x1f => try w.print("\\u{x:0>4}", .{c}),
        else => try w.writeByte(c),
    };
    try w.writeAll("\"");
}

/// fping's `{"warning": {...}}` line printed on stdout under -J for a target
/// that does not resolve (message is the gai_strerror text).
pub fn writeJsonWarning(w: *Io.Writer, name: []const u8, message: []const u8) Io.Writer.Error!void {
    try w.writeAll("{\"warning\": {\"host\": ");
    try writeJsonString(w, name);
    try w.writeAll(", \"message\": ");
    try writeJsonString(w, message);
    try w.writeAll("}}\n");
}

fn jsonStr(buf: []u8, s: []const u8) ![]const u8 {
    var w: Io.Writer = .fixed(buf);
    try writeJsonString(&w, s);
    return w.buffered();
}

test "calcPct mirrors fping stats_test" {
    const t = std.testing;
    try t.expectEqual(@as(u8, 0), calcPct(0, 0));
    try t.expectEqual(@as(u8, 0), calcPct(5, 0));
    try t.expectEqual(@as(u8, 0), calcPct(5, -10));
    try t.expectEqual(@as(u8, 0), calcPct(-1, 10));
    try t.expectEqual(@as(u8, 0), calcPct(0, 10));
    try t.expectEqual(@as(u8, 100), calcPct(10, 10));
    try t.expectEqual(@as(u8, 100), calcPct(15, 10));
    try t.expectEqual(@as(u8, 50), calcPct(1, 2));
    try t.expectEqual(@as(u8, 33), calcPct(1, 3));
    try t.expectEqual(@as(u8, 66), calcPct(2, 3));
    try t.expectEqual(@as(u8, 50), calcPct(50_000_000, 100_000_000));
    try t.expectEqual(@as(u8, 99), calcPct(2_999_999_999, 3_000_000_000));
}

test "calcLossPct mirrors fping stats_test" {
    const t = std.testing;
    try t.expectEqual(@as(u8, 0), calcLossPct(0, 0));
    try t.expectEqual(@as(u8, 0), calcLossPct(-5, 0));
    try t.expectEqual(@as(u8, 0), calcLossPct(10, 10));
    try t.expectEqual(@as(u8, 0), calcLossPct(10, 12));
    try t.expectEqual(@as(u8, 100), calcLossPct(10, 0));
    try t.expectEqual(@as(u8, 100), calcLossPct(10, -1));
    try t.expectEqual(@as(u8, 25), calcLossPct(4, 3));
    try t.expectEqual(@as(u8, 50), calcLossPct(100_000_000, 50_000_000));
    // Beyond the old u32 `(sent - recv) * 100` overflow point.
    try t.expectEqual(@as(u8, 50), calcLossPct(3_000_000_000, 1_500_000_000));
    try t.expectEqual(@as(u8, 99), calcLossPct(3_000_000_000, 30_000_000));
}

test "calcOutageMs mirrors fping stats_test" {
    const t = std.testing;
    try t.expectEqual(@as(i64, 0), calcOutageMs(0, 0, 1_000_000_000));
    try t.expectEqual(@as(i64, 0), calcOutageMs(5, 5, 1_000_000_000));
    try t.expectEqual(@as(i64, 0), calcOutageMs(5, 6, 1_000_000_000));
    try t.expectEqual(@as(i64, 0), calcOutageMs(5, -1, 1_000_000_000));
    try t.expectEqual(@as(i64, 0), calcOutageMs(5, 0, 0));
    try t.expectEqual(@as(i64, 0), calcOutageMs(5, 0, -1_000_000));
    try t.expectEqual(@as(i64, 3000), calcOutageMs(5, 2, 1_000_000_000));
    try t.expectEqual(@as(i64, 10), calcOutageMs(1, 0, 10_500_000));
    try t.expectEqual(@as(i64, 21), calcOutageMs(2, 0, 10_500_000));
    try t.expectEqual(@as(i64, 31), calcOutageMs(3, 0, 10_500_000));
    try t.expectEqual(@as(i64, 4), calcOutageMs(3, 0, 1_500_000));
    try t.expectEqual(@as(i64, 100_000), calcOutageMs(1_000_000, 0, 100_000));
    const thirty_days_s: i64 = 30 * 24 * 3600;
    try t.expectEqual(thirty_days_s * 1000, calcOutageMs(thirty_days_s, 0, 1_000_000_000));
    // The unsigned wrapper keeps the sub-ms part of -p.
    try t.expectEqual(@as(i64, 4), outageMs(3, 0, 1_500_000));
}

test "writeJsonString escapes like fping print_json_string" {
    const t = std.testing;
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("\"\"", try jsonStr(&buf, ""));
    try t.expectEqualStrings("\"127.0.0.1\"", try jsonStr(&buf, "127.0.0.1"));
    try t.expectEqualStrings("\"a\\\"\\\\b/c\"", try jsonStr(&buf, "a\"\\b/c"));
    try t.expectEqualStrings("\" \x7f\"", try jsonStr(&buf, " \x7f"));
    var c: u8 = 1;
    while (c <= 0x1f) : (c += 1) {
        var expected: [16]u8 = undefined;
        const want = switch (c) {
            0x08 => "\"\\b\"",
            0x0c => "\"\\f\"",
            '\n' => "\"\\n\"",
            '\r' => "\"\\r\"",
            '\t' => "\"\\t\"",
            else => std.fmt.bufPrint(&expected, "\"\\u{x:0>4}\"", .{c}) catch unreachable,
        };
        try t.expectEqualStrings(want, try jsonStr(&buf, &.{c}));
    }
    try t.expectEqualStrings("\"\\u001f\"", try jsonStr(&buf, "\x1f"));
    try t.expectEqualStrings(
        "\"ok\xc3\xa4\\\"end\xe2\x82\xac\xf0\x9f\x98\x80\"",
        try jsonStr(&buf, "ok\xc3\xa4\"end\xe2\x82\xac\xf0\x9f\x98\x80"),
    );
    try t.expectEqualStrings("\"\xff\"", try jsonStr(&buf, "\xff"));
}

test "writeJsonWarning matches fping's unresolvable-host line" {
    var buf: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try writeJsonWarning(&w, "bad\"host", "Name or service not known");
    try std.testing.expectEqualStrings(
        "{\"warning\": {\"host\": \"bad\\\"host\", \"message\": \"Name or service not known\"}}\n",
        w.buffered(),
    );
}
