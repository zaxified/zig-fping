//! Small Linux helpers shared by the engine and CLI: interface name
//! resolution, raw (Io-less) file reading via direct syscalls, and
//! RFC 6724 destination-address ordering, so the library keeps working
//! without a std.Io instance.

const std = @import("std");
const linux = std.os.linux;
const Addr = @import("pinger.zig").Addr;

/// Resolve an interface name ("eth0") to its index, like if_nametoindex(3).
/// Uses ioctl(SIOCGIFINDEX) on a throwaway UDP socket (no privileges
/// needed).
pub fn ifNameToIndex(name: []const u8) ?u32 {
    if (name.len == 0 or name.len >= linux.IFNAMESIZE) return null;
    const rc = linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);

    var req: linux.ifreq = std.mem.zeroes(linux.ifreq);
    @memcpy(req.ifrn.name[0..name.len], name);
    if (linux.errno(linux.ioctl(fd, linux.SIOCGIFINDEX, @intFromPtr(&req))) != .SUCCESS)
        return null;
    return @intCast(req.ifru.ivalue);
}

/// Read up to `buf.len` bytes of a file using raw syscalls.
pub fn readFile(path: [:0]const u8, buf: []u8) ?[]u8 {
    const flags: linux.O = .{ .ACCMODE = .RDONLY, .CLOEXEC = true };
    const rc = linux.open(path, flags, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);

    var total: usize = 0;
    while (total < buf.len) {
        const n = linux.read(fd, buf.ptr + total, buf.len - total);
        if (linux.errno(n) != .SUCCESS) return null;
        if (n == 0) break;
        total += n;
    }
    return buf[0..total];
}

/// glibc's `__inet_aton_exact`, the IPv4 half of getaddrinfo's numeric
/// parse (and so of every address fping reads: targets, -g). One to four
/// dot-separated parts, each a C integer constant (`0x`/`0X` hex, a leading
/// `0` octal, otherwise decimal); the last part fills the remaining bytes
/// ("127.1" is 127.0.0.1, "2130706433" too), the others are one byte each.
/// Nothing may follow, not even whitespace. Returns the address in network
/// byte order.
pub fn inetAtonExact(text: []const u8) ?[4]u8 {
    // The largest value the last part may take, by the number of parts before it.
    const max_last = [4]u32{ 0xffff_ffff, 0xff_ffff, 0xffff, 0xff };
    var head: [3]u8 = undefined;
    var n_head: usize = 0;
    var i: usize = 0;
    const last: u32 = while (true) {
        // inet_aton insists on a digit before handing the part to strtoul.
        if (i >= text.len or !std.ascii.isDigit(text[i])) return null;
        var base: u8 = 10;
        if (text[i] == '0') {
            // strtoul(base 0): "0x" counts as hex only when a hex digit
            // follows; otherwise the "0" is an (octal) number of its own.
            base = 8;
            i += 1;
            if (i + 1 < text.len and (text[i] | 0x20) == 'x' and std.ascii.isHex(text[i + 1])) {
                base = 16;
                i += 1;
            }
        }
        var val: u64 = 0;
        while (i < text.len) : (i += 1) {
            const d = std.fmt.charToDigit(text[i], base) catch break;
            val = val * base + d;
            // inet_aton refuses anything above 0xffffffff (strtoul's ERANGE
            // on 32-bit hosts included); stop before u64 could overflow.
            if (val > 0xffff_ffff) return null;
        }
        if (i < text.len and text[i] == '.') {
            if (n_head == head.len or val > 0xff) return null;
            head[n_head] = @intCast(val);
            n_head += 1;
            i += 1;
        } else break @intCast(val);
    };
    if (i != text.len) return null;
    if (last > max_last[n_head]) return null;
    var out: [4]u8 = undefined;
    std.mem.writeInt(u32, &out, last, .big);
    @memcpy(out[0..n_head], head[0..n_head]);
    return out;
}

