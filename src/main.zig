//! zfping — fping-compatible CLI front-end for the zig-fping library.
//!
//! Output formats, option semantics and exit codes mirror fping (see
//! src/output.c and src/fping.c in the fping distribution). Differences
//! that could not be implemented in 0.1.0 carry comments explaining why.
//!
//! This file holds CLI orchestration only: argument handling, target
//! resolution and the run loop. Shared state lives in cli/context.zig, the
//! per-probe/interval output in cli/output.zig, the final reports in
//! cli/stats.zig and signal handling in cli/signals.zig.

const std = @import("std");
const Io = std.Io;
const fping = @import("zig_fping");
const options_mod = @import("cli/options.zig");
const generate = @import("cli/generate.zig");
const context = @import("cli/context.zig");
const output = @import("cli/output.zig");
const stats = @import("cli/stats.zig");
const signals = @import("cli/signals.zig");
const hosts = @import("cli/hosts.zig");

const Ctx = context.Ctx;
const TargetState = context.TargetState;
const realNowNs = context.realNowNs;
const exit_unreachable = context.exit_unreachable;
const exit_noaddress = context.exit_noaddress;
const exit_usage = context.exit_usage;
const exit_internal = context.exit_internal;

const version_string = "zfping 0.3.0 (Zig port of fping, https://fping.org)";

/// Program name for error prefixes — argv[0] as invoked, like fping's
/// global `prog`. Set early in main().
var prog: []const u8 = "zfping";

