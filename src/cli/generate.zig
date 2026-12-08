//! Target list generation for fping -g (CIDR or start/end range),
//! mirroring add_cidr/add_range from fping.c.

const std = @import("std");
const fping = @import("zig_fping");

/// Maximum number of targets -g may generate (fping MAX_GENERATE).
pub const max_generate = 131072;

/// Address family; null in the API means "either" (fping AF_UNSPEC).
pub const Family = std.meta.Tag(fping.Addr);

/// fping parses -g addresses with getaddrinfo(AI_NUMERICHOST) and exits 1
/// with a specific message on each failure below; only a malformed
/// argument goes through usage(1). printError renders the messages.
pub const Error = error{
    /// usage(1): a CIDR without '/', or a prefix length strtoul_strict
    /// rejects (sign, junk, > UINT_MAX).
    Usage,
    /// "address scope must precede prefix length".
    ScopeAfterMask,
    /// "can't parse address <a>: Name or service not known" — not numeric,
    /// a scope on IPv4, or a scope that names no interface.
    InvalidAddress,
    /// "can't parse address <a>: Address family for hostname not supported"
    /// — the address is not of the family asked for (-4/-6, a single-stack
    /// host, or a range end of the other family than its start).
    FamilyMismatch,
    /// "netmask must be between 1 and 32 (is: <n>)".
    MaskRangeV4,
    /// "netmask must be between 65 and 128 (is: <n>)".
    MaskRangeV6,
    /// "-g parameter generates too many addresses".
    TooManyTargets,
    /// "different scopes for start and end addresses".
    ScopeMismatch,
    /// "scope identifier is too long" (fping's 100-byte name buffer).
    ScopeTooLong,
    OutOfMemory,
};

/// Detail for printError, filled on failure.
pub const Diagnostic = struct {
    /// The address text that failed to parse (InvalidAddress, FamilyMismatch).
    addr: []const u8 = "",
    /// The rejected prefix length (MaskRangeV4/V6).
    mask: u64 = 0,
};

/// Which -g form failed: fping's CIDR path prints "<prog>, can't parse
/// address" (a comma, upstream's typo), the range path "<prog>: ...".
pub const Form = enum { cidr, range };

/// Write fping's message (with the trailing newline) for every error but
/// Usage and OutOfMemory, which the caller handles (usage dump / OOM).
pub fn printError(w: *std.Io.Writer, prog: []const u8, form: Form, e: Error, diag: Diagnostic) std.Io.Writer.Error!void {
    const sep: []const u8 = if (form == .cidr) "," else ":";
    switch (e) {
        error.InvalidAddress => try w.print("{s}{s} can't parse address {s}: Name or service not known\n", .{ prog, sep, diag.addr }),
        error.FamilyMismatch => try w.print("{s}{s} can't parse address {s}: Address family for hostname not supported\n", .{ prog, sep, diag.addr }),
        error.ScopeAfterMask => try w.print("{s}: address scope must precede prefix length\n", .{prog}),
        error.MaskRangeV4 => try w.print("{s}: netmask must be between 1 and 32 (is: {d})\n", .{ prog, diag.mask }),
        error.MaskRangeV6 => try w.print("{s}: netmask must be between 65 and 128 (is: {d})\n", .{ prog, diag.mask }),
        error.TooManyTargets => try w.print("{s}: -g parameter generates too many addresses\n", .{prog}),
        error.ScopeMismatch => try w.print("{s}: different scopes for start and end addresses\n", .{prog}),
        error.ScopeTooLong => try w.print("{s}: scope identifier is too long\n", .{prog}),
        error.Usage, error.OutOfMemory => unreachable, // caller's
    }
}

const Parsed = union(enum) {
    v4: u32,
    v6: u128,
};

/// Optional "%scope" suffix split off the address text; the suffix is
/// re-appended verbatim to every generated target (fping strncat()s the
/// text as typed).
fn splitScope(text: []const u8) struct { []const u8, []const u8 } {
    const percent = std.mem.findScalar(u8, text, '%') orelse return .{ text, "" };
    return .{ text[0..percent], text[percent..] };
}

