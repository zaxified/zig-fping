//! Target list generation for fping -g (CIDR or start/end range),
//! mirroring add_cidr/add_range from fping.c.

const std = @import("std");
const fping = @import("zig_fping");

/// Maximum number of targets -g may generate (fping MAX_GENERATE).
pub const max_generate = 131072;

pub const Error = error{
    InvalidAddress,
    InvalidMask,
    TooManyTargets,
    MixedFamilies,
    /// Range start/end carry different scope ids (fping rejects this too).
    ScopeMismatch,
    /// Scope id on an IPv4 address, or scope given after the prefix length.
    InvalidScope,
    OutOfMemory,
};

const Parsed = union(enum) {
    v4: u32,
    v6: u128,
};

/// Optional "%scope" suffix split off the address text; the suffix is
/// re-appended verbatim to every generated target and resolved later by
/// Addr.parse (numeric or interface name).
fn splitScope(text: []const u8) struct { []const u8, []const u8 } {
    const percent = std.mem.findScalar(u8, text, '%') orelse return .{ text, "" };
    return .{ text[0..percent], text[percent..] };
}

fn parseAddr(text: []const u8) Error!Parsed {
    const ip = std.Io.net.IpAddress.parse(text, 0) catch return error.InvalidAddress;
    return switch (ip) {
        .ip4 => |a| .{ .v4 = std.mem.readInt(u32, &a.bytes, .big) },
        .ip6 => |a| .{ .v6 = std.mem.readInt(u128, &a.bytes, .big) },
    };
}

fn appendV4(gpa: std.mem.Allocator, list: *std.ArrayList([]const u8), value: u32) Error!void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .big);
    const text = try gpa.print("{d}.{d}.{d}.{d}", .{ bytes[0], bytes[1], bytes[2], bytes[3] });
    try list.append(gpa, text);
}

