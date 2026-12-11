// SPDX-License-Identifier: GPL-2.0-or-later
//! The guest's console output and its input queue. Each output line is
//! stamped with host wall and CPU time, which the run report uses to time
//! the benchmark workloads; the guest never sees these stamps.

const std = @import("std");
const assert = std.debug.assert;

pub const Line = struct {
    host_ns: u64,
    cpu_ns: u64,
    start: usize,
    end: usize,
};

pub const Output = struct {
    bytes: std.ArrayListUnmanaged(u8) = .empty,
    lines: std.ArrayListUnmanaged(Line) = .empty,
    line_start: usize = 0,
    echo: bool = true,

    pub fn append(
        self: *Output,
        gpa: std.mem.Allocator,
        bytes: []const u8,
        host_ns: u64,
        cpu_ns: u64,
    ) !void {
        const before = self.bytes.items.len;
        try self.bytes.appendSlice(gpa, bytes);
        for (self.bytes.items[before..], before..) |byte, index| {
            if (byte != '\n') continue;
            try self.lines.append(gpa, .{
                .host_ns = host_ns,
                .cpu_ns = cpu_ns,
                .start = self.line_start,
                .end = index,
            });
            self.line_start = index + 1;
        }
        assert(self.line_start <= self.bytes.items.len);
    }

    pub fn text(self: Output, line: Line) []const u8 {
        assert(line.start <= line.end);
        assert(line.end < self.bytes.items.len);
        return self.bytes.items[line.start..line.end];
    }
};

pub const Input = struct {
    bytes: std.ArrayListUnmanaged(u8) = .empty,
    read_offset: usize = 0,

    pub fn queued(self: Input) usize {
        assert(self.read_offset <= self.bytes.items.len);
        return self.bytes.items.len - self.read_offset;
    }

    pub fn push(self: *Input, gpa: std.mem.Allocator, bytes: []const u8) !void {
        try self.bytes.appendSlice(gpa, bytes);
    }

    /// Copies up to `target.len` queued bytes into `target`.
    pub fn take(self: *Input, target: []u8) usize {
        const count = @min(target.len, self.queued());
        @memcpy(target[0..count], self.bytes.items[self.read_offset..][0..count]);
        self.read_offset += count;
        return count;
    }
};

const testing = std.testing;

test "output splits lines and stamps each with the time of its write" {
    const gpa = testing.allocator;
    var output: Output = .{ .echo = false };
    defer output.bytes.deinit(gpa);
    defer output.lines.deinit(gpa);
    try output.append(gpa, "a\nbc", 1, 10);
    try output.append(gpa, "d\n\n", 2, 20);
    try testing.expectEqual(@as(usize, 3), output.lines.items.len);
    try testing.expectEqualStrings("a", output.text(output.lines.items[0]));
    try testing.expectEqualStrings("bcd", output.text(output.lines.items[1]));
    try testing.expectEqualStrings("", output.text(output.lines.items[2]));
    try testing.expectEqual(@as(u64, 2), output.lines.items[1].host_ns);
    try testing.expectEqual(@as(u64, 20), output.lines.items[1].cpu_ns);
}

test "input hands out queued bytes in order" {
    const gpa = testing.allocator;
    var input: Input = .{};
    defer input.bytes.deinit(gpa);
    try input.push(gpa, "hello");
    var buffer: [3]u8 = undefined;
    try testing.expectEqual(@as(usize, 3), input.take(&buffer));
    try testing.expectEqualStrings("hel", &buffer);
    try testing.expectEqual(@as(usize, 2), input.take(&buffer));
    try testing.expectEqualStrings("lo", buffer[0..2]);
    try testing.expectEqual(@as(usize, 0), input.queued());
}