/// getaddrinfo(AI_NUMERICHOST) with fping's family hint: a numeric address,
/// an IPv6 scope resolved like glibc does (numeric, or an existing
/// interface), and the family checked after the syntax.
fn parseAddr(text: []const u8, family: ?Family, diag: *Diagnostic) Error!Parsed {
    diag.addr = text;
    const addr = fping.Addr.parseNumericHost(text) catch return error.InvalidAddress;
    if (family) |f| if (addr.family() != f) return error.FamilyMismatch;
    return switch (addr) {
        .v4 => |sa| .{ .v4 = std.mem.readInt(u32, &std.mem.toBytes(sa.addr), .big) },
        .v6 => |sa| .{ .v6 = std.mem.readInt(u128, &sa.addr, .big) },
    };
}

/// fping's strtoul_strict(arg, 10): leading whitespace, then no '-', an
/// optional '+', digits only, no overflow, at most UINT_MAX; null means
/// usage(1).
fn strtoulStrict(text: []const u8) ?u64 {
    var rest = std.mem.trimStart(u8, text, " \t\n\x0b\x0c\r");
    if (rest.len > 0 and rest[0] == '-') return null;
    if (rest.len > 0 and rest[0] == '+') rest = rest[1..];
    if (rest.len == 0) return null;
    var val: u64 = 0;
    for (rest) |c| {
        if (c < '0' or c > '9') return null;
        val = std.math.mul(u64, val, 10) catch return null;
        val = std.math.add(u64, val, c - '0') catch return null;
    }
    if (val > std.math.maxInt(u32)) return null;
    return val;
}

fn appendV4(gpa: std.mem.Allocator, list: *std.ArrayList([]const u8), value: u32) Error!void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .big);
    const text = try gpa.print("{d}.{d}.{d}.{d}", .{ bytes[0], bytes[1], bytes[2], bytes[3] });
    errdefer gpa.free(text);
    try list.append(gpa, text);
}

/// fping formats each name into a 100-byte buffer and refuses a scope that
/// would not fit (address + scope + NUL).
const name_buf_len = 100;

fn appendV6(gpa: std.mem.Allocator, list: *std.ArrayList([]const u8), value: u128, scope: []const u8) Error!void {
    var bytes: [16]u8 = undefined;
    std.mem.writeInt(u128, &bytes, value, .big);
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    // glibc inet_ntop form, like fping's -g output.
    fping.netutil.formatIp6(&bytes, &w) catch unreachable; // 39 bytes at most
    if (scope.len > 0 and w.buffered().len + scope.len + 1 > name_buf_len) return error.ScopeTooLong;
    const full = try gpa.print("{s}{s}", .{ w.buffered(), scope });
    errdefer gpa.free(full);
    try list.append(gpa, full);
}

fn rangeV4(gpa: std.mem.Allocator, list: *std.ArrayList([]const u8), start: u32, end: u32) Error!void {
    // fping 8b2dafb: an end below the start generates nothing (no error).
    if (end < start) return;
    if (@as(u64, end) - start >= max_generate) return error.TooManyTargets;
    var cur = start;
    while (true) {
        try appendV4(gpa, list, cur);
        if (cur == end) break;
        cur += 1;
    }
}

fn rangeV6(gpa: std.mem.Allocator, list: *std.ArrayList([]const u8), start: u128, end: u128, scope: []const u8) Error!void {
    // fping 8b2dafb: an end below the start generates nothing (no error).
    // The u128 distance also covers ranges that cross a 64-bit boundary, which
    // fping accepts when small; `end - start` cannot overflow, `+ 1` could.
    if (end < start) return;
    if (end - start >= max_generate) return error.TooManyTargets;
    var cur = start;
    while (true) {
        try appendV6(gpa, list, cur, scope);
        if (cur == end) break;
        cur += 1;
    }
}

