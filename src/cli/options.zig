//! fping-compatible command line parsing: clustered short options
//! ("-aq", "-c3", "-c 3") and GNU-style long options ("--count=3",
//! "--count 3"), mirroring fping's optparse usage.

const std = @import("std");

pub const TimestampFormat = enum { unix, ctime, iso, rfc3339 };

pub const Options = struct {
    // Probing
    ipv4_only: bool = false, // -4
    ipv6_only: bool = false, // -6
    /// -b; range-checked against fping's MAX_PING_DATA in main.validate.
    size: u32 = 56, // -b
    /// -b given explicitly (fping size_flag: rejected with --icmp-timestamp).
    size_set: bool = false,
    backoff: f32 = 1.5, // -B
    count: ?u32 = null, // -c / -C (fping: both set opt_count, last one wins)
    report_all_rtts: bool = false, // -C (verbose per-probe RTT table)
    file: ?[]const u8 = null, // -f ("-" = stdin)
    generate: bool = false, // -g
    /// -H; 0 is a usage error, > 255 is reported by main.validate like fping.
    ttl: ?u32 = null, // -H
    interval_ns: u64 = 10 * std.time.ns_per_ms, // -i
    iface: ?[]const u8 = null, // -I
    oiface: ?[]const u8 = null, // --oiface
    fwmark: ?u32 = null, // -k
    loop: bool = false, // -l
    all_addrs: bool = false, // -m
    dont_frag: bool = false, // -M
    frag: bool = false, // --frag
    tos: ?u8 = null, // -O
    period_ns: u64 = 1000 * std.time.ns_per_ms, // -p
    retries: u16 = 3, // -r
    random_data: bool = false, // -R
    src_addr: ?[]const u8 = null, // -S
    timeout_ns: ?u64 = null, // -t (null = fping auto-tuning)
    check_source: bool = false, // --check-source
    icmp_timestamp: bool = false, // --icmp-timestamp

    // Output
    show_alive: bool = false, // -a
    show_unreach: bool = false, // -u
    by_addr: bool = false, // -A
    rdns: bool = false, // -d
    name_lookup: bool = false, // -n
    timestamp: bool = false, // -D
    timestamp_format: TimestampFormat = .unix, // --timestamp-format
    elapsed: bool = false, // -e
    json: bool = false, // -J
    netdata: bool = false, // -N
    outage: bool = false, // -o
    quiet: bool = false, // -q
    squiet_ns: ?u64 = null, // -Q
    cumulative: bool = false, // -Q SECS,cumulative
    stats: bool = false, // -s
    reachable: ?u32 = null, // -x
    fast_reachable: bool = false, // -X (implies reachable)
    print_tos: bool = false, // --print-tos
    print_ttl: bool = false, // --print-ttl
    print_reply_dst: bool = false, // --print-reply-dst
    help: bool = false, // -h
    version: bool = false, // -v
};

pub const Diagnostic = struct {
    /// Option (with dashes) or value the error refers to.
    text: []const u8 = "",
};

pub const ParseError = error{
    UnknownOption,
    MissingValue,
    /// `--flag=value` for a long option that takes no value (fping's
    /// optparse: "option takes no arguments").
    UnexpectedValue,
    InvalidValue,
    OutOfMemory,
};

pub const Result = struct {
    opts: Options,
    targets: std.ArrayList([]const u8),

    pub fn deinit(self: *Result, gpa: std.mem.Allocator) void {
        self.targets.deinit(gpa);
    }
};

const short_with_value = "bBcCfHiIkOpQrStxX";

fn shortTakesValue(c: u8) bool {
    return std.mem.findScalar(u8, short_with_value, c) != null;
}