test "inetAtonExact matches glibc's numeric IPv4 forms" {
    const ok = [_]struct { []const u8, [4]u8 }{
        .{ "127.0.0.1", .{ 127, 0, 0, 1 } },
        .{ "127.1", .{ 127, 0, 0, 1 } },
        .{ "127.0.1", .{ 127, 0, 0, 1 } },
        .{ "2130706433", .{ 127, 0, 0, 1 } },
        .{ "0x7f.1", .{ 127, 0, 0, 1 } },
        .{ "0X7F.0.0.0X1", .{ 127, 0, 0, 1 } },
        .{ "0177.0.0.01", .{ 127, 0, 0, 1 } },
        .{ "010.0.0.1", .{ 8, 0, 0, 1 } },
        .{ "0", .{ 0, 0, 0, 0 } },
        .{ "00", .{ 0, 0, 0, 0 } },
        .{ "0xffffffff", .{ 255, 255, 255, 255 } },
        .{ "4294967295", .{ 255, 255, 255, 255 } },
        .{ "1.16777215", .{ 1, 255, 255, 255 } },
        .{ "1.2.65535", .{ 1, 2, 255, 255 } },
        .{ "0x00000000000000000001", .{ 0, 0, 0, 1 } },
    };
    for (ok) |c| try std.testing.expectEqual(@as(?[4]u8, c[1]), inetAtonExact(c[0]));

    const bad = [_][]const u8{
        "",           "08.0.0.1",   "09",          "0x",         "0x.1",
        "1.0x",       "4294967296", "0x100000000", "1.16777216", "1.2.65536",
        "1.2.3.256",  "256.1",      "1.2.3.4.5",   "1..2",       "1.",
        ".1",         " 1.2.3.4",   "1.2.3.4 ",    "+1.2.3.4",   "-1",
        "1.2.3.4%lo", "a.b.c.d",    "0xg",         "1e3",        "99999999999999999999999",
    };
    for (bad) |s| {
        if (inetAtonExact(s)) |got| {
            std.debug.print("accepted {s} as {any}\n", .{ s, got });
            return error.TestUnexpectedResult;
        }
    }
}

/// glibc's inet_pton(AF_INET): exactly four decimal parts of at most 255,
/// no leading zeros. What /etc/hosts lines (and fping's -S) are parsed
/// with. Returns the address in network byte order.
pub fn inetPton4(text: []const u8) ?[4]u8 {
    var out: [4]u8 = undefined;
    var parts = std.mem.splitScalar(u8, text, '.');
    var n: usize = 0;
    while (parts.next()) |part| : (n += 1) {
        if (n == 4 or part.len == 0 or part.len > 3) return null;
        if (part.len > 1 and part[0] == '0') return null;
        var val: u16 = 0;
        for (part) |c| {
            if (!std.ascii.isDigit(c)) return null;
            val = val * 10 + (c - '0');
        }
        if (val > 255) return null;
        out[n] = @intCast(val);
    }
    return if (n == 4) out else null;
}

test "inetPton4 is the strict dotted quad" {
    try std.testing.expectEqual(@as(?[4]u8, .{ 127, 0, 0, 1 }), inetPton4("127.0.0.1"));
    try std.testing.expectEqual(@as(?[4]u8, .{ 0, 0, 0, 0 }), inetPton4("0.0.0.0"));
    try std.testing.expectEqual(@as(?[4]u8, .{ 255, 255, 255, 255 }), inetPton4("255.255.255.255"));
    for ([_][]const u8{ "127.1", "010.0.0.1", "00.0.0.0", "1.2.3.256", "1.2.3.4.5", "1.2.3.", "0x7f.0.0.1", "", "1.2.3.4 " }) |s|
        try std.testing.expectEqual(@as(?[4]u8, null), inetPton4(s));
}