/// "192.168.1.0/24" or "2001:db8::/120". IPv4 prefixes shorter than /31
/// exclude the network and broadcast addresses (fping behaviour). IPv6
/// masks are limited to 65..128 like fping. `family` is fping's
/// hints_ai_family (-4/-6 or a single-stack host); null accepts both.
/// The checks run in fping's order: '/', scope position, prefix syntax,
/// address, prefix range, size.
pub fn addCidr(
    gpa: std.mem.Allocator,
    list: *std.ArrayList([]const u8),
    spec: []const u8,
    family: ?Family,
    diag: *Diagnostic,
) Error!void {
    const slash = std.mem.findScalarLast(u8, spec, '/') orelse return error.Usage;
    // fping: "address scope must precede prefix length" (first '%' after
    // the last '/').
    if (std.mem.findScalar(u8, spec, '%')) |percent| {
        if (percent > slash) return error.ScopeAfterMask;
    }
    const mask = strtoulStrict(spec[slash + 1 ..]) orelse return error.Usage;
    const addr_text = spec[0..slash];
    _, const scope = splitScope(addr_text);
    diag.mask = mask;

    switch (try parseAddr(addr_text, family, diag)) {
        .v4 => |addr| {
            if (mask < 1 or mask > 32) return error.MaskRangeV4;
            const host_bits: u5 = @intCast(32 - mask);
            const bitmask: u32 = if (mask == 32) ~@as(u32, 0) else ~((@as(u32, 1) << host_bits) - 1);
            var first = addr & bitmask;
            var last = first + ((@as(u32, 1) << host_bits) - 1);
            if (mask < 31) {
                first += 1;
                last -= 1;
            }
            try rangeV4(gpa, list, first, last);
        },
        .v6 => |addr| {
            if (mask < 65 or mask > 128) return error.MaskRangeV6;
            const host_bits: u7 = @intCast(128 - mask);
            const span: u128 = (@as(u128, 1) << host_bits) - 1;
            const first = addr & ~span;
            try rangeV6(gpa, list, first, first + span, scope);
        },
    }
}

/// "start end" address pair. As in fping, the end is parsed with the
/// start's family as the hint (another family is FamilyMismatch), and an
/// IPv6 start and end must carry the same scope (checked before the end
/// is parsed).
pub fn addRange(
    gpa: std.mem.Allocator,
    list: *std.ArrayList([]const u8),
    start: []const u8,
    end: []const u8,
    family: ?Family,
    diag: *Diagnostic,
) Error!void {
    const s = try parseAddr(start, family, diag);
    switch (s) {
        .v4 => |sv| {
            const e = try parseAddr(end, .v4, diag);
            try rangeV4(gpa, list, sv, e.v4);
        },
        .v6 => |sv| {
            _, const start_scope = splitScope(start);
            _, const end_scope = splitScope(end);
            if (!std.mem.eql(u8, start_scope, end_scope)) return error.ScopeMismatch;
            const e = try parseAddr(end, .v6, diag);
            try rangeV6(gpa, list, sv, e.v6, start_scope);
        },
    }
}

fn freeList(gpa: std.mem.Allocator, list: *std.ArrayList([]const u8)) void {
    for (list.items) |t| gpa.free(t);
    list.deinit(gpa);
}

test "cidr v4 /30 excludes network and broadcast" {
    const gpa = std.testing.allocator;
    var list: std.ArrayList([]const u8) = .empty;
    defer freeList(gpa, &list);
    var d: Diagnostic = .{};
    try addCidr(gpa, &list, "192.168.1.0/30", null, &d);
    try std.testing.expectEqual(@as(usize, 2), list.items.len);
    try std.testing.expectEqualStrings("192.168.1.1", list.items[0]);
    try std.testing.expectEqualStrings("192.168.1.2", list.items[1]);
}

test "cidr v4 /31 and /32 include all addresses" {
    const gpa = std.testing.allocator;
    var list: std.ArrayList([]const u8) = .empty;
    defer freeList(gpa, &list);
    var d: Diagnostic = .{};
    try addCidr(gpa, &list, "10.0.0.0/31", null, &d);
    try std.testing.expectEqual(@as(usize, 2), list.items.len);
    try addCidr(gpa, &list, "10.0.0.7/32", null, &d);
    try std.testing.expectEqual(@as(usize, 3), list.items.len);
    try std.testing.expectEqualStrings("10.0.0.7", list.items[2]);
}