const usage_text =
    \\Usage: zfping [options] [targets...]
    \\
    \\Probing options:
    \\   -4, --ipv4         only ping IPv4 addresses
    \\   -6, --ipv6         only ping IPv6 addresses
    \\   -b, --size=BYTES   amount of ping data to send, in bytes (default: 56)
    \\   -B, --backoff=N    set exponential backoff factor to N (default: 1.5)
    \\   -c, --count=N      count mode: send N pings to each target and report stats
    \\   -f, --file=FILE    read list of targets from a file ( - means stdin)
    \\   -g, --generate     generate target list (only if no -f specified)
    \\                      (give start and end IP in the target list, or a CIDR address)
    \\                      (ex. zfping -g 192.168.1.0 192.168.1.255 or zfping -g 192.168.1.0/24)
    \\   -H, --ttl=N        set the IP TTL value (Time To Live hops)
    \\   -i, --interval=MSEC  interval between sending ping packets (default: 10 ms)
    \\   -I, --iface=IFACE  bind to a particular interface
    \\       --oiface=IFACE  send pings via a specific outgoing interface (receive from any)
    \\   -k, --fwmark=FWMARK set the routing mark
    \\   -l, --loop         loop mode: send pings forever
    \\   -m, --all          use all IPs of provided hostnames (e.g. IPv4 and IPv6), use with -A
    \\   -M, --dontfrag     set the Don't Fragment flag
    \\       --frag         set the Fragment flag
    \\   -O, --tos=N        set the type of service (tos) flag on the ICMP packets
    \\   -p, --period=MSEC  interval between ping packets to one target (in ms)
    \\                      (in loop and count modes, default: 1000 ms)
    \\   -r, --retry=N      number of retries (default: 3)
    \\   -R, --random       random packet data (to foil link data compression)
    \\   -S, --src=IP       set source address
    \\       --seqmap-timeout=MSEC sequence number mapping timeout (default: 10000 ms)
    \\   -t, --timeout=MSEC individual target initial timeout (default: 500 ms,
    \\                      except with -l/-c/-C, where it's the -p period up to 2000 ms)
    \\       --check-source discard replies not from target address
    \\       --icmp-timestamp use ICMP Timestamp instead of ICMP Echo
    \\
    \\Output options:
    \\   -a, --alive        show targets that are alive
    \\   -A, --addr         show targets by address
    \\   -C, --vcount=N     same as -c, report results (not stats) in verbose format
    \\   -d, --rdns         show targets by name (force reverse-DNS lookup)
    \\   -D, --timestamp    print timestamp before each output line
    \\       --timestamp-format=FORMAT  show timestamp in the given format (-D required): ctime|iso|rfc3339
    \\   -e, --elapsed      show elapsed time on return packets
    \\   -J, --json         output in JSON format (-c, -C, or -l required)
    \\   -n, --name         show targets by name (reverse-DNS lookup for target IPs)
    \\   -N, --netdata      output compatible for netdata (-l -Q are required)
    \\   -o, --outage       show the accumulated outage time (lost packets * packet interval)
    \\   -q, --quiet        quiet (don't show per-target/per-ping results)
    \\   -Q, --squiet=SECS[,cumulative]  same as -q, but add interval summary every SECS seconds,
    \\                                   with 'cumulative', print stats since beginning
    \\   -s, --stats        print final stats
    \\   -u, --unreach      show targets that are unreachable
    \\   -v, --version      show version
    \\   -x, --reachable=N  shows if >=N hosts are reachable or not
    \\   -X, --fast-reachable=N exits true immediately when N hosts are found
    \\       --print-tos    show received TOS value
    \\       --print-ttl    show IP TTL value
    \\       --print-reply-dst show the destination address of the received reply packet
    \\   -h, --help         show this help
    \\
;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len > 0) prog = args[0];

    var stdout_buffer: [8192]u8 = undefined;
    var stdout_writer: Io.File.Writer = .init(.stdout(), init.io, &stdout_buffer);
    const out = &stdout_writer.interface;

    var stderr_buffer: [8192]u8 = undefined;
    var stderr_writer: Io.File.Writer = .init(.stderr(), init.io, &stderr_buffer);
    const err = &stderr_writer.interface;

    var diag: options_mod.Diagnostic = .{};
    const parsed = options_mod.parse(arena, args[1..], &diag) catch |e| {
        // fping's optparse errors print "<argv0>: <msg> -- '<opt>'" plus a
        // hint line and exit 1; invalid option *values* go through usage(1),
        // which dumps the whole usage text to stderr. The hint names "fping"
        // literally (so does upstream regardless of argv[0]).
        switch (e) {
            error.UnknownOption, error.MissingValue, error.UnexpectedValue => {
                const what: []const u8 = switch (e) {
                    error.UnknownOption => "invalid option",
                    error.MissingValue => "option requires an argument",
                    else => "option takes no arguments",
                };
                err.print("{s}: {s} -- '{s}'\n", .{ args[0], what, diag.text }) catch {};
                err.writeAll("see 'fping -h' for usage information\n") catch {};
                err.flush() catch {};
                std.process.exit(exit_usage);
            },
            error.InvalidValue => usageError(err),
            error.OutOfMemory => return e,
        }
    };
    const opts = parsed.opts;

    if (opts.help) {
        try out.writeAll(usage_text);
        try out.flush();
        return;
    }
    if (opts.version) {
        try out.print("{s}\n", .{version_string});
        try out.flush();
        return;
    }

    validate(opts, err);

    // ---- Engine configuration ------------------------------------------
    const count_mode = opts.count != null;
    const probes: u32 = opts.count orelse 1;
    // fping auto-tunes the timeout in count/loop modes: period capped at 2 s.
    const timeout_ns = opts.timeout_ns orelse if (count_mode or opts.loop)
        @min(opts.period_ns, 2000 * std.time.ns_per_ms)
    else
        500 * std.time.ns_per_ms;

    var cfg: fping.Config = .{
        .mode = if (opts.loop) .loop else if (count_mode) .count else .alive,
        .count = @intCast(@min(probes, std.math.maxInt(u16))),
        .retries = opts.retries,
        .interval_ns = opts.interval_ns,
        .perhost_interval_ns = opts.period_ns,
        .timeout_ns = timeout_ns,
        .backoff_factor = opts.backoff,
        .payload_size = @intCast(opts.size), // <= max_ping_data (validate)
        .random_payload = opts.random_data,
        .icmp_timestamp = opts.icmp_timestamp,
        .check_source = opts.check_source,
        .seqmap_timeout_ns = opts.seqmap_timeout_ns,
        .recv_dst = opts.print_reply_dst,
        .ttl = if (opts.ttl) |t| @intCast(t) else null, // <= 255 (validate)
        .tos = opts.tos,
        .pmtu = if (opts.dont_frag) .dont_fragment else if (opts.frag) .fragment else .default,
        .fwmark = opts.fwmark,
        .iface = opts.iface,
        .oiface = opts.oiface,
    };
    // Linux DGRAM ping sockets only transmit ICMP_ECHO; timestamp requests
    // need a raw socket (CAP_NET_RAW), same as fping under the hood.
    if (opts.icmp_timestamp) cfg.socket_mode = .raw;
    if (opts.src_addr) |src| {
        const addr = fping.Addr.parse(src) catch
            failUsage(err, "can't parse source address: {s}", .{src});
        switch (addr) {
            .v4 => cfg.source4 = addr,
            .v6 => cfg.source6 = addr,
        }
    }

    var pinger = fping.Pinger.init(arena, cfg) catch |e|
        failInternal(err, "cannot initialize pinger: {s}", .{@errorName(e)});
    defer pinger.deinit();

    // ---- Sockets ---------------------------------------------------------
    // fping opens both ICMP sockets before it reads a target, and resolves
    // names only in a family whose socket opened (1d5795c): a single-stack
    // host pings "localhost" over the family it has instead of failing.
    const plan = openSockets(&pinger, opts) catch |e| runFailed(err, opts, e);

    // ---- Build the raw target list ------------------------------------
    // fping treats file/generate/cmdline conflicts and bad -g arguments as
    // usage(1) errors (usage dump, exit 1).
    var raw_targets: std.ArrayList([]const u8) = .empty;
    var gen_diag: generate.Diagnostic = .{};
    if (opts.generate) {
        if (opts.file != null) usageError(err);
        switch (parsed.targets.items.len) {
            1 => generate.addCidr(arena, &raw_targets, parsed.targets.items[0], plan.family, &gen_diag) catch |e|
                generateFail(err, .cidr, e, gen_diag),
            2 => generate.addRange(arena, &raw_targets, parsed.targets.items[0], parsed.targets.items[1], plan.family, &gen_diag) catch |e|
                generateFail(err, .range, e, gen_diag),
            else => usageError(err),
        }
    } else if (opts.file) |path| {
        if (parsed.targets.items.len > 0) usageError(err);
        try readTargetFile(arena, init.io, &raw_targets, path, err);
    } else if (parsed.targets.items.len > 0) {
        try raw_targets.appendSlice(arena, parsed.targets.items);
    } else {
        // fping reads targets from stdin when none are given.
        try readTargetFile(arena, init.io, &raw_targets, "-", err);
    }
    // fping (`if (!num_hosts) exit(num_noaddress ? 2 : 1)`): an empty target
    // list (-g with end < start, an empty or comment-only file or stdin) exits
    // silently with 1; nothing has been looked up yet, so never 2 here.
    if (raw_targets.items.len == 0) std.process.exit(exit_usage);

    // ---- Resolve targets -------------------------------------------------
    var states: std.ArrayList(TargetState) = .empty;
    var num_noaddress: u32 = 0;
    var hosts_file: HostsFile = .{ .gpa = arena };
    for (raw_targets.items) |name| {
        const family_filter: ?Io.net.IpAddress.Family = if (plan.family) |f| switch (f) {
            .v4 => .ip4,
            .v6 => .ip6,
        } else null;
        var addrs_buf: [32]fping.Addr = undefined;
        const addrs = resolveTarget(init.io, &hosts_file, name, family_filter, opts.all_addrs, &addrs_buf) catch |e| {
            // fping warns via print_warning (stderr, suppressed by -q) with
            // the gai_strerror text; map std lookup errors onto those.
            if (!opts.quiet) {
                err.print("{s}: {s}\n", .{ name, gaiReason(e) }) catch {};
                // Flushed here: under -J nothing else may flush stderr, and
                // fping's line precedes the JSON warning on stdout.
                err.flush() catch {};
            }
            // fping (c2b0542): under -J also a JSON warning on stdout, after
            // the stderr line and regardless of -q.
            if (opts.json) {
                context.writeJsonWarning(out, name, gaiReason(e)) catch {};
                out.flush() catch {};
            }
            num_noaddress += 1;
            continue;
        };
        const numeric = if (fping.Addr.parseNumericHost(name)) |_| true else |_| false;
        for (addrs) |addr| {
            _ = try pinger.addTargetAddr(addr);
            // Display name mirrors fping's add_name(): printname is the
            // target as typed, replaced by reverse DNS for -d (always) or
            // -n (numeric targets only); -A shows the numeric address, or
            // "printname (addr)" when combined with -n/-d. -m alone keeps
            // the printname for every resolved address.
            var printname = name;
            if (opts.rdns or (opts.name_lookup and numeric)) {
                var name_buf: [256]u8 = undefined;
                if (fping.rdns.lookupPtr(rdnsAddress(addr), &name_buf, .{}) catch null) |ptr_name| {
                    printname = try arena.dupe(u8, ptr_name);
                }
            }
            const display: []const u8 = if (opts.by_addr) blk: {
                const addr_str = try arena.print("{f}", .{addr});
                break :blk if (opts.name_lookup or opts.rdns)
                    try arena.print("{s} ({s})", .{ printname, addr_str })
                else
                    addr_str;
            } else printname;
            var st: TargetState = .{ .name = display };
            if (opts.netdata) {
                const id = try arena.dupe(u8, display);
                for (id) |*c| {
                    if (!std.ascii.isAlphanumeric(c.*)) c.* = '_';
                }
                st.netdata_id = id;
            }
            try states.append(arena, st);
        }
    }
    if (pinger.targetCount() == 0) {
        err.flush() catch {};
        std.process.exit(exit_noaddress);
    }
    // fping binds -S only now, after the targets (and their warnings).
    if (plan.deferred) |e| runFailed(err, opts, e);

    var local_tz = fping.LocalTz.load(arena);
    defer local_tz.deinit();

    var ctx: Ctx = .{
        .gpa = arena,
        .opts = opts,
        .out = out,
        .err = err,
        .pinger = &pinger,
        .states = states.items,
        .tz = &local_tz,
        .per_recv = (count_mode or opts.loop) and !opts.quiet,
        // fping prints "is alive"/"is unreachable" verbosity by default;
        // -a/-u/-q/-x/-X and count/loop modes suppress it (-N and -J do
        // not on their own — they are gated by -l/-c upstream).
        .verbose = !(opts.show_alive or opts.show_unreach or opts.quiet or
            opts.reachable != null or count_mode or opts.loop),
        .num_noaddress = num_noaddress,
        .start_real_ns = realNowNs(),
    };
    for (ctx.states) |*st| ctx.name_pad = @max(ctx.name_pad, st.name.len);
    if (opts.report_all_rtts) {
        for (ctx.states) |*st| {
            st.vcount_rtts = try arena.alloc(?u64, probes);
            @memset(st.vcount_rtts, null);
        }
    }
    if (opts.squiet_ns) |q| ctx.next_report_ns = fping.monoNow() + @as(i64, @intCast(q));

    pinger.setResultCallback(&ctx, output.onOutcome);
    signals.installSignals(&pinger);

    runEngine(&pinger, &ctx) catch |e| runFailed(err, opts, e);

    // ---- Final reports ---------------------------------------------------
    // Write errors here are almost always EPIPE (output piped into a closed
    // reader, e.g. `zfping ... | head`); die quietly like fping's SIGPIPE.
    stats.finish(&ctx) catch std.process.exit(0);
}