pub fn parse(gpa: std.mem.Allocator, args: []const []const u8, diag: *Diagnostic) ParseError!Result {
    var res: Result = .{ .opts = .{}, .targets = .empty };
    errdefer res.targets.deinit(gpa);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (arg.len >= 2 and std.mem.eql(u8, arg[0..2], "--")) {
            if (arg.len == 2) {
                // "--": everything after is a target.
                i += 1;
                while (i < args.len) : (i += 1) try res.targets.append(gpa, args[i]);
                break;
            }
            const body = arg[2..];
            const eq = std.mem.findScalar(u8, body, '=');
            const name = if (eq) |e| body[0..e] else body;
            const inline_val = if (eq) |e| body[e + 1 ..] else null;
            if (inline_val != null and !longTakesValue(name)) {
                // optparse matches the name first: an unknown one is still
                // "invalid option", a known flag "takes no arguments".
                var scratch: Options = .{};
                try applyLong(&scratch, name, "", diag);
                diag.text = name;
                return error.UnexpectedValue;
            }
            var consumed_next = false;
            const val = inline_val orelse blk: {
                if (longTakesValue(name)) {
                    if (i + 1 >= args.len) {
                        diag.text = name;
                        return error.MissingValue;
                    }
                    consumed_next = true;
                    break :blk args[i + 1];
                }
                break :blk "";
            };
            try applyLong(&res.opts, name, val, diag);
            if (consumed_next) i += 1;
        } else if (arg.len >= 2 and arg[0] == '-') {
            var j: usize = 1;
            while (j < arg.len) : (j += 1) {
                const c = arg[j];
                if (shortTakesValue(c)) {
                    const val = if (j + 1 < arg.len) arg[j + 1 ..] else blk: {
                        if (i + 1 >= args.len) {
                            // fping/optparse reports the bare option letter.
                            diag.text = arg[j .. j + 1];
                            return error.MissingValue;
                        }
                        i += 1;
                        break :blk args[i];
                    };
                    try applyShortValue(&res.opts, c, val, diag);
                    break;
                }
                diag.text = arg[j .. j + 1];
                try applyShortFlag(&res.opts, c);
            }
        } else {
            try res.targets.append(gpa, arg);
        }
    }
    return res;
}

fn applyShortFlag(o: *Options, c: u8) ParseError!void {
    switch (c) {
        '4' => o.ipv4_only = true,
        '6' => o.ipv6_only = true,
        'a' => o.show_alive = true,
        'A' => o.by_addr = true,
        'd' => o.rdns = true,
        'D' => o.timestamp = true,
        'e' => o.elapsed = true,
        'g' => o.generate = true,
        'h' => o.help = true,
        'J' => o.json = true,
        'l' => o.loop = true,
        'm' => o.all_addrs = true,
        'M' => o.dont_frag = true,
        'n' => o.name_lookup = true,
        'N' => o.netdata = true,
        'o' => o.outage = true,
        'q' => o.quiet = true,
        'R' => o.random_data = true,
        's' => o.stats = true,
        'u' => o.show_unreach = true,
        'v' => o.version = true,
        else => return error.UnknownOption,
    }
}

fn applyShortValue(o: *Options, c: u8, val: []const u8, diag: *Diagnostic) ParseError!void {
    diag.text = val;
    switch (c) {
        'b' => {
            o.size = std.fmt.parseInt(u32, val, 10) catch return error.InvalidValue;
            o.size_set = true;
        },
        // fping: (float)strtod_strict(arg, FLT_MAX).
        'B' => o.backoff = @floatCast(try parseStrictF(val, std.math.floatMax(f32))),
        // fping rejects a zero count/threshold with usage(1), and (3c88c13)
        // a count above INT_MAX.
        'c' => o.count = try parseCount(val),
        'C' => {
            o.count = try parseCount(val);
            o.report_all_rtts = true;
        },
        'f' => o.file = val,
        // fping: ttl 0 -> usage(1); > 255 -> "ttl N out of range" (main.validate).
        'H' => o.ttl = try parseNonZero(val),
        'i' => o.interval_ns = try parseMs(val),
        'I' => o.iface = val,
        'k' => o.fwmark = std.fmt.parseInt(u32, val, 10) catch return error.InvalidValue,
        'O' => o.tos = std.fmt.parseInt(u8, val, 10) catch return error.InvalidValue,
        'p' => o.period_ns = try parseMs(val),
        'Q' => try parseSquiet(o, val),
        'r' => o.retries = std.fmt.parseInt(u16, val, 10) catch return error.InvalidValue,
        'S' => o.src_addr = val,
        't' => o.timeout_ns = try parseMs(val),
        'x' => o.reachable = try parseNonZero(val),
        'X' => {
            o.reachable = try parseNonZero(val);
            o.fast_reachable = true;
        },
        else => unreachable,
    }
}

