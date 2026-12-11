// SPDX-License-Identifier: GPL-2.0-or-later
//! The host of the native kernel: unkernel's Linux, translated from wasm to
//! C by wasm2c and compiled natively, restored from an unkernel snapshot and
//! run with deterministic inputs. A virtual clock that advances per
//! read, seeded random bytes, disks in memory, and interrupts raised only
//! inside host calls make every run with the same inputs repeat bit for bit.

const std = @import("std");
const assert = std.debug.assert;

const clock = @import("clock.zig");
const disk = @import("disk.zig");
const machine_module = @import("machine.zig");
const snapshot_module = @import("snapshot.zig");
const wasm_runtime = @import("wasm_runtime.zig");
const GuestMemory = @import("guest_memory.zig").GuestMemory;
const Options = @import("options.zig").Options;
const SplitMix64 = @import("random.zig").SplitMix64;
const machine = &machine_module.machine;

comptime {
    _ = @import("block_device.zig");
    _ = @import("kernel_imports.zig");
    _ = @import("kwemu_router.zig");
    _ = @import("stubs.zig");
    _ = @import("tasks.zig");
    _ = @import("wasi.zig");
}

extern fn clock_gettime_nsec_np(clock_id: c_int) u64;

pub fn monotonicNs() u64 {
    const clock_monotonic_raw = 4;
    return clock_gettime_nsec_np(clock_monotonic_raw);
}

/// This thread's CPU time. The run is one thread and the machine may be
/// shared, so CPU time is the fairer cost.
pub fn threadCpuNs() u64 {
    const clock_thread_cputime_id = 16;
    return clock_gettime_nsec_np(clock_thread_cputime_id);
}

pub fn fatal(comptime format: []const u8, arguments: anytype) noreturn {
    var buffer: [512]u8 = undefined;
    const message = std.fmt.bufPrint(&buffer, "[ndhost] fatal: " ++ format ++ "\n", arguments) catch
        "[ndhost] fatal\n";
    _ = std.c.write(2, message.ptr, message.len);
    std.c.exit(255);
}

pub fn log(comptime format: []const u8, arguments: anytype) void {
    var buffer: [512]u8 = undefined;
    const line = "[ndhost] " ++ format ++ "\n";
    const message = std.fmt.bufPrint(&buffer, line, arguments) catch return;
    _ = std.c.write(2, message.ptr, message.len);
}

/// A call of a device this host does not offer. The first few are logged:
/// a kernel probing for devices calls each once, a loop calls one forever.
pub fn stubCall(comptime device: []const u8) void {
    machine.counters.stub_calls += 1;
    if (machine.counters.stub_calls <= 20) {
        log("device import {s} called (device absent)", .{device});
    }
}

pub const Disks = struct {
    distro: []u8,
    payload: []u8,
    data: ?*disk.SparseImage,
};

/// Builds the machine: memory, the translated kernel's instance, the
/// snapshot's memory and clock, the disks and the seeded input streams.
pub fn boot(
    gpa: std.mem.Allocator,
    options: *const Options,
    snapshot: snapshot_module.Snapshot,
    disks: Disks,
) void {
    machine.gpa = gpa;
    machine.console_output.echo = !options.quiet;
    machine.disks[0] = .{ .image = .{ .flat = disks.distro }, .read_only = true };
    machine.disks[1] = .{ .image = .{ .flat = disks.payload }, .read_only = true };
    if (disks.data) |data| machine.disks[2] = .{ .image = .{ .sparse = data }, .read_only = false };
    machine.disk_latency = .{
        .write = options.write_latency,
        .flush = options.flush_latency,
        .random = .{ .state = options.diskLatencySeed() },
    };

    machine.memory = GuestMemory.reserve(snapshot.memory_bytes) catch |err| {
        const memory_bytes = snapshot.memory_bytes;
        fatal("cannot map {d} bytes of guest memory: {s}", .{ memory_bytes, @errorName(err) });
    };
    const pages = snapshot.memory_bytes / wasm_runtime.page_bytes;
    machine.wasm_memory = .{
        .data = machine.memory.base,
        .data_end = machine.memory.endOfReservation(),
        .page_size = wasm_runtime.page_bytes,
        .pages = pages,
        .max_pages = pages,
        .size = snapshot.memory_bytes,
        .is64 = false,
    };
    wasm_runtime.instantiate(&machine.instance);
    machine.irq_address = wasm_runtime.hostIrqsAddress(&machine.instance);

    const banner = cString(wasm_runtime.linuxBannerAddress(&machine.instance));
    if (!snapshot_module.matchesBanner(snapshot, banner)) {
        fatal("snapshot from another kernel build", .{});
    }
    snapshot_module.restore(snapshot, machine.memory, wasm_runtime.endAddress(&machine.instance));
    machine.memory.at(u32, machine.irq_address).* = 0;

    machine.clock = clock.VirtualClock.init(snapshot.monotonic_ns, options.stepNs());
    machine.random = .{ .state = options.seed };
    const text = std.fmt.allocPrint(gpa, "{s}; sudo poweroff\n", .{options.command}) catch {
        fatal("out of memory", .{});
    };
    const command_at_ns = machine.clock.now_ns + options.command_at_ms * std.time.ns_per_ms;
    machine.command = .{ .at_ns = command_at_ns, .text = text };
}

fn cString(address: u64) []const u8 {
    const bytes = machine.memory.bytes()[@intCast(address)..];
    const length = std.mem.indexOfScalar(u8, bytes, 0) orelse {
        fatal("unterminated string at 0x{x}", .{address});
    };
    return bytes[0..length];
}
