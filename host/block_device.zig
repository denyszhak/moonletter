// SPDX-License-Identifier: GPL-2.0-or-later
//! unkernel's block driver imports. Disk 0 is the distribution image, 1 the
//! workload payload, 2 an optional writable data disk. Reads complete at
//! once. On the writable disk each write and flush draws a latency from
//! a seeded range and completes through the pending queue, so the
//! order in which the guest sees completions is fixed by the seed.

const std = @import("std");
const assert = std.debug.assert;

const disk = @import("disk.zig");
const host = @import("host.zig");
const machine = &@import("machine.zig").machine;

const Operation = enum(u32) { read = 0, write = 1, flush = 2, _ };

/// Linux errno values the driver passes back to the kernel.
const enodev: i32 = -19;
const eio: i32 = -5;
const erofs: i32 = -30;
const eopnotsupp: i32 = -95;

/// What block_submit returns: done now, or done later through the queue.
const submitted_done: u32 = 0;
const submitted_pending: u32 = 1;

fn status(value: i32) u32 {
    return @bitCast(value);
}

/// The kernel's request: device, operation, start sector, byte count and
/// a list of (guest address, length) segments.
const Request = struct {
    address: u64,
    device: u32,
    operation: Operation,
    offset: u64,
    bytes: u64,
    segment_count: u32,

    /// Linux leaves a flush's sector at (sector_t)-1, and a bad request may
    /// name any sector: the offset saturates, which puts it past every disk.
    fn read(address: u64) Request {
        const memory = machine.memory;
        return .{
            .address = address,
            .device = memory.at(u32, address).*,
            .operation = @enumFromInt(memory.at(u32, address + 4).*),
            .offset = memory.at(u64, address + 8).* *| disk.sector_bytes,
            .bytes = memory.at(u64, address + 16).*,
            .segment_count = memory.at(u32, address + 24).*,
        };
    }

    fn segment(self: Request, index: u32) []u8 {
        const entry = self.address + 32 + 16 * @as(u64, index);
        const memory = machine.memory;
        return memory.slice(memory.at(u64, entry).*, memory.at(u64, entry + 8).*);
    }
};

fn diskAt(device: u32) ?disk.Disk {
    if (device >= machine.disks.len) return null;
    return machine.disks[device];
}

export fn w2c_unkernel_wasm_driver_block_info(
    _: ?*anyopaque,
    device: u32,
    info_address: u64,
) callconv(.c) u32 {
    const target = diskAt(device) orelse return status(enodev);
    machine.memory.at(u64, info_address).* = target.sizeBytes();
    machine.memory.at(u32, info_address + 8).* = @intFromBool(target.read_only);
    machine.memory.at(u32, info_address + 12).* = disk.sector_bytes;
    return 0;
}

export fn w2c_unkernel_wasm_driver_block_submit(
    _: ?*anyopaque,
    request_address: u64,
) callconv(.c) u32 {
    const request = Request.read(request_address);
    const target = diskAt(request.device) orelse return status(enodev);
    if (request.operation != .flush and request.offset +| request.bytes > target.sizeBytes()) {
        return status(eio);
    }
    return switch (target.image) {
        .sparse => |image| submitSparse(request, image),
        .flat => |bytes| submitFlat(request, bytes, target.read_only),
    };
}

fn submitSparse(request: Request, image: *disk.SparseImage) u32 {
    const latency = &machine.disk_latency;
    const latency_ns = switch (request.operation) {
        .read => {
            transferSparse(request, image);
            machine.counters.disk_reads += 1;
            return submitted_done;
        },
        .write => blk: {
            transferSparse(request, image);
            machine.counters.disk_writes += 1;
            break :blk latency.draw(latency.write);
        },
        .flush => blk: {
            machine.counters.disk_flushes += 1;
            break :blk latency.draw(latency.flush);
        },
        _ => return status(eopnotsupp),
    };
    if (latency_ns == 0) return submitted_done;
    const pending: disk.PendingQueue.Pending = .{
        .due_ns = machine.clock.now_ns + latency_ns,
        .request = request.address,
    };
    machine.pending.insert(machine.gpa, pending) catch host.fatal("out of memory", .{});
    machine.counters.disk_delayed += 1;
    return submitted_pending;
}

fn transferSparse(request: Request, image: *disk.SparseImage) void {
    var position = request.offset;
    for (0..request.segment_count) |index| {
        const bytes = request.segment(@intCast(index));
        if (request.operation == .read) {
            image.read(position, bytes);
        } else {
            image.write(machine.gpa, position, bytes) catch host.fatal("out of memory", .{});
        }
        position += bytes.len;
    }
}

/// A flat image is a file read whole into memory. Reads past its end
/// return zeroes, so an image need not be a whole number of sectors.
fn submitFlat(request: Request, image: []u8, read_only: bool) u32 {
    switch (request.operation) {
        .read, .write => {},
        .flush => return submitted_done,
        _ => return status(eopnotsupp),
    }
    if (request.operation == .write and read_only) return status(erofs);
    var position: usize = @intCast(request.offset);
    for (0..request.segment_count) |index| {
        const bytes = request.segment(@intCast(index));
        const count = @min(image.len -| position, bytes.len);
        if (request.operation == .read) {
            @memcpy(bytes[0..count], image[position..][0..count]);
            @memset(bytes[count..], 0);
        } else {
            @memcpy(image[position..][0..count], bytes[0..count]);
        }
        position += bytes.len;
    }
    // Flat disks are mounted read-only, so every transfer that gets here is
    // counted as a read.
    machine.counters.disk_reads += 1;
    machine.counters.disk_read_bytes += request.bytes;
    return submitted_done;
}

export fn w2c_unkernel_wasm_driver_block_reap(_: ?*anyopaque) callconv(.c) u64 {
    return machine.completions.pop() orelse 0;
}
