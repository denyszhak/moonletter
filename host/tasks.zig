// SPDX-License-Identifier: GPL-2.0-or-later
//! Kernel tasks on host coroutines. unkernel's JS host runs each kernel
//! task on its own JSPI stack; here each task gets a native stack, and the
//! kernel's wasm_switch_to import swaps stacks. Only one coroutine runs at
//! a time, so the order of execution is the kernel scheduler's alone.

const std = @import("std");
const assert = std.debug.assert;

const host = @import("host.zig");
const wasm_runtime = @import("wasm_runtime.zig");
const machine = &@import("machine.zig").machine;

const stack_bytes: usize = 2 << 20;
const guard_bytes: usize = 16 * 1024;

/// Callee-saved registers nd_swap keeps on the stack: x19..x30, d8..d15,
/// and padding to keep the stack pointer 16-byte aligned.
const frame_bytes = 176;
const frame_x19_slot = 0;
const frame_x30_slot = 11;

comptime {
    assert(frame_bytes % 16 == 0);
    assert(frame_bytes >= (12 + 8) * 8);
}

pub const Coroutine = struct {
    stack_pointer: usize = 0,
    stack: ?[]align(guard_bytes) u8 = null,
    start: Start = .host,
    /// Arguments of ret_from_fork for a new task.
    prev_task: u64 = 0,
    next_task: u64 = 0,
    /// What wasm_switch_to returns when this coroutine runs again: the
    /// task that switched to it.
    resume_value: u64 = 0,

    pub const Start = enum { host, resume_kernel, fork };
};

pub const Tasks = struct {
    host: Coroutine = .{},
    current: *Coroutine = undefined,
    /// Suspended tasks by the kernel's task_struct address.
    suspended: std.AutoHashMapUnmanaged(u64, *Coroutine) = .empty,
    /// A dead task's coroutine, freed once another coroutine runs.
    dead: ?*Coroutine = null,
    switches: u64 = 0,
    created: u64 = 0,
    freed: u64 = 0,
};