/// fping's main_loop on top of the engine's step API (Pinger.run() would
/// only report back on probe outcomes): after every step a pending SIGQUIT
/// snapshot and a due -Q report (output.afterStep), then a wait that also
/// ends for the next -Q report, or early on a signal — ppoll() is never
/// restarted after a handler, so SIGQUIT/SIGINT take effect at once (fping
/// 24bf78f handles EINTR in select() for the same reason).
fn runEngine(pinger: *fping.Pinger, ctx: *Ctx) !void {
    try pinger.prepare();
    while (true) {
        const deadline = try pinger.step();
        // SIGINT or -X: fping leaves main_loop before any further report.
        if (pinger.stop_requested.load(.monotonic)) return;
        // Write errors (EPIPE into a closed pipe) are ignored here as in
        // the outcome callback; the final report decides how to exit.
        output.afterStep(ctx) catch {};
        var wake = deadline orelse return;
        if (output.nextReportNs(ctx)) |r| wake = @min(wake, r);
        const wait_ns: i64 = @max(wake - fping.monoNow(), 0);
        var ts: std.os.linux.timespec = .{
            .sec = @intCast(@divTrunc(wait_ns, std.time.ns_per_s)),
            .nsec = @intCast(@mod(wait_ns, std.time.ns_per_s)),
        };
        var buf: [2]std.os.linux.pollfd = undefined;
        const fds = pinger.pollFds(&buf);
        _ = std.os.linux.ppoll(fds.ptr, fds.len, &ts, null);
    }
}