fn longTakesValue(name: []const u8) bool {
    const value_longs = [_][]const u8{
        "size",   "backoff",   "count",  "vcount",           "file",
        "ttl",    "interval",  "iface",  "fwmark",           "tos",
        "period", "retry",     "src",    "seqmap-timeout",   "timeout",
        "squiet", "reachable", "oiface", "timestamp-format", "fast-reachable",
    };
    for (value_longs) |v| if (std.mem.eql(u8, name, v)) return true;
    return false;
}

fn applyLong(o: *Options, name: []const u8, val: []const u8, diag: *Diagnostic) ParseError!void {
    diag.text = name;
    if (std.mem.eql(u8, name, "ipv4")) {
        o.ipv4_only = true;
    } else if (std.mem.eql(u8, name, "ipv6")) {
        o.ipv6_only = true;
    } else if (std.mem.eql(u8, name, "size")) {
        try applyShortValue(o, 'b', val, diag);
    } else if (std.mem.eql(u8, name, "backoff")) {
        try applyShortValue(o, 'B', val, diag);
    } else if (std.mem.eql(u8, name, "count")) {
        try applyShortValue(o, 'c', val, diag);
    } else if (std.mem.eql(u8, name, "vcount")) {
        try applyShortValue(o, 'C', val, diag);
    } else if (std.mem.eql(u8, name, "file")) {
        o.file = val;
    } else if (std.mem.eql(u8, name, "generate")) {
        o.generate = true;
    } else if (std.mem.eql(u8, name, "ttl")) {
        try applyShortValue(o, 'H', val, diag);
    } else if (std.mem.eql(u8, name, "interval")) {
        try applyShortValue(o, 'i', val, diag);
    } else if (std.mem.eql(u8, name, "iface")) {
        o.iface = val;
    } else if (std.mem.eql(u8, name, "oiface")) {
        o.oiface = val;
    } else if (std.mem.eql(u8, name, "fwmark")) {
        try applyShortValue(o, 'k', val, diag);
    } else if (std.mem.eql(u8, name, "loop")) {
        o.loop = true;
    } else if (std.mem.eql(u8, name, "all")) {
        o.all_addrs = true;
    } else if (std.mem.eql(u8, name, "dontfrag")) {
        o.dont_frag = true;
    } else if (std.mem.eql(u8, name, "frag")) {
        o.frag = true;
    } else if (std.mem.eql(u8, name, "tos")) {
        try applyShortValue(o, 'O', val, diag);
    } else if (std.mem.eql(u8, name, "period")) {
        try applyShortValue(o, 'p', val, diag);
    } else if (std.mem.eql(u8, name, "retry")) {
        try applyShortValue(o, 'r', val, diag);
    } else if (std.mem.eql(u8, name, "random")) {
        o.random_data = true;
    } else if (std.mem.eql(u8, name, "src")) {
        o.src_addr = val;
    } else if (std.mem.eql(u8, name, "seqmap-timeout")) {
        // Accepted for compatibility; this port frees sequence slots when
        // the probe timeout fires, so there is no separate seqmap window
        // (see pinger.zig module docs).
        _ = try parseMs(val);
    } else if (std.mem.eql(u8, name, "timeout")) {
        try applyShortValue(o, 't', val, diag);
    } else if (std.mem.eql(u8, name, "check-source")) {
        o.check_source = true;
    } else if (std.mem.eql(u8, name, "icmp-timestamp")) {
        o.icmp_timestamp = true;
    } else if (std.mem.eql(u8, name, "alive")) {
        o.show_alive = true;
    } else if (std.mem.eql(u8, name, "addr") or std.mem.eql(u8, name, "address")) {
        o.by_addr = true;
    } else if (std.mem.eql(u8, name, "rdns")) {
        o.rdns = true;
    } else if (std.mem.eql(u8, name, "timestamp")) {
        o.timestamp = true;
    } else if (std.mem.eql(u8, name, "timestamp-format")) {
        if (std.mem.eql(u8, val, "ctime")) {
            o.timestamp_format = .ctime;
        } else if (std.mem.eql(u8, val, "iso")) {
            o.timestamp_format = .iso;
        } else if (std.mem.eql(u8, val, "rfc3339")) {
            o.timestamp_format = .rfc3339;
        } else {
            diag.text = val;
            return error.InvalidValue;
        }
    } else if (std.mem.eql(u8, name, "elapsed")) {
        o.elapsed = true;
    } else if (std.mem.eql(u8, name, "json")) {
        o.json = true;
    } else if (std.mem.eql(u8, name, "name")) {
        o.name_lookup = true;
    } else if (std.mem.eql(u8, name, "netdata")) {
        o.netdata = true;
    } else if (std.mem.eql(u8, name, "outage")) {
        o.outage = true;
    } else if (std.mem.eql(u8, name, "quiet")) {
        o.quiet = true;
    } else if (std.mem.eql(u8, name, "squiet")) {
        try parseSquiet(o, val);
    } else if (std.mem.eql(u8, name, "stats")) {
        o.stats = true;
    } else if (std.mem.eql(u8, name, "unreach")) {
        o.show_unreach = true;
    } else if (std.mem.eql(u8, name, "version")) {
        o.version = true;
    } else if (std.mem.eql(u8, name, "reachable")) {
        try applyShortValue(o, 'x', val, diag);
    } else if (std.mem.eql(u8, name, "fast-reachable")) {
        try applyShortValue(o, 'X', val, diag);
    } else if (std.mem.eql(u8, name, "print-tos")) {
        o.print_tos = true;
    } else if (std.mem.eql(u8, name, "print-ttl")) {
        o.print_ttl = true;
    } else if (std.mem.eql(u8, name, "print-reply-dst")) {
        o.print_reply_dst = true;
    } else if (std.mem.eql(u8, name, "help")) {
        o.help = true;
    } else {
        return error.UnknownOption;
    }
}

