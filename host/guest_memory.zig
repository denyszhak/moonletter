// SPDX-License-Identifier: GPL-2.0-or-later
//! The kernel's wasm linear memory. wasm2c runs with guard pages: the
//! reservation covers the whole 32-bit index space plus as much again, so
//! any address the translated code forms either lands in memory or faults.

const std = @import("std");
const assert = std.debug.assert;

const reservation_bytes: usize = 8 << 30;
const page_bytes: usize = 16 * 1024;

pub const GuestMemory = struct {
    base: [*]align(page_bytes) u8 = undefined,
    size_bytes: u64 = 0,

    pub fn reserve(size_bytes: u64) !GuestMemory {
        assert(size_bytes <= reservation_bytes / 2);
        const mapping = std.c.mmap(
            null,
            reservation_bytes,
            .{},
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true },
            -1,
            0,
        );
        if (mapping == std.c.MAP_FAILED) return error.ReserveFailed;
        const base: [*]align(page_bytes) u8 = @ptrCast(@alignCast(mapping));
        if (std.c.mprotect(base, @intCast(size_bytes), .{ .READ = true, .WRITE = true }) != 0) {
            return error.CommitFailed;
        }
        return .{ .base = base, .size_bytes = size_bytes };
    }

    pub fn endOfReservation(self: GuestMemory) [*]u8 {
        return self.base + reservation_bytes;
    }

    pub fn bytes(self: GuestMemory) []u8 {
        return self.base[0..@intCast(self.size_bytes)];
    }

    pub fn slice(self: GuestMemory, address: u64, length: u64) []u8 {
        assert(address <= self.size_bytes);
        assert(length <= self.size_bytes - address);
        const start: usize = @intCast(address);
        return self.base[start..][0..@intCast(length)];
    }

    /// The `T` at `address`, unaligned: the kernel's structs follow wasm64
    /// layout, not the host's alignment rules.
    pub fn at(self: GuestMemory, comptime T: type, address: u64) *align(1) T {
        return @ptrCast(self.slice(address, @sizeOf(T)).ptr);
    }

    pub fn hostAddress(self: GuestMemory, address: u64) u64 {
        assert(address <= self.size_bytes);
        return @intFromPtr(self.base) + address;
    }
};