/// What openSockets learned: the family names resolve to, and a -S bind
/// failure that fping reports only after resolving the targets.
const SocketPlan = struct {
    /// fping's hints_ai_family: -4/-6, or the only family whose socket
    /// opened; null resolves both.
    family: ?generate.Family,
    deferred: ?anyerror = null,
};

/// fping 5.6 main(): open the socket of every family not ruled out by
/// -4/-6, fail when none opened or the requested one did not ("can't create
/// socket"), and narrow an unspecified family to the one that opened.
fn openSockets(pinger: *fping.Pinger, opts: options_mod.Options) anyerror!SocketPlan {
    const requested: ?generate.Family = if (opts.ipv4_only) .v4 else if (opts.ipv6_only) .v6 else null;
    var plan: SocketPlan = .{ .family = requested };
    var why: ?anyerror = null;
    const ok4 = !opts.ipv6_only and try openFamily(pinger, .v4, &plan, &why);
    const ok6 = !opts.ipv4_only and try openFamily(pinger, .v6, &plan, &why);
    plan.family = narrowFamily(requested, ok4, ok6) catch return why.?;
    return plan;
}

/// fping 5.6 (1d5795c): no socket, or none of the requested family, is
/// "can't create socket"; an unspecified family narrows to the one open.
fn narrowFamily(requested: ?generate.Family, ok4: bool, ok6: bool) error{NoSocket}!?generate.Family {
    if (!ok4 and !ok6) return error.NoSocket;
    if (requested) |f| return if ((f == .v4 and ok4) or (f == .v6 and ok6)) f else error.NoSocket;
    if (!ok4) return .v6;
    if (!ok6) return .v4;
    return null;
}