fn appendV6(gpa: std.mem.Allocator, list: *std.ArrayList([]const u8), value: u128, scope: []const u8) Error!void {
    var bytes: [16]u8 = undefined;
    std.mem.writeInt(u128, &bytes, value, .big);
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    // glibc inet_ntop form, like fping's -g output.
    fping.netutil.formatIp6(&bytes, &w) catch unreachable; // 39 bytes at most
    const full = try gpa.print("{s}{s}", .{ w.buffered(), scope });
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
/// masks are limited to 65..128 like fping.
pub fn addCidr(gpa: std.mem.Allocator, list: *std.ArrayList([]const u8), spec: []const u8) Error!void {
    const slash = std.mem.findScalarLast(u8, spec, '/') orelse return error.InvalidAddress;
    const mask = std.fmt.parseInt(u8, spec[slash + 1 ..], 10) catch return error.InvalidMask;
    // fping: "address scope must precede prefix length".
    const addr_text, const scope = splitScope(spec[0..slash]);

    switch (try parseAddr(addr_text)) {
        .v4 => |addr| {
            if (scope.len > 0) return error.InvalidScope;
            if (mask < 1 or mask > 32) return error.InvalidMask;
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
            if (mask < 65 or mask > 128) return error.InvalidMask;
            const host_bits: u7 = @intCast(128 - mask);
            const span: u128 = (@as(u128, 1) << host_bits) - 1;
            const first = addr & ~span;
            try rangeV6(gpa, list, first, first + span, scope);
        },
    }
}

/// "start end" address pair, both from the same family.
pub fn addRange(gpa: std.mem.Allocator, list: *std.ArrayList([]const u8), start: []const u8, end: []const u8) Error!void {
    const start_text, const start_scope = splitScope(start);
    const end_text, const end_scope = splitScope(end);
    // fping rejects ranges whose start/end scopes differ.
    if (!std.mem.eql(u8, start_scope, end_scope)) return error.ScopeMismatch;

    const s = try parseAddr(start_text);
    const e = try parseAddr(end_text);
    switch (s) {
        .v4 => |sv| switch (e) {
            .v4 => |evv| {
                if (start_scope.len > 0) return error.InvalidScope;
                try rangeV4(gpa, list, sv, evv);
            },
            .v6 => return error.MixedFamilies,
        },
        .v6 => |sv| switch (e) {
            .v6 => |evv| {
                try rangeV6(gpa, list, sv, evv, start_scope);
            },
            .v4 => return error.MixedFamilies,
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
    try addCidr(gpa, &list, "192.168.1.0/30");
    try std.testing.expectEqual(@as(usize, 2), list.items.len);
    try std.testing.expectEqualStrings("192.168.1.1", list.items[0]);
    try std.testing.expectEqualStrings("192.168.1.2", list.items[1]);
}

test "cidr v4 /31 and /32 include all addresses" {
    const gpa = std.testing.allocator;
    var list: std.ArrayList([]const u8) = .empty;
    defer freeList(gpa, &list);
    try addCidr(gpa, &list, "10.0.0.0/31");
    try std.testing.expectEqual(@as(usize, 2), list.items.len);
    try addCidr(gpa, &list, "10.0.0.7/32");
    try std.testing.expectEqual(@as(usize, 3), list.items.len);
    try std.testing.expectEqualStrings("10.0.0.7", list.items[2]);
}

test "cidr v6" {
    const gpa = std.testing.allocator;
    var list: std.ArrayList([]const u8) = .empty;
    defer freeList(gpa, &list);
    try addCidr(gpa, &list, "2001:db8::/126");
    try std.testing.expectEqual(@as(usize, 4), list.items.len);
    try std.testing.expectEqualStrings("2001:db8::", list.items[0]);
    try std.testing.expectEqualStrings("2001:db8::3", list.items[3]);
    try std.testing.expectError(error.InvalidMask, addCidr(gpa, &list, "2001:db8::/64"));

    // NAT64 prefix with an IPv4 tail: parsed since Zig 0.17.1, printed in
    // glibc inet_ntop form (hex words), as fping prints it.
    const before = list.items.len;
    try addCidr(gpa, &list, "64:ff9b::192.0.2.0/126");
    try std.testing.expectEqualStrings("64:ff9b::c000:200", list.items[before]);
    try std.testing.expectEqualStrings("64:ff9b::c000:203", list.items[before + 3]);
}

test "range v4 and limits" {
    const gpa = std.testing.allocator;
    var list: std.ArrayList([]const u8) = .empty;
    defer freeList(gpa, &list);
    try addRange(gpa, &list, "10.0.0.250", "10.0.1.2");
    try std.testing.expectEqual(@as(usize, 9), list.items.len);
    try std.testing.expectEqualStrings("10.0.0.255", list.items[5]);
    try std.testing.expectEqualStrings("10.0.1.0", list.items[6]);
    try std.testing.expectError(error.MixedFamilies, addRange(gpa, &list, "10.0.0.1", "::1"));
    try std.testing.expectError(error.TooManyTargets, addRange(gpa, &list, "10.0.0.0", "10.2.0.1"));
}

test "range with end below start generates nothing and is not an error (fping 8b2dafb)" {
    const gpa = std.testing.allocator;
    var list: std.ArrayList([]const u8) = .empty;
    defer freeList(gpa, &list);
    try addRange(gpa, &list, "10.0.0.2", "10.0.0.1");
    try addRange(gpa, &list, "2001:db8::2", "2001:db8::1");
    try addRange(gpa, &list, "2001:db8:0:1::", "2001:db8::ffff:ffff:ffff:ffff");
    try std.testing.expectEqual(@as(usize, 0), list.items.len);
}

test "v4 range at the top of the address space does not wrap" {
    const gpa = std.testing.allocator;
    var list: std.ArrayList([]const u8) = .empty;
    defer freeList(gpa, &list);
    try addRange(gpa, &list, "255.255.255.254", "255.255.255.255");
    try std.testing.expectEqual(@as(usize, 2), list.items.len);
    try std.testing.expectEqualStrings("255.255.255.254", list.items[0]);
    try std.testing.expectEqualStrings("255.255.255.255", list.items[1]);
}

test "v4 range over the generate limit is too many and leaves the list untouched" {
    const gpa = std.testing.allocator;
    var list: std.ArrayList([]const u8) = .empty;
    defer freeList(gpa, &list);
    try std.testing.expectError(error.TooManyTargets, addRange(gpa, &list, "10.0.0.0", "10.2.0.0"));
    try std.testing.expectEqual(@as(usize, 0), list.items.len);
}

test "v6 range crossing the 64-bit boundary is accepted when small" {
    const gpa = std.testing.allocator;
    var list: std.ArrayList([]const u8) = .empty;
    defer freeList(gpa, &list);
    try addRange(gpa, &list, "2001:db8::ffff:ffff:ffff:fffe", "2001:db8:0:1::1");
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
    try std.testing.expectError(error.TooManyTargets, addRange(gpa, &list, "2001:db8::", "2001:db8:0:2::"));
    try std.testing.expectError(error.TooManyTargets, addRange(gpa, &list, "2001:db8::ffff:ffff:fffe:0", "2001:db8:0:1::ffff"));
    try std.testing.expectError(error.TooManyTargets, addRange(gpa, &list, "::", "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff"));
    try std.testing.expectEqual(@as(usize, 0), list.items.len);
}

test "v6 range and cidr carry scope suffix" {
    const gpa = std.testing.allocator;
    var list: std.ArrayList([]const u8) = .empty;
    defer freeList(gpa, &list);
    try addRange(gpa, &list, "fe80::1%eth0", "fe80::2%eth0");
    try std.testing.expectEqual(@as(usize, 2), list.items.len);
    try std.testing.expectEqualStrings("fe80::1%eth0", list.items[0]);
    try std.testing.expectEqualStrings("fe80::2%eth0", list.items[1]);

    try addCidr(gpa, &list, "fe80::%2/127");
    try std.testing.expectEqualStrings("fe80::%2", list.items[2]);
    try std.testing.expectEqualStrings("fe80::1%2", list.items[3]);

    try std.testing.expectError(error.ScopeMismatch, addRange(gpa, &list, "fe80::1%eth0", "fe80::2%eth1"));
    try std.testing.expectError(error.InvalidScope, addRange(gpa, &list, "10.0.0.1%eth0", "10.0.0.2%eth0"));
}

test {
    // Fuzz harness, seed corpus and reach test (test-only file).
    _ = @import("generate_fuzz.zig");
}
