// SPDX-License-Identifier: GPL-2.0-or-later
//! The wasm2c runtime the translated kernel links against: its memory and
//! function table, traps, and the kernel functions the host calls. The
//! struct layouts mirror wasm2c's headers (wasm-rt.h and the generated
//! unkernel.h).

const std = @import("std");
const assert = std.debug.assert;

const host = @import("host.zig");
const machine = &@import("machine.zig").machine;

pub const Memory = extern struct {
    data: [*]u8,
    data_end: [*]u8,
    page_size: u32,
    pages: u64,
    max_pages: u64,
    size: u64,
    is64: bool,
};

const FuncRef = extern struct {
    func_type: ?*anyopaque,
    func: ?*anyopaque,
    func_tailcallee: ?*anyopaque,
    module_instance: ?*anyopaque,
};

const FuncTable = extern struct {
    data: ?[*]FuncRef,
    max_size: u32,
    size: u32,
};

/// wasm2c's module instance of unkernel: imported instances, globals and
/// the function table. `reserved` leaves room for fields of newer wasm2c
/// versions; instantiation only writes the fields above it.
pub const Instance = extern struct {
    unkernel_import: ?*anyopaque,
    wasi_import: ?*anyopaque,
    memory: *Memory,
    stack_pointer: u64,
    current: u64,
    linux_banner: u64,
    wasm_host_irqs: u64,
    kw_prof: u64,
    end: u64,
    table: FuncTable,
    reserved: [64]u8 = undefined,
};

pub const page_bytes: u32 = 64 * 1024;

extern fn wasm2c_unkernel_instantiate(
    instance: *Instance,
    env: ?*anyopaque,
    unkernel: ?*anyopaque,
    wasi: ?*anyopaque,
) void;
pub extern fn w2c_unkernel_kw_resume(instance: *Instance) void;
pub extern fn w2c_unkernel_ret_from_fork(instance: *Instance, prev: u64, next: u64) void;
extern fn w2c_unkernel_wasm_host_irqs(instance: *Instance) *u64;
extern fn w2c_unkernel_linux_banner(instance: *Instance) *u64;
extern fn w2c_unkernel_0x5Fend(instance: *Instance) *u64;

pub fn instantiate(instance: *Instance) void {
    instance.* = std.mem.zeroes(Instance);
    wasm2c_unkernel_instantiate(instance, null, null, null);
}

/// Guest addresses of the kernel symbols the host needs.
pub fn hostIrqsAddress(instance: *Instance) u64 {
    return w2c_unkernel_wasm_host_irqs(instance).*;
}

pub fn linuxBannerAddress(instance: *Instance) u64 {
    return w2c_unkernel_linux_banner(instance).*;
}

pub fn endAddress(instance: *Instance) u64 {
    return w2c_unkernel_0x5Fend(instance).*;
}

export fn w2c_env_memory(_: ?*anyopaque) callconv(.c) *Memory {
    return &machine.wasm_memory;
}

export fn wasm_rt_allocate_funcref_table(
    table: *FuncTable,
    elements: u32,
    max_elements: u32,
) callconv(.c) void {
    const data = std.c.calloc(@max(elements, 1), @sizeOf(FuncRef)) orelse {
        host.fatal("out of memory", .{});
    };
    table.* = .{ .data = @ptrCast(@alignCast(data)), .max_size = max_elements, .size = elements };
}

export fn wasm_rt_free_funcref_table(table: *FuncTable) callconv(.c) void {
    std.c.free(table.data);
}

export fn wasm_rt_trap(code: c_int) callconv(.c) noreturn {
    const names = [_][]const u8{
        "none",               "out of bounds", "integer overflow", "divide by zero",
        "invalid conversion", "unreachable",   "call_indirect",    "null ref",
        "uncaught exception", "unaligned",     "exhaustion",
    };
    const index: usize = @intCast(code);
    const name = if (index < names.len) names[index] else "unknown";
    host.fatal("wasm trap: {s} (virtual time {d} ns, {d} clock reads)", .{
        name,
        machine.clock.now_ns,
        machine.clock.reads,
    });
}

comptime {
    assert(@sizeOf(FuncRef) == 32);
    assert(@offsetOf(Instance, "table") == 72);
}