test "socket availability narrows the resolver family like fping 5.6" {
    const t = std.testing;
    try t.expectEqual(@as(?generate.Family, null), try narrowFamily(null, true, true));
    try t.expectEqual(@as(?generate.Family, .v4), try narrowFamily(null, true, false));
    try t.expectEqual(@as(?generate.Family, .v6), try narrowFamily(null, false, true));
    try t.expectError(error.NoSocket, narrowFamily(null, false, false));
    try t.expectEqual(@as(?generate.Family, .v4), try narrowFamily(.v4, true, false));
    try t.expectError(error.NoSocket, narrowFamily(.v4, false, true));
    try t.expectEqual(@as(?generate.Family, .v6), try narrowFamily(.v6, false, true));
    try t.expectError(error.NoSocket, narrowFamily(.v6, true, false));
}

/// Open one family's socket. A family the host cannot open (no permission,
/// no kernel support) is fping's `socketN < 0`: not fatal by itself. The
/// first reason is kept for the message, a permission problem preferred
/// (its hint is the actionable one).
fn openFamily(pinger: *fping.Pinger, fam: generate.Family, plan: *SocketPlan, why: *?anyerror) anyerror!bool {
    pinger.openSocket(fam) catch |e| switch (e) {
        error.PermissionDenied, error.AddressFamilyUnsupported => {
            if (why.* == null or e == error.PermissionDenied) why.* = e;
            return false;
        },
        // fping opened this socket; only its -S bind failed, which fping
        // reports after the targets are resolved.
        error.SourceAddressBind => {
            plan.deferred = e;
            return true;
        },
        else => return e,
    };
    return true;
}

fn runFailed(err: *Io.Writer, opts: options_mod.Options, e: anyerror) noreturn {
    switch (e) {
        // fping's crash_and_burn() line first (exit 4), then what to do.
        error.AddressFamilyUnsupported => failInternal(err, "can't create socket (must run as root?)", .{}),
        error.PermissionDenied => failInternal(err,
            \\can't create socket (must run as root?)
            \\hint: allow unprivileged ping sockets:
            \\  sudo sysctl -w net.ipv4.ping_group_range="0 2147483647"
            \\or grant the binary raw-socket capability:
            \\  sudo setcap cap_net_raw+ep zfping
        , .{}),
        error.UnknownInterface => failUsage(err, "unknown interface '{s}'", .{opts.oiface orelse "?"}),
        error.InterfaceBind => failInternal(err, "cannot bind to interface (needs CAP_NET_RAW): {s}", .{opts.iface orelse "?"}),
        error.SourceAddressBind => failInternal(err, "cannot bind source address: {s}", .{opts.src_addr orelse "?"}),
        else => failInternal(err, "run failed: {s}", .{@errorName(e)}),
    }
}

fn validate(opts: options_mod.Options, err: *Io.Writer) void {
    if (checkOptions(opts)) |msg| {
        err.print("{s}: {f}\n", .{ prog, msg }) catch {};
        err.flush() catch {};
        std.process.exit(exit_usage);
    }
}

/// fping's MAX_PING_DATA: 65535 - 20 (IPv4 header) - 8 (ICMP header).
const max_ping_data = 65535 - 20 - 8;
/// fping's MIN/MAX_BACKOFF_FACTOR.
const min_backoff = 1.0;
const max_backoff = 5.0;
/// fping's MIN_PERHOST_INTERVAL_MS without --enable-safe-limits (the
/// default build), in ns. MIN_INTERVAL_MS is 0 there, and negative -i
/// values are already usage errors, so the -i check can never fire.
const min_perhost_interval_ns = 1000;

/// One failed post-parse option check; renders the text after "<prog>: ".
const OptionError = union(enum) {
    both_families,
    ttl_range: u32,
    alive_and_unreach,
    oiface_and_iface,
    count_and_loop,
    json_and_netdata,
    json_and_reachable,
    json_mode,
    perhost_interval,
    data_size: u32,
    backoff: f32,
    timestamp_size,
    timestamp_ipv6,
    dontfrag_and_frag,

    pub fn format(self: OptionError, w: *Io.Writer) Io.Writer.Error!void {
        switch (self) {
            .both_families => try w.writeAll("can't specify both -4 and -6"),
            .ttl_range => |t| try w.print("ttl {d} out of range", .{t}),
            .alive_and_unreach => try w.writeAll("specify only one of a, u"),
            .oiface_and_iface => try w.writeAll("specify only --oiface or -I, --iface"),
            .count_and_loop => try w.writeAll("specify only one of c, l"),
            .json_and_netdata => try w.writeAll("specify only one of -J, -N"),
            .json_and_reachable => try w.writeAll("option -J, --json cannot be used with -x or -X"),
            .json_mode => try w.writeAll("option -J, --json requires -c, -C, or -l"),
            // fping prints (float)MIN_PERHOST_INTERVAL_MS with %g.
            .perhost_interval => try w.writeAll("-p must be >= 0.001"),
            .data_size => |n| try w.print("data size {d} not valid, must not be larger than {d}", .{ n, max_ping_data }),
            .backoff => |b| try w.print("backoff factor {d:.1} not valid, must be between 1.0 and 5.0", .{@as(f64, b)}),
            .timestamp_size => try w.writeAll("cannot change ICMP Timestamp size"),
            .timestamp_ipv6 => try w.writeAll("ICMP Timestamp is IPv4 only"),
            .dontfrag_and_frag => try w.writeAll("--dontfrag (-M) and --frag cannot be used together"),
        }
    }
};

