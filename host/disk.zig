// SPDX-License-Identifier: GPL-2.0-or-later
//! In-memory disks and the queues of the block driver. A writable disk is a
//! copy-on-write view of a compact image. Writes and
//! flushes complete at once but report completion at a virtual time drawn
//! from a seeded latency range.

const std = @import("std");
const assert = std.debug.assert;

pub const sector_bytes: u64 = 512;

/// A latency drawn uniformly from [min_ns, max_ns] for each request.
pub const LatencyRange = struct { min_ns: u64 = 0, max_ns: u64 = 0 };

pub const Disk = struct {
    image: Image,
    read_only: bool,

    pub const Image = union(enum) {
        flat: []u8,
        sparse: *SparseImage,
    };

    pub fn sizeBytes(self: Disk) u64 {
        return switch (self.image) {
            .flat => |bytes| bytes.len,
            .sparse => |sparse| sparse.size_bytes,
        };
    }
};

pub const SparseImage = struct {
    size_bytes: u64,
    chunks: std.AutoHashMapUnmanaged(u32, Chunk) = .empty,

    pub const chunk_bytes: usize = 64 * 1024;

    /// Chunks of the compact image are borrowed until their first write.
    const Chunk = struct { bytes: [*]u8, owned: bool };

    /// Compact image layout, little-endian: u64 disk size, u32 chunk count,
    /// then per chunk a u32 chunk index and the chunk's 64 KiB.
    pub fn initCompact(gpa: std.mem.Allocator, compact: []u8) !SparseImage {
        if (compact.len < 12) return error.CompactImageTruncated;
        var image: SparseImage = .{ .size_bytes = std.mem.readInt(u64, compact[0..8], .little) };
        errdefer image.chunks.deinit(gpa);
        const count = std.mem.readInt(u32, compact[8..12], .little);
        const record_bytes = 4 + chunk_bytes;
        if (compact.len < 12 + @as(u64, count) * record_bytes) return error.CompactImageTruncated;
        try image.chunks.ensureTotalCapacity(gpa, count);
        var offset: usize = 12;
        for (0..count) |_| {
            const index = std.mem.readInt(u32, compact[offset..][0..4], .little);
            const chunk_offset = @as(u64, index) * chunk_bytes;
            if (chunk_offset >= image.size_bytes) return error.CompactImageChunkOutside;
            const bytes = compact[offset + 4 ..].ptr;
            image.chunks.putAssumeCapacity(index, .{ .bytes = bytes, .owned = false });
            offset += record_bytes;
        }
        return image;
    }

    pub fn read(self: *const SparseImage, offset: u64, target: []u8) void {
        assert(offset + target.len <= self.size_bytes);
        var done: usize = 0;
        while (done < target.len) {
            const position = offset + done;
            const in_chunk: usize = @intCast(position % chunk_bytes);
            const count = @min(chunk_bytes - in_chunk, target.len - done);
            const piece = target[done..][0..count];
            if (self.chunks.get(@intCast(position / chunk_bytes))) |chunk| {
                @memcpy(piece, chunk.bytes[in_chunk..][0..count]);
            } else {
                @memset(piece, 0);
            }
            done += count;
        }
    }

    pub fn write(
        self: *SparseImage,
        gpa: std.mem.Allocator,
        offset: u64,
        source: []const u8,
    ) !void {
        assert(offset + source.len <= self.size_bytes);
        var done: usize = 0;
        while (done < source.len) {
            const position = offset + done;
            const in_chunk: usize = @intCast(position % chunk_bytes);
            const count = @min(chunk_bytes - in_chunk, source.len - done);
            const chunk = try self.ownedChunk(gpa, @intCast(position / chunk_bytes));
            @memcpy(chunk[in_chunk..][0..count], source[done..][0..count]);
            done += count;
        }
    }

    fn ownedChunk(self: *SparseImage, gpa: std.mem.Allocator, index: u32) ![]u8 {
        const entry = try self.chunks.getOrPut(gpa, index);
        const chunk = entry.value_ptr;
        if (entry.found_existing and chunk.owned) return chunk.bytes[0..chunk_bytes];
        const copy = try gpa.alloc(u8, chunk_bytes);
        if (entry.found_existing) {
            @memcpy(copy, entry.value_ptr.bytes[0..chunk_bytes]);
        } else {
            @memset(copy, 0);
        }
        entry.value_ptr.* = .{ .bytes = copy.ptr, .owned = true };
        return copy;
    }
};