fn parseNonZero(val: []const u8) ParseError!u32 {
    const n = std.fmt.parseInt(u32, val, 10) catch return error.InvalidValue;
    if (n == 0) return error.InvalidValue;
    return n;
}

/// fping 3c88c13 strtod_strict(): usage(1) for a leading '-' (so "-0" and
/// "-nan" too), NaN, Inf, and anything above `max`. (Leading whitespace,
/// which strtod would skip, is rejected here as an invalid number.)
fn parseStrictF(val: []const u8, max: f64) ParseError!f64 {
    if (val.len > 0 and val[0] == '-') return error.InvalidValue;
    const v = std.fmt.parseFloat(f64, val) catch return error.InvalidValue;
    // Negated comparison also rejects NaN.
    if (!(v >= 0.0 and v <= max)) return error.InvalidValue;
    return v;
}

/// -c/-C: non-zero and at most INT_MAX (fping 3c88c13).
fn parseCount(val: []const u8) ParseError!u32 {
    const n = try parseNonZero(val);
    if (n > std.math.maxInt(i32)) return error.InvalidValue;
    return n;
}

/// Milliseconds option (-i, -p, -t, --seqmap-timeout) as nanoseconds.
/// zig-fping divergence: the cap is 1e9 ms (fping's MAX_OPT_TIME_VAL_MS is
/// INT64_MAX/2e6 ms); nothing sensible needs more, and it keeps every
/// downstream ns computation far from overflow.
fn parseMs(val: []const u8) ParseError!u64 {
    const ms = try parseStrictF(val, 1e9);
    return @intFromFloat(ms * std.time.ns_per_ms);
}