/// fping's inline post-parse checks (fping.c main(), v5.5), in fping's
/// order. Messages go to stderr as "<prog>: <message>" with exit 1.
fn checkOptions(opts: options_mod.Options) ?OptionError {
    // fping rejects -4 together with -6 while parsing, i.e. first.
    if (opts.ipv4_only and opts.ipv6_only) return .both_families;
    if (opts.ttl) |t| if (t > 255) return .{ .ttl_range = t };
    if (opts.show_alive and opts.show_unreach) return .alive_and_unreach;
    // Only on fping develop (with --oiface itself, see CHANGELOG); not in
    // v5.5.
    if (opts.oiface != null and opts.iface != null) return .oiface_and_iface;
    if (opts.loop and opts.count != null) return .count_and_loop;
    if (opts.json and opts.netdata) return .json_and_netdata;
    // -x and -X both fill opts.reachable (fping's min_reachable).
    if (opts.json and opts.reachable != null) return .json_and_reachable;
    if (opts.json and !(opts.count != null or opts.loop)) return .json_mode;
    // fping 3c88c13: the 0.001 ms minimum holds for root too.
    if (opts.period_ns < min_perhost_interval_ns) return .perhost_interval;
    if (opts.size > max_ping_data) return .{ .data_size = opts.size };
    // NaN, Inf and negative values never get here: -B goes through the strict
    // float parse (options.parseStrictF).
    if (opts.backoff > max_backoff or opts.backoff < min_backoff) return .{ .backoff = opts.backoff };
    if (opts.icmp_timestamp and opts.size_set) return .timestamp_size;
    if (opts.dont_frag and opts.frag) return .dontfrag_and_frag;
    // fping checks this while parsing, so upstream it only fires when -4/-6
    // precede --icmp-timestamp; we check it order-independently.
    if (opts.icmp_timestamp and opts.ipv6_only) return .timestamp_ipv6;
    // NOTE: fping never validates -N (netdata) prerequisites; -N without
    // -l/-Q simply behaves like a normal run, so neither do we.
    return null;
}

/// fping's usage(1): dump the usage text to stderr and exit 1.
fn usageError(err: *Io.Writer) noreturn {
    err.writeAll(usage_text) catch {};
    err.flush() catch {};
    std.process.exit(exit_usage);
}

/// -g generator failure: fping reports an exceeded MAX_GENERATE with its own
/// message (add_addr_range_ipv4/ipv6) and everything else through usage(1).
fn generateFail(err: *Io.Writer, form: generate.Form, e: generate.Error, diag: generate.Diagnostic) noreturn {
    switch (e) {
        error.Usage => usageError(err),
        error.OutOfMemory => failInternal(err, "out of memory", .{}),
        else => {
            generate.printError(err, prog, form, e, diag) catch {};
            err.flush() catch {};
            std.process.exit(exit_usage);
        },
    }
}

/// fping's inline "<prog>: <message>" + exit(1) error path.
fn failUsage(err: *Io.Writer, comptime fmt: []const u8, args: anytype) noreturn {
    err.print("{s}: " ++ fmt ++ "\n", .{prog} ++ args) catch {};
    err.flush() catch {};
    std.process.exit(exit_usage);
}

fn failInternal(err: *Io.Writer, comptime fmt: []const u8, args: anytype) noreturn {
    err.print("{s}: " ++ fmt ++ "\n", .{prog} ++ args) catch {};
    err.flush() catch {};
    std.process.exit(exit_internal);
}

fn rdnsAddress(addr: fping.Addr) fping.rdns.Address {
    return switch (addr) {
        .v4 => |sa| .{ .v4 = std.mem.toBytes(sa.addr) },
        .v6 => |sa| .{ .v6 = sa.addr },
    };
}

// ---- Target sources -----------------------------------------------------

