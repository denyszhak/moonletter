// SPDX-License-Identifier: GPL-2.0-or-later
//! The state of the one kernel this process runs. The translated kernel
//! calls the host through C functions without a context argument, so the
//! state is a single global; everything that changes guest-visible state
//! goes through here or the modules it names.

const std = @import("std");
const assert = std.debug.assert;

const clock = @import("clock.zig");
const console = @import("console.zig");
const disk = @import("disk.zig");
const host = @import("host.zig");
const tasks = @import("tasks.zig");
const wasm_runtime = @import("wasm_runtime.zig");
const GuestMemory = @import("guest_memory.zig").GuestMemory;
const SplitMix64 = @import("random.zig").SplitMix64;

pub const disk_count_max = 4;

pub const Machine = struct {
    gpa: std.mem.Allocator = undefined,
    memory: GuestMemory = .{},
    wasm_memory: wasm_runtime.Memory = undefined,
    instance: wasm_runtime.Instance = undefined,
    irq_address: u64 = 0,

    clock: clock.VirtualClock = .{},
    random: SplitMix64 = .{ .state = 1 },
    command: ?Command = null,
    console_output: console.Output = .{},
    console_input: console.Input = .{},

    disks: [disk_count_max]?disk.Disk = @splat(null),
    disk_latency: DiskLatency = .{},
    pending: disk.PendingQueue = .{},
    completions: disk.CompletionQueue = .{},

    tasks: tasks.Tasks = .{},
    counters: Counters = .{},
    exit_code: u32 = 0,
    host_start_ns: u64 = 0,
};

/// The command typed at the console once virtual time reaches `at_ns`.
pub const Command = struct { at_ns: u64, text: []const u8 };

pub const LatencyRange = disk.LatencyRange;

pub const DiskLatency = struct {
    write: LatencyRange = .{},
    flush: LatencyRange = .{},
    random: SplitMix64 = .{ .state = 0 },

    pub fn draw(self: *DiskLatency, range: LatencyRange) u64 {
        return self.random.between(range.min_ns, range.max_ns);
    }
};

pub const Counters = struct {
    idles: u64 = 0,
    stalls: u64 = 0,
    random_bytes: u64 = 0,
    yields: u64 = 0,
    disk_reads: u64 = 0,
    disk_read_bytes: u64 = 0,
    disk_writes: u64 = 0,
    disk_flushes: u64 = 0,
    disk_delayed: u64 = 0,
    stub_calls: u64 = 0,
};

/// Interrupt lines of the kernel's host-interrupt word.
pub const irq_console: u32 = 1 << 1;
pub const irq_block: u32 = 1 << 3;

pub var machine: Machine = .{};

pub fn raiseIrq(bits: u32) void {
    assert(bits != 0);
    machine.memory.at(u32, machine.irq_address).* |= bits;
}

/// Delivers what is due at the current virtual time: disk completions in
/// due order, then the command typed at the console. Called only from
/// host calls, so interrupts arrive at points the guest's own execution
/// fixes.
pub fn deliverDue() void {
    const now_ns = machine.clock.now_ns;
    while (machine.pending.popDue(now_ns)) |pending| {
        const status_offset = 28;
        machine.memory.at(u32, pending.request + status_offset).* = 0;
        machine.completions.push(machine.gpa, pending.request) catch outOfMemory();
        raiseIrq(irq_block);
    }
    if (machine.command) |command| {
        if (command.at_ns <= now_ns) {
            machine.console_input.push(machine.gpa, command.text) catch outOfMemory();
            machine.command = null;
            raiseIrq(irq_console);
        }
    }
}

/// The earliest virtual time at which something will be delivered.
pub fn nextDeliveryNs() ?u64 {
    var next: ?u64 = machine.pending.nextDueNs();
    if (machine.command) |command| {
        if (next == null or command.at_ns < next.?) next = command.at_ns;
    }
    return next;
}

fn outOfMemory() noreturn {
    host.fatal("out of memory", .{});
}