fn parseSquiet(o: *Options, val: []const u8) ParseError!void {
    var spec = val;
    if (std.mem.findScalar(u8, spec, ',')) |comma| {
        if (!std.mem.eql(u8, spec[comma + 1 ..], "cumulative")) return error.InvalidValue;
        o.cumulative = true;
        spec = spec[0..comma];
    }
    const secs = std.fmt.parseFloat(f64, spec) catch return error.InvalidValue;
    if (std.math.isNan(secs) or secs <= 0 or secs > 1e6) return error.InvalidValue;
    o.squiet_ns = @intFromFloat(secs * std.time.ns_per_s);
    o.quiet = true;
}

test "short flags cluster and values" {
    const gpa = std.testing.allocator;
    var diag: Diagnostic = .{};
    var r = try parse(gpa, &.{ "-aq", "-c3", "-t", "250", "10.0.0.1" }, &diag);
    defer r.deinit(gpa);
    try std.testing.expect(r.opts.show_alive);
    try std.testing.expect(r.opts.quiet);
    try std.testing.expectEqual(@as(?u32, 3), r.opts.count);
    try std.testing.expectEqual(@as(?u64, 250 * std.time.ns_per_ms), r.opts.timeout_ns);
    try std.testing.expectEqual(@as(usize, 1), r.targets.items.len);
}

test "long options with = and separate value" {
    const gpa = std.testing.allocator;
    var diag: Diagnostic = .{};
    var r = try parse(gpa, &.{ "--count=2", "--period", "100", "--icmp-timestamp", "host" }, &diag);
    defer r.deinit(gpa);
    try std.testing.expectEqual(@as(?u32, 2), r.opts.count);
    try std.testing.expectEqual(@as(u64, 100 * std.time.ns_per_ms), r.opts.period_ns);
    try std.testing.expect(r.opts.icmp_timestamp);
}

test "--print-reply-dst is a flag without short form or value" {
    var diag: Diagnostic = .{};
    var r = try parse(std.testing.allocator, &.{ "--print-reply-dst", "h" }, &diag);
    defer r.deinit(std.testing.allocator);
    try std.testing.expect(r.opts.print_reply_dst);
    try std.testing.expectError(error.UnexpectedValue, parse(std.testing.allocator, &.{ "--print-reply-dst=1", "h" }, &diag));
    try std.testing.expectEqualStrings("print-reply-dst", diag.text);
    try std.testing.expectError(error.UnknownOption, parse(std.testing.allocator, &.{ "--no-such-flag=1", "h" }, &diag));
}

test "--frag is a flag without short form or value" {
    const gpa = std.testing.allocator;
    var diag: Diagnostic = .{};
    var r = try parse(gpa, &.{ "--frag", "host" }, &diag);
    defer r.deinit(gpa);
    try std.testing.expect(r.opts.frag);
    try std.testing.expect(!r.opts.dont_frag);
}

test "squiet with cumulative" {
    const gpa = std.testing.allocator;
    var diag: Diagnostic = .{};
    var r = try parse(gpa, &.{ "-Q", "5,cumulative", "-l", "h" }, &diag);
    defer r.deinit(gpa);
    try std.testing.expectEqual(@as(?u64, 5 * std.time.ns_per_s), r.opts.squiet_ns);
    try std.testing.expect(r.opts.cumulative);
    try std.testing.expect(r.opts.quiet);
    try std.testing.expect(r.opts.loop);
}

test "errors" {
    const gpa = std.testing.allocator;
    var diag: Diagnostic = .{};
    try std.testing.expectError(error.UnknownOption, parse(gpa, &.{"--bogus"}, &diag));
    try std.testing.expectError(error.MissingValue, parse(gpa, &.{"-c"}, &diag));
    try std.testing.expectError(error.InvalidValue, parse(gpa, &.{ "-c", "x" }, &diag));
    {
        var r = try parse(gpa, &.{ "--oiface", "eth0", "h" }, &diag);
        defer r.deinit(gpa);
        try std.testing.expectEqualStrings("eth0", r.opts.oiface.?);
    }
}

