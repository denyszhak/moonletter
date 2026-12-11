// SPDX-License-Identifier: GPL-2.0-or-later
//! The remaining unkernel imports, answered the way a host without these
//! features answers them. Devices this host lacks are in stubs.zig.

const machine = &@import("machine.zig").machine;

const ebusy: i32 = -16;

/// Snapshots are made with unkernel's SDK (snapshot/); this host only restores them.
export fn w2c_unkernel_wasm_snapshot_point(
    _: ?*anyopaque,
    _: u32,
    _: u64,
    _: u64,
    _: u64,
) callconv(.c) u32 {
    return @bitCast(ebusy);
}

/// An empty stack trace.
export fn w2c_unkernel_wasm_dump_stacktrace(
    _: ?*anyopaque,
    buffer_address: u64,
    buffer_bytes: u64,
) callconv(.c) void {
    if (buffer_bytes > 0) machine.memory.slice(buffer_address, 1)[0] = 0;
}

/// No console size: the kernel keeps its defaults.
export fn w2c_unkernel_wasm_driver_console_size(_: ?*anyopaque) callconv(.c) u32 {
    return 0;
}

/// kwemu's wasm JIT asks the host to compile wasm. This host offers no
/// such service; native kwemu has its own JIT (njit) instead.
export fn w2c_unkernel_kw_host_jit_caps(_: ?*anyopaque) callconv(.c) u32 {
    return 0;
}

export fn w2c_unkernel_kw_host_jit_compile(
    _: ?*anyopaque,
    _: u64,
    _: u64,
    _: u32,
    _: u32,
) callconv(.c) u32 {
    return @bitCast(@as(i32, -1));
}

export fn w2c_unkernel_kw_host_jit_free(_: ?*anyopaque, _: u32) callconv(.c) void {}