test "cidr v6" {
    const gpa = std.testing.allocator;
    var list: std.ArrayList([]const u8) = .empty;
    defer freeList(gpa, &list);
    var d: Diagnostic = .{};
    try addCidr(gpa, &list, "2001:db8::/126", null, &d);
    try std.testing.expectEqual(@as(usize, 4), list.items.len);
    try std.testing.expectEqualStrings("2001:db8::", list.items[0]);
    try std.testing.expectEqualStrings("2001:db8::3", list.items[3]);
    try std.testing.expectError(error.MaskRangeV6, addCidr(gpa, &list, "2001:db8::/64", null, &d));

    // NAT64 prefix with an IPv4 tail: parsed since Zig 0.17.1, printed in
    // glibc inet_ntop form (hex words), as fping prints it.
    const before = list.items.len;
    try addCidr(gpa, &list, "64:ff9b::192.0.2.0/126", null, &d);
    try std.testing.expectEqualStrings("64:ff9b::c000:200", list.items[before]);
    try std.testing.expectEqualStrings("64:ff9b::c000:203", list.items[before + 3]);
}

test "range v4 and limits" {
    const gpa = std.testing.allocator;
    var list: std.ArrayList([]const u8) = .empty;
    defer freeList(gpa, &list);
    var d: Diagnostic = .{};
    try addRange(gpa, &list, "10.0.0.250", "10.0.1.2", null, &d);
    try std.testing.expectEqual(@as(usize, 9), list.items.len);
    try std.testing.expectEqualStrings("10.0.0.255", list.items[5]);
    try std.testing.expectEqualStrings("10.0.1.0", list.items[6]);
    try std.testing.expectError(error.FamilyMismatch, addRange(gpa, &list, "10.0.0.1", "::1", null, &d));
    try std.testing.expectError(error.TooManyTargets, addRange(gpa, &list, "10.0.0.0", "10.2.0.1", null, &d));
}

test "range with end below start generates nothing and is not an error (fping 8b2dafb)" {
    const gpa = std.testing.allocator;
    var list: std.ArrayList([]const u8) = .empty;
    defer freeList(gpa, &list);
    var d: Diagnostic = .{};
    try addRange(gpa, &list, "10.0.0.2", "10.0.0.1", null, &d);
    try addRange(gpa, &list, "2001:db8::2", "2001:db8::1", null, &d);
    try addRange(gpa, &list, "2001:db8:0:1::", "2001:db8::ffff:ffff:ffff:ffff", null, &d);
    try std.testing.expectEqual(@as(usize, 0), list.items.len);
}

test "v4 range at the top of the address space does not wrap" {
    const gpa = std.testing.allocator;
    var list: std.ArrayList([]const u8) = .empty;
    defer freeList(gpa, &list);
    var d: Diagnostic = .{};
    try addRange(gpa, &list, "255.255.255.254", "255.255.255.255", null, &d);
    try std.testing.expectEqual(@as(usize, 2), list.items.len);
    try std.testing.expectEqualStrings("255.255.255.254", list.items[0]);
    try std.testing.expectEqualStrings("255.255.255.255", list.items[1]);
}

test "v4 range over the generate limit is too many and leaves the list untouched" {
    const gpa = std.testing.allocator;
    var list: std.ArrayList([]const u8) = .empty;
    defer freeList(gpa, &list);
    var d: Diagnostic = .{};
    try std.testing.expectError(error.TooManyTargets, addRange(gpa, &list, "10.0.0.0", "10.2.0.0", null, &d));
    try std.testing.expectEqual(@as(usize, 0), list.items.len);
}

test "v6 range crossing the 64-bit boundary is accepted when small" {
    const gpa = std.testing.allocator;
    var list: std.ArrayList([]const u8) = .empty;
    defer freeList(gpa, &list);
    var d: Diagnostic = .{};
    try addRange(gpa, &list, "2001:db8::ffff:ffff:ffff:fffe", "2001:db8:0:1::1", null, &d);
    try std.testing.expectEqual(@as(usize, 4), list.items.len);
    try std.testing.expectEqualStrings("2001:db8::ffff:ffff:ffff:fffe", list.items[0]);
    try std.testing.expectEqualStrings("2001:db8::ffff:ffff:ffff:ffff", list.items[1]);
    try std.testing.expectEqualStrings("2001:db8:0:1::", list.items[2]);
    try std.testing.expectEqualStrings("2001:db8:0:1::1", list.items[3]);
}

