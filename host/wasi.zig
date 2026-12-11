// SPDX-License-Identifier: GPL-2.0-or-later
//! The WASI preview 1 calls unkernel imports, as unkernel's wasi.ts answers
//! them, with a deterministic clock, random bytes and poll. Pointers
//! and lengths are guest addresses in the kernel's memory.

const std = @import("std");
const assert = std.debug.assert;

const clock = @import("clock.zig");
const host = @import("host.zig");
const machine_module = @import("machine.zig");
const tasks = @import("tasks.zig");
const machine = &machine_module.machine;

const Errno = enum(u32) {
    success = 0,
    again = 6,
    badf = 8,
    inval = 28,
    noent = 44,
};

const stdin_fd = 0;
const stdout_fd = 1;
const stderr_fd = 2;
/// The one preopened directory, so the kernel's libc finds a root.
const preopen_fd = 3;

fn errno(value: Errno) u32 {
    return @intFromEnum(value);
}

export fn w2c_wasi__snapshot__preview1_clock_time_get(
    _: ?*anyopaque,
    raw_id: u32,
    _: u64,
    time_address: u32,
) callconv(.c) u32 {
    const id: clock.Id = @enumFromInt(raw_id);
    if (!id.valid()) return errno(.inval);
    const time_ns = machine.clock.read(id);
    if (id != .realtime) machine_module.deliverDue();
    machine.memory.at(u64, time_address).* = time_ns;
    return errno(.success);
}

export fn w2c_wasi__snapshot__preview1_random_get(
    _: ?*anyopaque,
    address: u32,
    length: u32,
) callconv(.c) u32 {
    machine.random.fill(machine.memory.slice(address, length));
    machine.counters.random_bytes += length;
    return errno(.success);
}

const IoVector = struct { address: u32, length: u32 };

fn ioVector(vectors_address: u32, index: u32) IoVector {
    const address = vectors_address + 8 * index;
    return .{
        .address = machine.memory.at(u32, address).*,
        .length = machine.memory.at(u32, address + 4).*,
    };
}

export fn w2c_wasi__snapshot__preview1_fd_write(
    _: ?*anyopaque,
    fd: u32,
    vectors_address: u32,
    vector_count: u32,
    written_address: u32,
) callconv(.c) u32 {
    if (fd != stdout_fd and fd != stderr_fd) return errno(.badf);
    var written: u32 = 0;
    for (0..vector_count) |index| {
        const vector = ioVector(vectors_address, @intCast(index));
        if (vector.length == 0) continue;
        const bytes = machine.memory.slice(vector.address, vector.length);
        if (fd == stdout_fd) {
            writeConsole(bytes);
        } else {
            _ = std.c.write(2, bytes.ptr, bytes.len);
        }
        written += vector.length;
    }
    machine.memory.at(u32, written_address).* = written;
    return errno(.success);
}

fn writeConsole(bytes: []const u8) void {
    const host_ns = host.monotonicNs() - machine.host_start_ns;
    const output = &machine.console_output;
    output.append(machine.gpa, bytes, host_ns, host.threadCpuNs()) catch {
        host.fatal("out of memory", .{});
    };
    if (output.echo) _ = std.c.write(1, bytes.ptr, bytes.len);
}

export fn w2c_wasi__snapshot__preview1_fd_read(
    _: ?*anyopaque,
    fd: u32,
    vectors_address: u32,
    vector_count: u32,
    read_address: u32,
) callconv(.c) u32 {
    if (fd != stdin_fd) return errno(.badf);
    var read: u32 = 0;
    for (0..vector_count) |index| {
        const vector = ioVector(vectors_address, @intCast(index));
        const target = machine.memory.slice(vector.address, vector.length);
        const taken = machine.console_input.take(target);
        read += @intCast(taken);
        if (taken < vector.length) break;
    }
    if (read == 0 and vector_count != 0) return errno(.again);
    machine.memory.at(u32, read_address).* = read;
    return errno(.success);
}

