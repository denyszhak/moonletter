// SPDX-License-Identifier: GPL-2.0-or-later
//! The guest's virtual clock. Every read of a non-realtime clock moves time
//! on by one fixed step, and an idle guest jumps straight to its next
//! deadline, so guest time depends only on what the guest does.

const std = @import("std");
const assert = std.debug.assert;

/// 2027-01-01T00:00:00Z, the realtime clock's value at virtual time zero.
pub const realtime_epoch_ns: u64 = 1_798_761_600_000_000_000;

/// WASI clock ids.
pub const Id = enum(u32) {
    realtime = 0,
    monotonic = 1,
    process_cputime = 2,
    thread_cputime = 3,
    _,

    pub fn valid(id: Id) bool {
        return @intFromEnum(id) <= @intFromEnum(Id.thread_cputime);
    }
};

pub const VirtualClock = struct {
    now_ns: u64 = 0,
    start_ns: u64 = 0,
    step_ns: u64 = 5000,
    reads: u64 = 0,
    jumps: u64 = 0,
    idle_ns: u64 = 0,

    pub fn init(start_ns: u64, step_ns: u64) VirtualClock {
        return .{ .now_ns = start_ns, .start_ns = start_ns, .step_ns = step_ns };
    }

    /// A read of clock `id`. The realtime clock is only an offset of the
    /// monotonic one and does not advance it.
    pub fn read(self: *VirtualClock, id: Id) u64 {
        assert(id.valid());
        if (id != .realtime) {
            self.now_ns += self.step_ns;
            self.reads += 1;
        }
        return self.value(id);
    }

    /// Clock `id` without reading it. poll_oneoff subscriptions name any
    /// id, and every id but realtime reads as the monotonic clock.
    pub fn value(self: VirtualClock, id: Id) u64 {
        return if (id == .realtime) realtime_epoch_ns + self.now_ns else self.now_ns;
    }

    /// Skips idle time up to `target_ns`. Time never moves backwards.
    pub fn advanceTo(self: *VirtualClock, target_ns: u64) void {
        if (target_ns <= self.now_ns) return;
        self.idle_ns += target_ns - self.now_ns;
        self.now_ns = target_ns;
        self.jumps += 1;
        assert(self.now_ns >= self.start_ns);
    }

    pub fn elapsedNs(self: VirtualClock) u64 {
        assert(self.now_ns >= self.start_ns);
        return self.now_ns - self.start_ns;
    }
};

test "a monotonic read advances by one step, a realtime read does not" {
    var clock = VirtualClock.init(1_000, 5);
    try std.testing.expectEqual(@as(u64, 1_005), clock.read(.monotonic));
    try std.testing.expectEqual(@as(u64, 1_010), clock.read(.thread_cputime));
    try std.testing.expectEqual(realtime_epoch_ns + 1_010, clock.read(.realtime));
    try std.testing.expectEqual(@as(u64, 2), clock.reads);
    try std.testing.expectEqual(@as(u64, 10), clock.elapsedNs());
}

test "advanceTo skips forward only and counts the idle time" {
    var clock = VirtualClock.init(100, 5);
    clock.advanceTo(50);
    try std.testing.expectEqual(@as(u64, 100), clock.now_ns);
    try std.testing.expectEqual(@as(u64, 0), clock.jumps);
    clock.advanceTo(400);
    try std.testing.expectEqual(@as(u64, 400), clock.now_ns);
    try std.testing.expectEqual(@as(u64, 300), clock.idle_ns);
    try std.testing.expectEqual(@as(u64, 1), clock.jumps);
}

test "only the four WASI clocks are valid" {
    try std.testing.expect(Id.valid(@enumFromInt(3)));
    try std.testing.expect(!Id.valid(@enumFromInt(4)));
}
