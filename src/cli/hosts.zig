//! Forward /etc/hosts lookup with glibc's nss_files semantics, the first
//! source fping's getaddrinfo consults (`hosts: files ...`). std's lookup
//! reads the file too, but differs from glibc where fping's output shows:
//!
//!  - an IPv4-only lookup (-4, or a host without IPv6 sockets) maps `::1`
//!    lines to 127.0.0.1 and `::ffff:a.b.c.d` lines to a.b.c.d, so
//!    `fping -4 ip6-localhost` pings 127.0.0.1 and `-4 -m localhost`
//!    pings it twice; std skips those lines;
//!  - addresses are parsed with inet_pton: a scoped IPv6 address
//!    ("fe80::1%eth0") or an inet_aton form ("127.1") makes glibc ignore
//!    the line;
//!  - names are matched as given (any bytes, case-insensitively), not
//!    only those std accepts as a host name.

const std = @import("std");
const fping = @import("zig_fping");

pub const Family = std.Io.net.IpAddress.Family;

/// Appends the addresses of every line naming `name` (first field the
/// address, the rest the canonical name and aliases; '#' starts a comment)
/// to `out`, in file order, for `family` (null: both). Addresses beyond
/// `out.len` are dropped. Returns the number stored.
pub fn lookup(content: []const u8, name: []const u8, family: ?Family, out: []fping.Addr) usize {
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw| {
        const line = raw[0 .. std.mem.findScalar(u8, raw, '#') orelse raw.len];
        // glibc splits fields on isspace (space, \t, \n, \v, \f, \r).
        var fields = std.mem.tokenizeAny(u8, line, " \t\x0b\x0c\r");
        const addr_text = fields.next() orelse continue;
        const named = while (fields.next()) |field| {
            if (std.ascii.eqlIgnoreCase(field, name)) break true;
        } else false;
        if (!named) continue;
        const addr = parseLine(addr_text, family) orelse continue;
        if (n < out.len) {
            out[n] = addr;
            n += 1;
        }
    }
    return n;
}

/// The address field as glibc's hosts line parser reads it for `family`.
fn parseLine(text: []const u8, family: ?Family) ?fping.Addr {
    if (family != .ip6) {
        if (fping.netutil.inetPton4(text)) |bytes| return v4(bytes);
    }
    // inet_pton(AF_INET6): no scope suffix.
    if (std.mem.findScalar(u8, text, '%') != null) return null;
    const ip6 = std.Io.net.Ip6Address.parse(text, 0) catch return null;
    if (family != .ip4) return fping.Addr.fromIpAddress(.{ .ip6 = ip6 });
    // An IPv4 lookup keeps an IPv6 line only as IPv4: v4-mapped addresses
    // by their tail, the loopback as 127.0.0.1 (glibc files-hosts.c).
    const b = ip6.bytes;
    const mapped_prefix = @as([10]u8, @splat(0)) ++ [2]u8{ 0xff, 0xff };
    if (std.mem.eql(u8, b[0..12], &mapped_prefix)) return v4(b[12..16].*);
    const loopback = @as([15]u8, @splat(0)) ++ [1]u8{1};
    if (std.mem.eql(u8, &b, &loopback)) return v4(.{ 127, 0, 0, 1 });
    return null;
}

fn v4(bytes: [4]u8) fping.Addr {
    return .{ .v4 = .{ .port = 0, .addr = @bitCast(bytes) } };
}

const test_hosts =
    \\# Standard host addresses
    \\127.0.0.1  localhost
    \\::1        localhost ip6-localhost ip6-loopback
    \\ff02::1    ip6-allnodes
    \\::ffff:192.0.2.7 mapped # trailing comment
    \\127.1      aton-form
    \\fe80::1%lo scoped
    \\
++ "192.0.2.8\tTabbed.Example\x0balias_with_underscore\r\n" ++
    \\#192.0.2.9 commented
    \\192.0.2.10
    \\
;

fn expectLookup(name: []const u8, family: ?Family, want: []const []const u8) !void {
    var out: [8]fping.Addr = undefined;
    const n = lookup(test_hosts, name, family, &out);
    try std.testing.expectEqual(want.len, n);
    for (want, out[0..n]) |w, got| {
        const exp = try fping.Addr.parse(w);
        if (!exp.sameHost(got) or exp.family() != got.family()) {
            std.debug.print("{s}: want {s}, got {f}\n", .{ name, w, got });
            return error.TestUnexpectedResult;
        }
    }
}

test "hosts lookup follows glibc nss_files per family" {
    try expectLookup("localhost", null, &.{ "127.0.0.1", "::1" });
    try expectLookup("localhost", .ip6, &.{"::1"});
    // -4: the ::1 line still counts, as 127.0.0.1 (fping -4 -m pings it twice).
    try expectLookup("localhost", .ip4, &.{ "127.0.0.1", "127.0.0.1" });
    try expectLookup("ip6-localhost", .ip4, &.{"127.0.0.1"});
    try expectLookup("IP6-LOOPBACK", null, &.{"::1"});
    try expectLookup("ip6-allnodes", .ip4, &.{});
    try expectLookup("ip6-allnodes", null, &.{"ff02::1"});
    try expectLookup("mapped", .ip4, &.{"192.0.2.7"});
    try expectLookup("mapped", null, &.{"::ffff:192.0.2.7"});
    try expectLookup("mapped", .ip6, &.{"::ffff:192.0.2.7"});
    try expectLookup("aton-form", null, &.{});
    try expectLookup("scoped", null, &.{});
    try expectLookup("tabbed.example", .ip4, &.{"192.0.2.8"});
    try expectLookup("alias_with_underscore", null, &.{"192.0.2.8"});
    try expectLookup("192.0.2.8", null, &.{});
    try expectLookup("commented", null, &.{});
    try expectLookup("trailing", null, &.{});
    try expectLookup("comment", null, &.{});
}

test "hosts lookup drops what does not fit" {
    var out: [1]fping.Addr = undefined;
    try std.testing.expectEqual(@as(usize, 1), lookup(test_hosts, "localhost", null, &out));
    try std.testing.expectEqual(@as(usize, 0), lookup(test_hosts, "localhost", null, out[0..0]));
}