/// Requests that completed at once but report completion at `due_ns`.
pub const PendingQueue = struct {
    items: std.ArrayListUnmanaged(Pending) = .empty,

    pub const Pending = struct { due_ns: u64, request: u64 };

    /// Keeps due order. Requests due at the same time keep submit order,
    /// which the guest can observe.
    pub fn insert(self: *PendingQueue, gpa: std.mem.Allocator, pending: Pending) !void {
        var index = self.items.items.len;
        while (index > 0 and self.items.items[index - 1].due_ns > pending.due_ns) index -= 1;
        try self.items.insert(gpa, index, pending);
        if (index > 0) assert(self.items.items[index - 1].due_ns <= pending.due_ns);
    }

    pub fn nextDueNs(self: PendingQueue) ?u64 {
        if (self.items.items.len == 0) return null;
        return self.items.items[0].due_ns;
    }

    pub fn popDue(self: *PendingQueue, now_ns: u64) ?Pending {
        const due_ns = self.nextDueNs() orelse return null;
        if (due_ns > now_ns) return null;
        return self.items.orderedRemove(0);
    }
};

/// Completed requests the guest has not reaped yet, oldest first.
pub const CompletionQueue = struct {
    requests: std.ArrayListUnmanaged(u64) = .empty,
    head: usize = 0,

    pub fn push(self: *CompletionQueue, gpa: std.mem.Allocator, request: u64) !void {
        assert(request != 0);
        try self.requests.append(gpa, request);
    }

    pub fn pop(self: *CompletionQueue) ?u64 {
        assert(self.head <= self.requests.items.len);
        if (self.head == self.requests.items.len) return null;
        const request = self.requests.items[self.head];
        self.head += 1;
        if (self.head == self.requests.items.len) {
            self.requests.clearRetainingCapacity();
            self.head = 0;
        }
        return request;
    }
};

const testing = std.testing;

fn compactImage(gpa: std.mem.Allocator, size_bytes: u64, index: u32, fill: u8) ![]u8 {
    const compact = try gpa.alloc(u8, 12 + 4 + SparseImage.chunk_bytes);
    std.mem.writeInt(u64, compact[0..8], size_bytes, .little);
    std.mem.writeInt(u32, compact[8..12], 1, .little);
    std.mem.writeInt(u32, compact[12..16], index, .little);
    @memset(compact[16..], fill);
    return compact;
}

test "a sparse image reads its chunks, zeroes elsewhere, and copies on write" {
    const gpa = testing.allocator;
    const compact = try compactImage(gpa, 4 * SparseImage.chunk_bytes, 1, 0xab);
    defer gpa.free(compact);
    var image = try SparseImage.initCompact(gpa, compact);
    defer {
        var chunks = image.chunks.valueIterator();
        while (chunks.next()) |chunk| {
            const bytes: []u8 = chunk.bytes[0..SparseImage.chunk_bytes];
            if (chunk.owned) gpa.free(bytes);
        }
        image.chunks.deinit(gpa);
    }

    var bytes: [8]u8 = undefined;
    image.read(SparseImage.chunk_bytes - 4, &bytes);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0xab, 0xab, 0xab, 0xab }, &bytes);

    try image.write(gpa, SparseImage.chunk_bytes - 2, &.{ 1, 2, 3, 4 });
    image.read(SparseImage.chunk_bytes - 4, &bytes);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 1, 2, 3, 4, 0xab, 0xab }, &bytes);
    try testing.expectEqual(@as(u8, 0xab), compact[16 + 2]);
}

test "a truncated or out-of-range compact image is rejected" {
    const gpa = testing.allocator;
    const compact = try compactImage(gpa, SparseImage.chunk_bytes, 1, 0);
    defer gpa.free(compact);
    const truncated = SparseImage.initCompact(gpa, compact[0..20]);
    try testing.expectError(error.CompactImageTruncated, truncated);
    try testing.expectError(error.CompactImageChunkOutside, SparseImage.initCompact(gpa, compact));
}

test "pending requests come out in due order, ties in submit order" {
    const gpa = testing.allocator;
    var queue: PendingQueue = .{};
    defer queue.items.deinit(gpa);
    try queue.insert(gpa, .{ .due_ns = 30, .request = 1 });
    try queue.insert(gpa, .{ .due_ns = 10, .request = 2 });
    try queue.insert(gpa, .{ .due_ns = 30, .request = 3 });
    try queue.insert(gpa, .{ .due_ns = 20, .request = 4 });
    try testing.expectEqual(@as(?u64, 10), queue.nextDueNs());
    try testing.expectEqual(@as(?PendingQueue.Pending, null), queue.popDue(9));
    const order = [_]u64{ 2, 4, 1, 3 };
    for (order) |request| try testing.expectEqual(request, queue.popDue(30).?.request);
    try testing.expectEqual(@as(?PendingQueue.Pending, null), queue.popDue(1000));
}

test "completions are reaped oldest first and the queue rewinds when empty" {
    const gpa = testing.allocator;
    var queue: CompletionQueue = .{};
    defer queue.requests.deinit(gpa);
    try queue.push(gpa, 5);
    try queue.push(gpa, 6);
    try testing.expectEqual(@as(?u64, 5), queue.pop());
    try testing.expectEqual(@as(?u64, 6), queue.pop());
    try testing.expectEqual(@as(usize, 0), queue.head);
    try testing.expectEqual(@as(?u64, null), queue.pop());
}
