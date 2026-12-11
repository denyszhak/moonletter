// SPDX-License-Identifier: GPL-2.0-or-later
//! unkernel's kernel snapshots, as the SDK's encodeSnapshot writes them.
//! Layout: the magic "KWSNAP1\n", a u32 header length, a JSON header, the
//! recorded console input (unused here), then the non-zero 64 KiB chunks of
//! memory, each a u32 chunk index followed by its bytes.

const std = @import("std");
const assert = std.debug.assert;

const GuestMemory = @import("guest_memory.zig").GuestMemory;

const magic = "KWSNAP1\n";
pub const chunk_bytes: usize = 64 * 1024;

pub const Snapshot = struct {
    /// The kernel's linux_banner, which names the exact build.
    fingerprint: []const u8,
    memory_bytes: u64,
    monotonic_ns: u64,
    chunk_count: u64,
    chunks: []const u8,
};

pub fn parse(arena: std.mem.Allocator, bytes: []const u8) !Snapshot {
    if (!std.mem.startsWith(u8, bytes, magic)) return error.NotASnapshot;
    if (bytes.len < magic.len + 4) return error.SnapshotTruncated;
    const header_bytes = std.mem.readInt(u32, bytes[magic.len..][0..4], .little);
    const header_start = magic.len + 4;
    if (bytes.len < header_start + header_bytes) return error.SnapshotTruncated;
    const parsed = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        bytes[header_start..][0..header_bytes],
        .{},
    );
    if (parsed != .object) return error.SnapshotHeaderInvalid;
    const header = parsed.object;
    const input_bytes = try headerInteger(header, "inputBytes");
    const chunks_start = header_start + header_bytes + input_bytes;
    if (bytes.len < chunks_start) return error.SnapshotTruncated;
    const snapshot: Snapshot = .{
        .fingerprint = try headerString(header, "fingerprint"),
        .memory_bytes = try headerInteger(header, "memoryBytes"),
        .monotonic_ns = try monotonicNs(header),
        .chunk_count = try headerInteger(header, "chunks"),
        .chunks = bytes[@intCast(chunks_start)..],
    };
    const chunks_bytes = snapshot.chunk_count * (4 + chunk_bytes);
    if (snapshot.chunks.len < chunks_bytes) return error.SnapshotTruncated;
    return snapshot;
}

fn headerInteger(header: std.json.ObjectMap, name: []const u8) !u64 {
    const value = header.get(name) orelse return error.SnapshotHeaderInvalid;
    if (value != .integer or value.integer < 0) return error.SnapshotHeaderInvalid;
    return @intCast(value.integer);
}

fn headerString(header: std.json.ObjectMap, name: []const u8) ![]const u8 {
    const value = header.get(name) orelse return error.SnapshotHeaderInvalid;
    if (value != .string) return error.SnapshotHeaderInvalid;
    return value.string;
}

/// The header records the kernel's monotonic clock in milliseconds, as a float.
fn monotonicNs(header: std.json.ObjectMap) !u64 {
    const value = header.get("monotonicMs") orelse return error.SnapshotHeaderInvalid;
    const milliseconds: f64 = switch (value) {
        .float => |float| float,
        .integer => |integer| @floatFromInt(integer),
        else => return error.SnapshotHeaderInvalid,
    };
    if (milliseconds < 0) return error.SnapshotHeaderInvalid;
    return @intFromFloat(@round(milliseconds * 1e6));
}

/// Whether the snapshot was taken from this kernel build.
pub fn matchesBanner(snapshot: Snapshot, banner: []const u8) bool {
    return std.mem.eql(u8, std.mem.trim(u8, banner, " \n\r\t"), snapshot.fingerprint);
}

/// Replaces what instantiation wrote below `kernel_end` with the
/// snapshot's memory: everything is cleared, then the non-zero chunks are
/// copied in.
pub fn restore(snapshot: Snapshot, memory: GuestMemory, kernel_end: u64) void {
    assert(snapshot.memory_bytes == memory.size_bytes);
    @memset(memory.slice(0, @min(kernel_end, snapshot.memory_bytes)), 0);
    var offset: usize = 0;
    for (0..snapshot.chunk_count) |_| {
        const index = std.mem.readInt(u32, snapshot.chunks[offset..][0..4], .little);
        const target = memory.slice(@as(u64, index) * chunk_bytes, chunk_bytes);
        @memcpy(target, snapshot.chunks[offset + 4 ..][0..chunk_bytes]);
        offset += 4 + chunk_bytes;
    }
    assert(offset <= snapshot.chunks.len);
}

const testing = std.testing;

fn snapshotBytes(
    gpa: std.mem.Allocator,
    header: []const u8,
    input: []const u8,
    chunk_index: u32,
) ![]u8 {
    var bytes: std.ArrayListUnmanaged(u8) = .empty;
    errdefer bytes.deinit(gpa);
    try bytes.appendSlice(gpa, magic);
    var length: [4]u8 = undefined;
    std.mem.writeInt(u32, &length, @intCast(header.len), .little);
    try bytes.appendSlice(gpa, &length);
    try bytes.appendSlice(gpa, header);
    try bytes.appendSlice(gpa, input);
    std.mem.writeInt(u32, &length, chunk_index, .little);
    try bytes.appendSlice(gpa, &length);
    try bytes.appendNTimes(gpa, 0x5a, chunk_bytes);
    return bytes.toOwnedSlice(gpa);
}

test "parse reads the header and finds the chunks after the console input" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const header =
        \\{"fingerprint":"Linux version 6.1","memoryBytes":131072,
        \\"monotonicMs":1.5,"chunks":1,"inputBytes":3}
    ;
    const bytes = try snapshotBytes(testing.allocator, header, "abc", 1);
    defer testing.allocator.free(bytes);
    const snapshot = try parse(arena_state.allocator(), bytes);
    try testing.expectEqualStrings("Linux version 6.1", snapshot.fingerprint);
    try testing.expectEqual(@as(u64, 131072), snapshot.memory_bytes);
    try testing.expectEqual(@as(u64, 1_500_000), snapshot.monotonic_ns);
    try testing.expectEqual(@as(u64, 1), snapshot.chunk_count);
    try testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, snapshot.chunks[0..4], .little));
    try testing.expect(matchesBanner(snapshot, "Linux version 6.1\n"));
}

test "parse rejects other files and incomplete snapshots" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectError(error.NotASnapshot, parse(arena, "ELF"));
    const header =
        \\{"fingerprint":"x","memoryBytes":65536,"monotonicMs":0,"chunks":2,"inputBytes":0}
    ;
    const bytes = try snapshotBytes(testing.allocator, header, "", 0);
    defer testing.allocator.free(bytes);
    try testing.expectError(error.SnapshotTruncated, parse(arena, bytes));
    const no_chunks =
        \\{"fingerprint":"x","memoryBytes":65536,"monotonicMs":0,"inputBytes":0}
    ;
    const missing = try snapshotBytes(testing.allocator, no_chunks, "", 0);
    defer testing.allocator.free(missing);
    try testing.expectError(error.SnapshotHeaderInvalid, parse(arena, missing));
}