/// RFC 6724 section 2.1 destination precedence (default policy table).
/// IPv4 addresses count as IPv4-mapped (::ffff:0:0/96).
fn policyPrecedence(addr: Addr) u8 {
    switch (addr) {
        .v4 => return 35,
        .v6 => |sa| {
            const b = sa.addr;
            const loopback = @as([15]u8, @splat(0)) ++ [_]u8{1};
            if (std.mem.eql(u8, &b, &loopback)) return 50; // ::1/128
            if (std.mem.allEqual(u8, b[0..10], 0) and b[10] == 0xff and b[11] == 0xff)
                return 35; // ::ffff:0:0/96 (IPv4-mapped)
            if (b[0] == 0x20 and b[1] == 0x02) return 30; // 2002::/16 (6to4)
            if (b[0] == 0x20 and b[1] == 0x01 and b[2] == 0 and b[3] == 0)
                return 5; // 2001::/32 (Teredo)
            if ((b[0] & 0xfe) == 0xfc) return 3; // fc00::/7 (ULA)
            if (b[0] == 0xfe and (b[1] & 0xc0) == 0xc0) return 1; // fec0::/10
            if (std.mem.allEqual(u8, b[0..12], 0)) return 1; // ::/96
            if (b[0] == 0x3f and b[1] == 0xfe) return 1; // 3ffe::/16 (6bone)
            return 40; // ::/0
        },
    }
}

/// Route-lookup probe: connect() on a UDP socket sends no packet but fails
/// with ENETUNREACH/EHOSTUNREACH when no route exists — the same trick
/// glibc's getaddrinfo uses for its RFC 6724 reachability rule.
fn destinationReachable(addr: Addr) bool {
    const fam: u32 = switch (addr) {
        .v4 => linux.AF.INET,
        .v6 => linux.AF.INET6,
    };
    const rc = linux.socket(fam, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(rc) != .SUCCESS) return true; // cannot probe; assume usable
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);

    var probe = addr;
    const crc = switch (probe) {
        .v4 => |*sa| blk: {
            sa.port = std.mem.nativeToBig(u16, 9); // discard; any port works
            break :blk linux.connect(fd, @ptrCast(sa), @sizeOf(linux.sockaddr.in));
        },
        .v6 => |*sa| blk: {
            sa.port = std.mem.nativeToBig(u16, 9);
            break :blk linux.connect(fd, @ptrCast(sa), @sizeOf(linux.sockaddr.in6));
        },
    };
    return linux.errno(crc) == .SUCCESS;
}

/// Largest slice sortByDestinationPolicy accepts.
pub const max_sort_addrs = 64;

/// Stable-sort addresses the way glibc's getaddrinfo orders results
/// (fping pings the first one): RFC 6724 rule 1 (reachable destinations
/// first, approximated by a route lookup) and rule 6 (higher precedence
/// first). Source-address selection rules are not implemented — they only
/// matter for multihomed corner cases. At most `max_sort_addrs` addresses;
/// error.TooManyAddresses otherwise (the slice is left untouched).
pub fn sortByDestinationPolicy(addrs: []Addr) error{TooManyAddresses}!void {
    const Probe = struct {
        fn reachable(_: void, a: Addr) bool {
            return destinationReachable(a);
        }
    };
    return sortWithReachability(addrs, {}, Probe.reachable);
}

/// sortByDestinationPolicy with the route lookup injected: `reachable(ctx,
/// addr)` decides RFC 6724 rule 1. A pure seam for deterministic tests.
pub fn sortWithReachability(
    addrs: []Addr,
    ctx: anytype,
    comptime reachable: fn (@TypeOf(ctx), Addr) bool,
) error{TooManyAddresses}!void {
    if (addrs.len < 2) return;
    var keys: [max_sort_addrs]u16 = undefined;
    if (addrs.len > keys.len) return error.TooManyAddresses;
    for (addrs, 0..) |a, i| {
        const reach: u16 = if (reachable(ctx, a)) 1 else 0;
        keys[i] = reach << 8 | policyPrecedence(a);
    }
    // Insertion sort keeps it dependency-free and stable for equal keys.
    var i: usize = 1;
    while (i < addrs.len) : (i += 1) {
        const key = keys[i];
        const val = addrs[i];
        var j = i;
        while (j > 0 and keys[j - 1] < key) : (j -= 1) {
            keys[j] = keys[j - 1];
            addrs[j] = addrs[j - 1];
        }
        keys[j] = key;
        addrs[j] = val;
    }
}

