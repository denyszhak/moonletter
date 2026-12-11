// SPDX-License-Identifier: GPL-2.0-or-later
//! SplitMix64, the generator for the guest's random_get and for
//! disk latencies. Two independent streams keep latency draws from shifting
//! the guest's random bytes.

const std = @import("std");
const assert = std.debug.assert;

pub const SplitMix64 = struct {
    state: u64,

    pub fn next(self: *SplitMix64) u64 {
        self.state +%= 0x9e3779b97f4a7c15;
        var z = self.state;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        return z ^ (z >> 31);
    }

    /// Fills `bytes` with outputs in little-endian order. A partial last
    /// output is truncated, so the stream advances by one
    /// output per started 8 bytes.
    pub fn fill(self: *SplitMix64, bytes: []u8) void {
        var offset: usize = 0;
        while (offset < bytes.len) : (offset += 8) {
            var word: [8]u8 = undefined;
            std.mem.writeInt(u64, &word, self.next(), .little);
            const count = @min(word.len, bytes.len - offset);
            @memcpy(bytes[offset..][0..count], word[0..count]);
        }
    }

    /// A value in [min, max]. An empty or one-value range draws nothing, so
    /// a fixed latency leaves the stream where it was.
    pub fn between(self: *SplitMix64, min: u64, max: u64) u64 {
        if (max <= min) return min;
        assert(max - min < std.math.maxInt(u64));
        return min + self.next() % (max - min + 1);
    }
};

test "next matches the SplitMix64 reference sequence" {
    var random: SplitMix64 = .{ .state = 0 };
    try std.testing.expectEqual(@as(u64, 0xe220a8397b1dcdaf), random.next());
    try std.testing.expectEqual(@as(u64, 0x6e789e6aa1b965f4), random.next());
    try std.testing.expectEqual(@as(u64, 0x06c45d188009454f), random.next());
}

test "fill writes outputs little-endian and truncates the last one" {
    var random: SplitMix64 = .{ .state = 1 };
    var bytes: [11]u8 = undefined;
    random.fill(&bytes);
    const expected = [_]u8{ 193, 92, 2, 137, 236, 45, 10, 145, 103, 236, 142 };
    try std.testing.expectEqualSlices(u8, &expected, &bytes);

    var reference: SplitMix64 = .{ .state = 1 };
    _ = reference.next();
    _ = reference.next();
    try std.testing.expectEqual(reference.state, random.state);
}

test "fill of nothing draws nothing" {
    var random: SplitMix64 = .{ .state = 7 };
    random.fill(&.{});
    try std.testing.expectEqual(@as(u64, 7), random.state);
}

test "between stays in range and a fixed value draws nothing" {
    var random: SplitMix64 = .{ .state = 42 };
    for (0..1000) |_| {
        const value = random.between(50, 200);
        try std.testing.expect(value >= 50);
        try std.testing.expect(value <= 200);
    }
    const state = random.state;
    try std.testing.expectEqual(@as(u64, 100), random.between(100, 100));
    try std.testing.expectEqual(state, random.state);
}