test "v6 range over the generate limit is too many, across the boundary or not" {
    const gpa = std.testing.allocator;
    var list: std.ArrayList([]const u8) = .empty;
    defer freeList(gpa, &list);
    var d: Diagnostic = .{};
    try std.testing.expectError(error.TooManyTargets, addRange(gpa, &list, "2001:db8::", "2001:db8:0:2::", null, &d));
    try std.testing.expectError(error.TooManyTargets, addRange(gpa, &list, "2001:db8::ffff:ffff:fffe:0", "2001:db8:0:1::ffff", null, &d));
    try std.testing.expectError(error.TooManyTargets, addRange(gpa, &list, "::", "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", null, &d));
    try std.testing.expectEqual(@as(usize, 0), list.items.len);
}

test "v6 range and cidr carry scope suffix" {
    const gpa = std.testing.allocator;
    var list: std.ArrayList([]const u8) = .empty;
    defer freeList(gpa, &list);
    var d: Diagnostic = .{};
    try addRange(gpa, &list, "fe80::1%lo", "fe80::2%lo", null, &d);
    try std.testing.expectEqual(@as(usize, 2), list.items.len);
    try std.testing.expectEqualStrings("fe80::1%lo", list.items[0]);
    try std.testing.expectEqualStrings("fe80::2%lo", list.items[1]);

    try addCidr(gpa, &list, "fe80::%2/127", null, &d);
    try std.testing.expectEqualStrings("fe80::%2", list.items[2]);
    try std.testing.expectEqualStrings("fe80::1%2", list.items[3]);

    try std.testing.expectError(error.ScopeMismatch, addRange(gpa, &list, "fe80::1%lo", "fe80::2%2", null, &d));
    // A scope on IPv4 fails getaddrinfo like any non-numeric text.
    try std.testing.expectError(error.InvalidAddress, addRange(gpa, &list, "10.0.0.1%lo", "10.0.0.2%lo", null, &d));
    try std.testing.expectEqualStrings("10.0.0.1%lo", d.addr);
}

fn expectMessage(form: Form, e: Error, d: Diagnostic, want: []const u8) !void {
    var buf: [160]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try printError(&w, "fping", form, e, d);
    try std.testing.expectEqualStrings(want, w.buffered());
}