/// Write an IPv6 address the way glibc's inet_ntop(AF_INET6) does, which is
/// what fping prints. std's Ip6Address formatter is not used: it differs
/// from glibc for IPv4-compatible addresses (`::192.0.2.1`, std prints
/// `::c000:201`) and, since Zig 0.17.1, for the NAT64 prefix (`64:ff9b::/96`,
/// std prints `64:ff9b::192.0.2.1`, glibc `64:ff9b::c000:201`).
///
/// Rules (glibc resolv/inet_ntop.c, inet_ntop6): the longest run of two or
/// more zero words becomes "::" (the first one on a tie); the last 32 bits
/// are written as dotted IPv4 only when the run starts at word 0 and is
/// exactly 6 words long (`::a.b.c.d`) or 5 words followed by 0xffff
/// (`::ffff:a.b.c.d`); hex words are lowercase without leading zeros.
pub fn formatIp6(bytes: *const [16]u8, w: *std.Io.Writer) std.Io.Writer.Error!void {
    var words: [8]u16 = undefined;
    for (&words, 0..) |*word, i| word.* = std.mem.readInt(u16, bytes[2 * i ..][0..2], .big);

    // Longest zero run; `best_len < 2` means no compression.
    var best_base: usize = 0;
    var best_len: usize = 0;
    var cur_len: usize = 0;
    for (words, 0..) |word, i| {
        if (word == 0) {
            cur_len += 1;
            if (cur_len > best_len) {
                best_len = cur_len;
                best_base = i + 1 - cur_len;
            }
        } else cur_len = 0;
    }
    if (best_len < 2) best_len = 0;

    var i: usize = 0;
    while (i < words.len) : (i += 1) {
        if (best_len != 0 and i == best_base) {
            try w.writeAll(if (i == 0) "::" else ":");
            i += best_len - 1;
            continue;
        }
        if (i == 6 and best_len != 0 and best_base == 0 and
            (best_len == 6 or (best_len == 5 and words[5] == 0xffff)))
        {
            try w.print("{d}.{d}.{d}.{d}", .{ bytes[12], bytes[13], bytes[14], bytes[15] });
            return;
        }
        try w.print("{x}", .{words[i]});
        if (i != words.len - 1) try w.writeAll(":");
    }
}

test "formatIp6 matches glibc inet_ntop" {
    // Expected strings are glibc 2.39 output: python3
    // `socket.inet_ntop(AF_INET6, socket.inet_pton(AF_INET6, input))`.
    const cases = [_][2][]const u8{
        .{ "::", "::" },
        .{ "::1", "::1" },
        .{ "::2", "::2" },
        .{ "::ffff:0:0", "::ffff:0.0.0.0" },
        .{ "::ffff:192.0.2.1", "::ffff:192.0.2.1" },
        .{ "::192.0.2.1", "::192.0.2.1" },
        .{ "::7f00:1", "::127.0.0.1" },
        .{ "::0.0.1.0", "::100" },
        .{ "::1:0:0:0", "::1:0:0:0" },
        .{ "64:ff9b::192.0.2.1", "64:ff9b::c000:201" },
        .{ "64:ff9b:1::192.0.2.1", "64:ff9b:1::c000:201" },
        .{ "2001:db8::1", "2001:db8::1" },
        .{ "2001:db8:0:0:1:0:0:1", "2001:db8::1:0:0:1" },
        .{ "2001:0:0:1:0:0:0:1", "2001:0:0:1::1" },
        .{ "1:0:0:0:0:0:0:0", "1::" },
        .{ "0:0:0:0:0:1:0:0", "::1:0:0" },
        .{ "1:2:3:4:5:6:7:8", "1:2:3:4:5:6:7:8" },
        .{ "fe80::1", "fe80::1" },
        .{ "::ffff:1:2", "::ffff:0.1.0.2" },
        .{ "::fffe:1.2.3.4", "::fffe:102:304" },
        .{ "1:0:1:0:1:0:1:0", "1:0:1:0:1:0:1:0" },
        .{ "0:1:0:0:1:0:0:0", "0:1:0:0:1::" },
        .{ "0:0:0:0:1:ffff:1.2.3.4", "::1:ffff:102:304" },
        .{ "abcd:ef01:2345:6789:abcd:ef01:2345:6789", "abcd:ef01:2345:6789:abcd:ef01:2345:6789" },
    };
    for (cases) |c| {
        const ip = try std.Io.net.Ip6Address.parse(c[0], 0);
        var buf: [64]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try formatIp6(&ip.bytes, &w);
        try std.testing.expectEqualStrings(c[1], w.buffered());
    }
}