export fn w2c_wasi__snapshot__preview1_fd_close(_: ?*anyopaque, _: u32) callconv(.c) u32 {
    return errno(.badf);
}

export fn w2c_wasi__snapshot__preview1_fd_filestat_get(
    _: ?*anyopaque,
    fd: u32,
    stat_address: u32,
) callconv(.c) u32 {
    if (fd > preopen_fd) return errno(.badf);
    const filetype_directory = 3;
    const filetype_character_device = 2;
    const stat = machine.memory.slice(stat_address, 64);
    @memset(stat, 0);
    stat[16] = if (fd == preopen_fd) filetype_directory else filetype_character_device;
    machine.memory.at(u64, stat_address + 24).* = 1;
    return errno(.success);
}

export fn w2c_wasi__snapshot__preview1_fd_prestat_get(
    _: ?*anyopaque,
    fd: u32,
    prestat_address: u32,
) callconv(.c) u32 {
    if (fd != preopen_fd) return errno(.badf);
    machine.memory.at(u32, prestat_address).* = 0;
    machine.memory.at(u32, prestat_address + 4).* = 1;
    return errno(.success);
}

/// No initrd: this host only restores snapshots, which never open files.
export fn w2c_wasi__snapshot__preview1_path_open(
    _: ?*anyopaque,
    _: u32,
    _: u32,
    _: u32,
    _: u32,
    _: u32,
    _: u64,
    _: u64,
    _: u32,
    _: u32,
) callconv(.c) u32 {
    return errno(.noent);
}

export fn w2c_wasi__snapshot__preview1_args_sizes_get(
    _: ?*anyopaque,
    count_address: u32,
    bytes_address: u32,
) callconv(.c) u32 {
    machine.memory.at(u32, count_address).* = 1;
    machine.memory.at(u32, bytes_address).* = 8;
    return errno(.success);
}

export fn w2c_wasi__snapshot__preview1_args_get(
    _: ?*anyopaque,
    argv_address: u32,
    bytes_address: u32,
) callconv(.c) u32 {
    machine.memory.at(u32, argv_address).* = bytes_address;
    @memcpy(machine.memory.slice(bytes_address, 8), "vmlinux\x00");
    return errno(.success);
}

export fn w2c_wasi__snapshot__preview1_sched_yield(_: ?*anyopaque) callconv(.c) u32 {
    machine.counters.yields += 1;
    return errno(.success);
}

export fn w2c_wasi__snapshot__preview1_proc_exit(_: ?*anyopaque, exit_code: u32) callconv(.c) void {
    tasks.finish(exit_code);
}

const Subscription = struct {
    user_data: u64,
    kind: Kind,
    clock_id: clock.Id = .realtime,
    deadline_ns: u64 = 0,
    fd: u32 = 0,

    const Kind = enum(u8) { clock = 0, fd_read = 1, fd_write = 2, _ };
};

/// A poll looks at no more than this many subscriptions.
const subscription_count_max = 16;
const subscription_bytes = 48;
const event_bytes = 32;

fn readSubscription(address: u32) Subscription {
    const memory = machine.memory;
    var subscription: Subscription = .{
        .user_data = memory.at(u64, address).*,
        .kind = @enumFromInt(memory.slice(address + 8, 1)[0]),
    };
    if (subscription.kind != .clock) {
        subscription.fd = memory.at(u32, address + 16).*;
        return subscription;
    }
    subscription.clock_id = @enumFromInt(memory.at(u32, address + 16).*);
    const timeout_ns = memory.at(u64, address + 24).*;
    const absolute = memory.at(u16, address + 40).* & 1 != 0;
    subscription.deadline_ns = if (absolute)
        timeout_ns
    else
        machine.clock.value(subscription.clock_id) +% timeout_ns;
    return subscription;
}

const Readiness = struct { ready: bool, errno: u16 = 0, bytes: u64 = 0 };

