// SPDX-License-Identifier: GPL-2.0-or-later
//! The part of kwemu's C ABI (include/kw_emu.h) the host reads directly.

const std = @import("std");
const assert = std.debug.assert;

/// The public head of struct kw_cpu, laid out the same in the kernel's
/// wasm64 memory and natively.
pub const Cpu = extern struct {
    phys_base: u64,
    pgd: u64,
    irq_pending: u64,
    budget: u64,
    icount: u64,
    ev_kind: u32,
    ev_access: u32,
    ev_addr: u64,
    ev_insn: u64,
    jit_busy: u32,
    flush_all: u32,
};

/// The size of struct kw_cpu: the public head, then kwemu's private state.
pub const cpu_bytes: usize = 9 << 20;

comptime {
    assert(@sizeOf(Cpu) == 72);
    assert(@sizeOf(Cpu) < cpu_bytes);
}