test "errors follow fping 5.6 add_cidr/add_range order and messages" {
    const gpa = std.testing.allocator;
    var list: std.ArrayList([]const u8) = .empty;
    defer freeList(gpa, &list);
    var d: Diagnostic = .{};

    // CIDR: '/', scope position, prefix syntax, address, prefix range.
    try std.testing.expectError(error.Usage, addCidr(gpa, &list, "10.0.0.1", null, &d));
    try std.testing.expectError(error.ScopeAfterMask, addCidr(gpa, &list, "fe80::1/127%lo", null, &d));
    try std.testing.expectError(error.Usage, addCidr(gpa, &list, "10.0.0.0/-1", null, &d));
    try std.testing.expectError(error.Usage, addCidr(gpa, &list, "10.0.0.0/24x", null, &d));
    try std.testing.expectError(error.Usage, addCidr(gpa, &list, "10.0.0.0/4294967296", null, &d));
    try std.testing.expectError(error.Usage, addCidr(gpa, &list, "10.0.0.0/", null, &d));
    try std.testing.expectError(error.Usage, addCidr(gpa, &list, "foo/x", null, &d)); // prefix before address
    try std.testing.expectError(error.InvalidAddress, addCidr(gpa, &list, "foo/24", null, &d));
    try expectMessage(.cidr, error.InvalidAddress, d, "fping, can't parse address foo: Name or service not known\n");
    try std.testing.expectError(error.InvalidAddress, addCidr(gpa, &list, "fe80::1%no-such-iface/127", null, &d));
    try std.testing.expectEqualStrings("fe80::1%no-such-iface", d.addr);
    try std.testing.expectError(error.FamilyMismatch, addCidr(gpa, &list, "::1/127", .v4, &d));
    try expectMessage(.cidr, error.FamilyMismatch, d, "fping, can't parse address ::1: Address family for hostname not supported\n");
    try std.testing.expectError(error.FamilyMismatch, addCidr(gpa, &list, "127.0.0.0/31", .v6, &d));
    try std.testing.expectError(error.MaskRangeV4, addCidr(gpa, &list, "10.0.0.0/4294967295", null, &d));
    try expectMessage(.cidr, error.MaskRangeV4, d, "fping: netmask must be between 1 and 32 (is: 4294967295)\n");
    try std.testing.expectError(error.MaskRangeV4, addCidr(gpa, &list, "10.0.0.0/0", null, &d));
    try std.testing.expectError(error.MaskRangeV6, addCidr(gpa, &list, "::/64", null, &d));
    try expectMessage(.cidr, error.MaskRangeV6, d, "fping: netmask must be between 65 and 128 (is: 64)\n");
    try std.testing.expectEqual(@as(usize, 0), list.items.len);

    // strtoul_strict accepts leading whitespace and '+'.
    try addCidr(gpa, &list, "10.0.0.0/ +31", null, &d);
    try std.testing.expectEqual(@as(usize, 2), list.items.len);
    try addCidr(gpa, &list, "127.0.0.0/31", .v4, &d);
    try std.testing.expectEqual(@as(usize, 4), list.items.len);

    // Range: start, then (IPv6) scopes, then the end with the start's family.
    try std.testing.expectError(error.InvalidAddress, addRange(gpa, &list, "foo", "::1", null, &d));
    try expectMessage(.range, error.InvalidAddress, d, "fping: can't parse address foo: Name or service not known\n");
    try std.testing.expectError(error.FamilyMismatch, addRange(gpa, &list, "::1", "127.0.0.1", null, &d));
    try expectMessage(.range, error.FamilyMismatch, d, "fping: can't parse address 127.0.0.1: Address family for hostname not supported\n");
    try std.testing.expectError(error.FamilyMismatch, addRange(gpa, &list, "::1", "::2", .v4, &d));
    try std.testing.expectEqualStrings("::1", d.addr);
    try std.testing.expectError(error.ScopeMismatch, addRange(gpa, &list, "fe80::1%lo", "fe80::2", null, &d));
    try std.testing.expectError(error.ScopeMismatch, addRange(gpa, &list, "fe80::1%lo", "10.0.0.1", null, &d));
    try std.testing.expectError(error.InvalidAddress, addRange(gpa, &list, "10.0.0.1", "10.0.0.2%lo", null, &d));
    try std.testing.expectEqual(@as(usize, 4), list.items.len);

    try expectMessage(.range, error.ScopeAfterMask, d, "fping: address scope must precede prefix length\n");
    try expectMessage(.range, error.TooManyTargets, d, "fping: -g parameter generates too many addresses\n");
    try expectMessage(.range, error.ScopeMismatch, d, "fping: different scopes for start and end addresses\n");
    try expectMessage(.range, error.ScopeTooLong, d, "fping: scope identifier is too long\n");
}

test "out of memory mid-generation leaks nothing" {
    // Fail each allocation in turn (a name or the list growth) until the
    // generation fits; every earlier attempt must report OutOfMemory and
    // leave nothing behind (the testing allocator checks).
    for ([_][]const u8{ "10.0.0.0/29", "2001:db8::%lo/125" }) |spec| {
        var i: usize = 0;
        while (true) : (i += 1) {
            var fa: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = i });
            const gpa = fa.allocator();
            var list: std.ArrayList([]const u8) = .empty;
            defer freeList(gpa, &list);
            var d: Diagnostic = .{};
            addCidr(gpa, &list, spec, null, &d) catch |e| {
                try std.testing.expectEqual(error.OutOfMemory, e);
                continue;
            };
            try std.testing.expect(!fa.has_induced_failure);
            break;
        }
        try std.testing.expect(i > 6); // at least one name each plus the list
    }
}

test "a scope that overflows fping's 100-byte name buffer is too long" {
    const gpa = std.testing.allocator;
    var list: std.ArrayList([]const u8) = .empty;
    defer freeList(gpa, &list);
    // fping checks the text as typed; a name this long cannot come from a
    // real interface, so the check is driven directly.
    const long_scope = "%" ++ @as([61]u8, @splat('x'));
    try appendV6(gpa, &list, 1, "%1");
    try std.testing.expectError(error.ScopeTooLong, appendV6(gpa, &list, std.math.maxInt(u128), long_scope));
    try std.testing.expectEqual(@as(usize, 1), list.items.len);
}

test {
    // Fuzz harness, seed corpus and reach test (test-only file).
    _ = @import("generate_fuzz.zig");
}