fn readiness(subscription: Subscription) Readiness {
    const badf: u16 = @intCast(errno(.badf));
    if (subscription.kind == .clock) {
        return .{ .ready = machine.clock.value(subscription.clock_id) >= subscription.deadline_ns };
    }
    if (subscription.fd == stdin_fd) {
        if (subscription.kind != .fd_read) return .{ .ready = true, .errno = badf };
        const queued = machine.console_input.queued();
        return .{ .ready = queued != 0, .bytes = queued };
    }
    if (subscription.fd == stdout_fd or subscription.fd == stderr_fd) {
        if (subscription.kind != .fd_write) return .{ .ready = true, .errno = badf };
        return .{ .ready = true };
    }
    return .{ .ready = true, .errno = badf };
}

fn countReady(subscriptions: []const Subscription) u32 {
    var count: u32 = 0;
    for (subscriptions) |subscription| {
        if (readiness(subscription).ready) count += 1;
    }
    return count;
}

fn writeEvents(subscriptions: []const Subscription, events_address: u32, count_address: u32) void {
    var count: u32 = 0;
    for (subscriptions) |subscription| {
        const state = readiness(subscription);
        if (!state.ready) continue;
        const event = events_address + event_bytes * count;
        @memset(machine.memory.slice(event, event_bytes), 0);
        machine.memory.at(u64, event).* = subscription.user_data;
        machine.memory.at(u16, event + 8).* = state.errno;
        machine.memory.slice(event + 10, 1)[0] = @intFromEnum(subscription.kind);
        machine.memory.at(u64, event + 16).* = state.bytes;
        count += 1;
    }
    machine.memory.at(u32, count_address).* = count;
}

/// The earliest clock deadline among the subscriptions, on the monotonic
/// time line.
fn earliestDeadlineNs(subscriptions: []const Subscription) ?u64 {
    var earliest: ?u64 = null;
    for (subscriptions) |subscription| {
        if (subscription.kind != .clock) continue;
        const deadline_ns = if (subscription.clock_id == .realtime)
            subscription.deadline_ns -% clock.realtime_epoch_ns
        else
            subscription.deadline_ns;
        if (earliest == null or deadline_ns < earliest.?) earliest = deadline_ns;
    }
    return earliest;
}

/// Answers at once when something is ready. Otherwise virtual time jumps
/// to the earliest deadline or delivery, which is what makes an idle
/// guest cost nothing; with nothing to wait for the run has stalled.
export fn w2c_wasi__snapshot__preview1_poll_oneoff(
    _: ?*anyopaque,
    subscriptions_address: u32,
    events_address: u32,
    subscription_count: u32,
    count_address: u32,
) callconv(.c) u32 {
    if (subscription_count == 0) return errno(.inval);
    machine.counters.idles += 1;
    var buffer: [subscription_count_max]Subscription = undefined;
    const subscriptions = buffer[0..@min(subscription_count, subscription_count_max)];
    for (subscriptions, 0..) |*subscription, index| {
        const offset = subscription_bytes * @as(u32, @intCast(index));
        subscription.* = readSubscription(subscriptions_address + offset);
    }
    if (countReady(subscriptions) > 0) {
        writeEvents(subscriptions, events_address, count_address);
        return errno(.success);
    }
    const deadline_ns = earliestDeadlineNs(subscriptions);
    const target_ns = earliestOf(deadline_ns, machine_module.nextDeliveryNs()) orelse {
        machine.counters.stalls += 1;
        host.log("stall: nothing to wait for (virtual time {d} ns)", .{machine.clock.now_ns});
        tasks.finish(254);
    };
    machine.clock.advanceTo(target_ns);
    machine_module.deliverDue();
    writeEvents(subscriptions, events_address, count_address);
    return errno(.success);
}

fn earliestOf(a: ?u64, b: ?u64) ?u64 {
    const first = a orelse return b;
    const second = b orelse return first;
    return @min(first, second);
}