comptime {
    asm (std.fmt.comptimePrint(
            \\.text
            \\.globl _nd_swap
            \\.p2align 2
            \\_nd_swap:
            \\  sub sp, sp, #{0d}
            \\  stp x19, x20, [sp, #0]
            \\  stp x21, x22, [sp, #16]
            \\  stp x23, x24, [sp, #32]
            \\  stp x25, x26, [sp, #48]
            \\  stp x27, x28, [sp, #64]
            \\  stp x29, x30, [sp, #80]
            \\  stp d8, d9, [sp, #96]
            \\  stp d10, d11, [sp, #112]
            \\  stp d12, d13, [sp, #128]
            \\  stp d14, d15, [sp, #144]
            \\  mov x9, sp
            \\  str x9, [x0]
            \\  mov sp, x1
            \\  ldp x19, x20, [sp, #0]
            \\  ldp x21, x22, [sp, #16]
            \\  ldp x23, x24, [sp, #32]
            \\  ldp x25, x26, [sp, #48]
            \\  ldp x27, x28, [sp, #64]
            \\  ldp x29, x30, [sp, #80]
            \\  ldp d8, d9, [sp, #96]
            \\  ldp d10, d11, [sp, #112]
            \\  ldp d12, d13, [sp, #128]
            \\  ldp d14, d15, [sp, #144]
            \\  add sp, sp, #{0d}
            \\  ret
            \\.globl _nd_coroutine_start
            \\.p2align 2
            \\_nd_coroutine_start:
            \\  mov x0, x19
            \\  mov x29, xzr
            \\  bl _nd_coroutine_entry
            \\  brk #1
        , .{frame_bytes}));
}

/// Saves the callee-saved state on the current stack, stores the stack
/// pointer in `from`, and resumes the stack at `to`.
extern fn nd_swap(from: *usize, to: usize) callconv(.c) void;
extern fn nd_coroutine_start() callconv(.c) void;

fn create(start: Coroutine.Start) *Coroutine {
    assert(start != .host);
    const memory = std.c.malloc(@sizeOf(Coroutine)) orelse host.fatal("out of memory", .{});
    const coroutine: *Coroutine = @ptrCast(@alignCast(memory));
    const mapping = std.c.mmap(
        null,
        stack_bytes,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    if (mapping == std.c.MAP_FAILED) host.fatal("cannot map a task stack", .{});
    const stack_base: [*]align(guard_bytes) u8 = @ptrCast(@alignCast(mapping));
    const stack = stack_base[0..stack_bytes];
    if (std.c.mprotect(stack.ptr, guard_bytes, .{}) != 0) {
        host.fatal("cannot guard a task stack", .{});
    }

    // The first swap to this stack pops a zeroed frame whose x19 is the
    // coroutine and whose return address is the start trampoline.
    const stack_pointer = @intFromPtr(stack.ptr) + stack_bytes - frame_bytes;
    const frame: [*]usize = @ptrFromInt(stack_pointer);
    @memset(frame[0 .. frame_bytes / 8], 0);
    frame[frame_x19_slot] = @intFromPtr(coroutine);
    frame[frame_x30_slot] = @intFromPtr(&nd_coroutine_start);
    coroutine.* = .{ .stack_pointer = stack_pointer, .stack = stack, .start = start };
    machine.tasks.created += 1;
    return coroutine;
}

fn destroy(coroutine: *Coroutine) void {
    assert(coroutine != machine.tasks.current);
    assert(coroutine != &machine.tasks.host);
    const stack = coroutine.stack.?;
    _ = std.c.munmap(stack.ptr, stack.len);
    std.c.free(coroutine);
    machine.tasks.freed += 1;
}

fn freeDead() void {
    const dead = machine.tasks.dead orelse return;
    if (dead == machine.tasks.current) return;
    machine.tasks.dead = null;
    destroy(dead);
}

fn switchTo(target: *Coroutine) void {
    assert(target != machine.tasks.current);
    const source = machine.tasks.current;
    machine.tasks.current = target;
    nd_swap(&source.stack_pointer, target.stack_pointer);
    freeDead();
}

export fn nd_coroutine_entry(coroutine: *Coroutine) callconv(.c) noreturn {
    freeDead();
    const instance = &machine.instance;
    switch (coroutine.start) {
        .resume_kernel => {
            wasm_runtime.w2c_unkernel_kw_resume(instance);
            host.fatal("kw_resume returned", .{});
        },
        .fork => {
            const prev_task = coroutine.prev_task;
            wasm_runtime.w2c_unkernel_ret_from_fork(instance, prev_task, coroutine.next_task);
            host.fatal("a task returned from ret_from_fork", .{});
        },
        .host => unreachable,
    }
}

/// Runs the kernel from kw_resume until it exits or stalls.
pub fn run() void {
    machine.tasks.current = &machine.tasks.host;
    switchTo(create(.resume_kernel));
}

/// The kernel is done (proc_exit, or a stall): back to the host for good.
pub fn finish(exit_code: u32) noreturn {
    machine.exit_code = exit_code;
    machine.tasks.current = &machine.tasks.host;
    var abandoned_stack_pointer: usize = 0;
    nd_swap(&abandoned_stack_pointer, machine.tasks.host.stack_pointer);
    unreachable;
}

export fn w2c_unkernel_wasm_switch_to(
    _: ?*anyopaque,
    prev_task: u64,
    next_task: u64,
    next_is_new: u32,
    prev_is_dead: u32,
) callconv(.c) u64 {
    const tasks = &machine.tasks;
    tasks.switches += 1;
    const current = tasks.current;
    if (prev_is_dead != 0) {
        tasks.dead = current;
    } else {
        tasks.suspended.put(machine.gpa, prev_task, current) catch host.fatal("out of memory", .{});
    }
    var target: *Coroutine = undefined;
    if (next_is_new != 0) {
        // A new task may reuse the task_struct of one that died suspended.
        if (tasks.suspended.fetchRemove(next_task)) |stale| destroy(stale.value);
        target = create(.fork);
        target.prev_task = prev_task;
        target.next_task = next_task;
    } else {
        const entry = tasks.suspended.fetchRemove(next_task) orelse {
            host.fatal("switch to unknown task 0x{x}", .{next_task});
        };
        target = entry.value;
        target.resume_value = prev_task;
    }
    switchTo(target);
    return current.resume_value;
}