test "policy precedence follows RFC 6724 table" {
    try std.testing.expectEqual(@as(u8, 50), policyPrecedence(try .parse("::1")));
    try std.testing.expectEqual(@as(u8, 40), policyPrecedence(try .parse("2606:4700::1111")));
    try std.testing.expectEqual(@as(u8, 35), policyPrecedence(try .parse("192.0.2.1")));
    try std.testing.expectEqual(@as(u8, 30), policyPrecedence(try .parse("2002::1")));
    try std.testing.expectEqual(@as(u8, 5), policyPrecedence(try .parse("2001:0::1")));
    try std.testing.expectEqual(@as(u8, 3), policyPrecedence(try .parse("fd00::1")));
    try std.testing.expectEqual(@as(u8, 1), policyPrecedence(try .parse("fec0::1")));
    try std.testing.expectEqual(@as(u8, 1), policyPrecedence(try .parse("::c000:209")));
    try std.testing.expectEqual(@as(u8, 1), policyPrecedence(try .parse("3ffe::9")));
}

test "destination policy prefers ::1 over 127.0.0.1 like glibc" {
    var addrs = [_]Addr{ try .parse("127.0.0.1"), try .parse("::1") };
    // Skip on hosts with IPv6 disabled (reachability then demotes ::1).
    if (!destinationReachable(addrs[1])) return error.SkipZigTest;
    try sortByDestinationPolicy(&addrs);
    try std.testing.expectEqual(Addr.parse("::1"), addrs[0]);
}

test "sort orders by precedence when all destinations are equally reachable" {
    // Pure sorting logic: precedence alone decides, whatever the host's IPv6.
    // (Reachability may differ per host, so only compare within one family.)
    var addrs = [_]Addr{ try .parse("fd00::1"), try .parse("2606:4700::1111") };
    const reach_a = destinationReachable(addrs[0]);
    const reach_b = destinationReachable(addrs[1]);
    if (reach_a != reach_b) return error.SkipZigTest;
    try sortByDestinationPolicy(&addrs);
    try std.testing.expectEqual(Addr.parse("2606:4700::1111"), addrs[0]);
}

test "sort is stable for equal keys" {
    var addrs = [_]Addr{ try .parse("127.0.0.2"), try .parse("127.0.0.3") };
    try sortByDestinationPolicy(&addrs);
    try std.testing.expectEqual(Addr.parse("127.0.0.2"), addrs[0]);
}

test "ifNameToIndex resolves lo" {
    // "lo" exists on every Linux system; index is usually 1.
    if (ifNameToIndex("lo")) |idx| {
        try std.testing.expect(idx > 0);
    }
    try std.testing.expectEqual(@as(?u32, null), ifNameToIndex("definitely-not-an-iface"));
    try std.testing.expectEqual(@as(?u32, null), ifNameToIndex(""));
}

test "readFile" {
    var buf: [4096]u8 = undefined;
    if (readFile("/proc/self/status", &buf)) |content| {
        try std.testing.expect(content.len > 0);
    }
    try std.testing.expectEqual(@as(?[]u8, null), readFile("/nonexistent-zfping-test", &buf));
}