fn readTargetFile(
    gpa: std.mem.Allocator,
    io: Io,
    list: *std.ArrayList([]const u8),
    path: []const u8,
    err: *Io.Writer,
) !void {
    const max_size = 16 * 1024 * 1024;
    const content = blk: {
        if (std.mem.eql(u8, path, "-")) {
            var buf: [4096]u8 = undefined;
            var reader: Io.File.Reader = .init(.stdin(), io, &buf);
            break :blk reader.interface.allocRemaining(gpa, .limited(max_size)) catch
                failInternal(err, "cannot read stdin", .{});
        }
        const file = Io.Dir.cwd().openFile(io, path, .{}) catch
            failInternal(err, "cannot open target file: {s}", .{path});
        defer file.close(io);
        var buf: [4096]u8 = undefined;
        var reader = file.reader(io, &buf);
        break :blk reader.interface.allocRemaining(gpa, .limited(max_size)) catch
            failInternal(err, "cannot read target file: {s}", .{path});
    };
    var lines = std.mem.tokenizeAny(u8, content, "\r\n");
    while (lines.next()) |line| {
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const first = words.next() orelse continue;
        if (first[0] == '#') continue;
        try list.append(gpa, first);
    }
}

/// Drains `queue` until the producer closes it. Addresses beyond
/// `out_buf.len` are discarded, but still consumed so the producer never
/// blocks on a full queue. Returns the number of addresses stored.
fn collectAddresses(io: Io, queue: *Io.Queue(Io.net.HostName.LookupResult), out_buf: []fping.Addr) usize {
    var n: usize = 0;
    while (queue.getOne(io)) |result| {
        switch (result) {
            .address => |ip| if (n < out_buf.len) {
                out_buf[n] = fping.Addr.fromIpAddress(ip);
                n += 1;
            },
            .canonical_name => {},
        }
    } else |_| {}
    return n;
}

fn produceTestResults(io: Io, queue: *Io.Queue(Io.net.HostName.LookupResult), count: u8) Io.Cancelable!void {
    defer queue.close(io);
    var i: u8 = 0;
    while (i < count) : (i += 1) {
        queue.putOne(io, .{ .address = .{ .ip4 = .{ .bytes = .{ 10, 0, 0, i }, .port = 0 } } }) catch return;
    }
}

test "collectAddresses drains more results than the queue holds" {
    const io = std.testing.io;
    var buf: [4]Io.net.HostName.LookupResult = undefined;
    var queue: Io.Queue(Io.net.HostName.LookupResult) = .init(&buf);
    var fut = try io.concurrent(produceTestResults, .{ io, &queue, @as(u8, 100) });
    var out: [64]fping.Addr = undefined;
    const n = collectAddresses(io, &queue, &out);
    try fut.await(io);
    // 100 produced, out_buf holds 64: the excess is dropped, not blocked on.
    try std.testing.expectEqual(@as(usize, 64), n);
    try std.testing.expectEqual(@as(u8, 63), std.mem.asBytes(&out[63].v4.addr)[3]);
}

/// gai_strerror text for a failed lookup (std lookup errors mapped onto it).
fn gaiReason(e: anyerror) []const u8 {
    return switch (e) {
        error.UnknownHostName, error.NoAddressReturned => "Name or service not known",
        // getaddrinfo's EAI_ADDRFAMILY: a numeric address of the other
        // family than -4/-6 (or a single-stack host) asks for.
        error.AddressFamilyMismatch => "Address family for hostname not supported",
        else => "Temporary failure in name resolution",
    };
}

/// /etc/hosts, read on the first name that is not a numeric address (a
/// -g list never needs it) and kept for the rest of the targets.
const HostsFile = struct {
    gpa: std.mem.Allocator,
    content: ?[]const u8 = null,
    loaded: bool = false,

    /// null when the file cannot be read: glibc's files source then has
    /// nothing, and std's lookup (which reports such errors) takes over.
    fn get(self: *HostsFile, io: Io) ?[]const u8 {
        if (!self.loaded) {
            self.loaded = true;
            self.content = Io.Dir.cwd().readFileAlloc(io, "/etc/hosts", self.gpa, .limited(64 << 20)) catch null;
        }
        return self.content;
    }
};