test {
    // Fuzz harness, seed corpus and reach test (test-only file).
    _ = @import("options_fuzz.zig");
}

test "double dash ends options" {
    const gpa = std.testing.allocator;
    var diag: Diagnostic = .{};
    var r = try parse(gpa, &.{ "-q", "--", "-weird-name" }, &diag);
    defer r.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), r.targets.items.len);
    try std.testing.expectEqualStrings("-weird-name", r.targets.items[0]);
}

test "strict float options reject minus zero, Inf and NaN like fping 3c88c13" {
    const gpa = std.testing.allocator;
    var diag: Diagnostic = .{};
    for ([_][]const u8{ "-i", "-p", "-t", "-B" }) |opt| {
        for ([_][]const u8{ "-0", "-0.0", "-1", "inf", "-inf", "Infinity", "nan", "-nan", "1e999" }) |v| {
            try std.testing.expectError(error.InvalidValue, parse(gpa, &.{ opt, v, "h" }, &diag));
        }
    }
    try std.testing.expectError(error.InvalidValue, parse(gpa, &.{ "--seqmap-timeout=-0", "h" }, &diag));
    try std.testing.expectError(error.InvalidValue, parse(gpa, &.{ "--seqmap-timeout", "inf", "h" }, &diag));
    // -B is capped at FLT_MAX; 1e39 overflows a float.
    try std.testing.expectError(error.InvalidValue, parse(gpa, &.{ "-B", "1e39", "h" }, &diag));
    var r = try parse(gpa, &.{ "-B", "2.5", "-p", "0", "-i", "0", "-t", "0", "h" }, &diag);
    defer r.deinit(gpa);
    try std.testing.expectEqual(@as(f32, 2.5), r.opts.backoff);
    try std.testing.expectEqual(@as(u64, 0), r.opts.period_ns);
    try std.testing.expectEqual(@as(?u64, 0), r.opts.timeout_ns);
}

test "-c and -C above INT_MAX are usage errors" {
    const gpa = std.testing.allocator;
    var diag: Diagnostic = .{};
    for ([_][]const u8{ "-c", "-C", "--count", "--vcount" }) |opt| {
        try std.testing.expectError(error.InvalidValue, parse(gpa, &.{ opt, "2147483648", "h" }, &diag));
        try std.testing.expectError(error.InvalidValue, parse(gpa, &.{ opt, "4294967295", "h" }, &diag));
        try std.testing.expectError(error.InvalidValue, parse(gpa, &.{ opt, "0", "h" }, &diag));
    }
    var r = try parse(gpa, &.{ "-c", "2147483647", "h" }, &diag);
    defer r.deinit(gpa);
    try std.testing.expectEqual(@as(?u32, 2147483647), r.opts.count);
}

test "NaN timing values are usage errors, not panics" {
    const gpa = std.testing.allocator;
    var diag: Diagnostic = .{};
    for ([_][]const u8{ "-i", "-p", "-t", "-Q" }) |opt| {
        for ([_][]const u8{ "nan", "NaN", "-nan" }) |v| {
            try std.testing.expectError(error.InvalidValue, parse(gpa, &.{ opt, v, "h" }, &diag));
        }
    }
    try std.testing.expectError(error.InvalidValue, parse(gpa, &.{ "--seqmap-timeout=nan", "h" }, &diag));
}

test "size and ttl keep out-of-range values for fping's messages" {
    const gpa = std.testing.allocator;
    var diag: Diagnostic = .{};
    var r = try parse(gpa, &.{ "-b", "70000", "-H", "300", "h" }, &diag);
    defer r.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 70000), r.opts.size);
    try std.testing.expect(r.opts.size_set);
    try std.testing.expectEqual(@as(?u32, 300), r.opts.ttl);
    // fping: -H 0 is usage(1).
    try std.testing.expectError(error.InvalidValue, parse(gpa, &.{ "-H", "0", "h" }, &diag));
}