fn resolveTarget(
    io: Io,
    hosts_file: *HostsFile,
    name: []const u8,
    family: ?Io.net.IpAddress.Family,
    all: bool,
    out_buf: []fping.Addr,
) ![]fping.Addr {
    // Numeric fast path (no DNS).
    if (fping.Addr.parseNumericHost(name)) |addr| {
        if (family) |f| {
            const matches = switch (addr) {
                .v4 => f == .ip4,
                .v6 => f == .ip6,
            };
            if (!matches) return error.AddressFamilyMismatch;
        }
        out_buf[0] = addr;
        return out_buf[0..1];
    } else |_| {}

    // glibc's files source first, with its own rules (cli/hosts.zig); a
    // name it has no address for goes to std's lookup, whose own
    // /etc/hosts pass then finds nothing either and DNS answers.
    if (hosts_file.get(io)) |content| {
        const n = hosts.lookup(content, name, family, out_buf);
        if (n > 0) {
            fping.netutil.sortByDestinationPolicy(out_buf[0..n]) catch {};
            return if (all) out_buf[0..n] else out_buf[0..1];
        }
    }

    const HostName = Io.net.HostName;
    const host = HostName.init(name) catch return error.UnknownHostName;
    var results_buf: [32]HostName.LookupResult = undefined;
    var queue: Io.Queue(HostName.LookupResult) = .init(&results_buf);
    // std documents no upper bound on the number of results (every
    // /etc/hosts line and DNS record is one), and lookup() blocks once the
    // queue is full, so the queue must be drained while lookup runs. A
    // concurrent task is required; Io.async may run lookup inline.
    const lookup_opts: HostName.LookupOptions = .{ .port = 0, .family = family };
    const n = if (io.concurrent(HostName.lookup, .{ host, io, &queue, lookup_opts })) |future| blk: {
        var lookup_future = future;
        defer _ = lookup_future.cancel(io) catch {};
        const count = collectAddresses(io, &queue, out_buf);
        try lookup_future.await(io);
        break :blk count;
    } else |_| blk: {
        // No unit of concurrency (e.g. a single-threaded Io): look up inline
        // as before; only names with more results than the queue holds block.
        try HostName.lookup(host, io, &queue, lookup_opts);
        break :blk collectAddresses(io, &queue, out_buf);
    };
    if (n == 0) return error.UnknownHostName;
    // fping takes getaddrinfo results in order, which glibc sorts per
    // RFC 6724 (e.g. ::1 before 127.0.0.1 for "localhost"); std's lookup
    // returns /etc/hosts and DNS order, so sort here to match.
    // Only an over-long result (> max_sort_addrs) is refused; keep lookup order then.
    fping.netutil.sortByDestinationPolicy(out_buf[0..n]) catch {};
    return if (all) out_buf[0..n] else out_buf[0..1];
}

fn expectOptionError(args: []const []const u8, expected: ?[]const u8) !void {
    var diag: options_mod.Diagnostic = .{};
    var r = try options_mod.parse(std.testing.allocator, args, &diag);
    defer r.deinit(std.testing.allocator);
    const got = checkOptions(r.opts);
    if (expected) |text| {
        var buf: [128]u8 = undefined;
        var w: Io.Writer = .fixed(&buf);
        try w.print("{f}", .{got orelse return error.TestExpectedError});
        try std.testing.expectEqualStrings(text, w.buffered());
    } else {
        try std.testing.expectEqual(@as(?OptionError, null), got);
    }
}

test "post-parse option checks mirror fping v5.5 messages" {
    try expectOptionError(&.{ "-c1", "h" }, null);
    try expectOptionError(&.{ "-H", "255", "-b", "65507", "-B", "5", "h" }, null);
    try expectOptionError(&.{ "-H", "300", "h" }, "ttl 300 out of range");
    try expectOptionError(&.{ "-a", "-u", "h" }, "specify only one of a, u");
    try expectOptionError(&.{ "-I", "lo", "--oiface=lo", "h" }, "specify only --oiface or -I, --iface");
    try expectOptionError(&.{ "-p", "0", "h" }, "-p must be >= 0.001");
    // fping 3c88c13: root gets no exemption from the -p minimum any more.
    try expectOptionError(&.{ "-p", "0.0009", "h" }, "-p must be >= 0.001");
    try expectOptionError(&.{ "-p", "0.001", "h" }, null);
    try expectOptionError(&.{ "-b", "65508", "h" }, "data size 65508 not valid, must not be larger than 65507");
    try expectOptionError(&.{ "-B", "6", "h" }, "backoff factor 6.0 not valid, must be between 1.0 and 5.0");
    try expectOptionError(&.{ "-B", "0.5", "h" }, "backoff factor 0.5 not valid, must be between 1.0 and 5.0");
    try expectOptionError(&.{ "-B", "1", "h" }, null);
    try expectOptionError(&.{ "--icmp-timestamp", "-b", "12", "h" }, "cannot change ICMP Timestamp size");
    try expectOptionError(&.{ "--icmp-timestamp", "h" }, null);
    try expectOptionError(&.{ "-M", "--frag", "h" }, "--dontfrag (-M) and --frag cannot be used together");
    try expectOptionError(&.{ "--frag", "h" }, null);
    try expectOptionError(&.{ "-J", "-N", "-c1", "h" }, "specify only one of -J, -N");
    try expectOptionError(&.{ "-J", "-x", "1", "-c1", "h" }, "option -J, --json cannot be used with -x or -X");
    try expectOptionError(&.{ "-J", "-X", "1", "-c1", "h" }, "option -J, --json cannot be used with -x or -X");
}

test {
    _ = @import("cli/options.zig");
    _ = @import("cli/generate.zig");
    _ = @import("cli/hosts.zig");
    _ = @import("cli/context.zig");
    _ = @import("cli/output.zig");
    _ = @import("cli/stats.zig");
    _ = @import("cli/signals.zig");
    _ = @import("cli/options_alloc_test.zig");
}
