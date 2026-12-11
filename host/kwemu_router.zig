// SPDX-License-Identifier: GPL-2.0-or-later
//! Routes the kernel's calls of kwemu (kw_run, kw_set_pgd and the TLB
//! flushes) either to the kwemu inside the translated kernel (`wasm`:
//! compiled to wasm with the kernel, then to C by wasm2c) or to kwemu built
//! natively from its Zig source (`native`, with or without njit).
//!
//! Native kwemu keeps its own struct kw_cpu outside guest memory and only
//! the public head of the kernel's kw_cpu is kept in step. The guest's
//! memory never holds emulator state, so a run with njit must leave the
//! same memory as a run without it.

const std = @import("std");
const assert = std.debug.assert;

const host = @import("host.zig");
const kwcpu = @import("kwcpu.zig");
const kwemu_abi = @import("kwemu_abi.zig");
const wasm_runtime = @import("wasm_runtime.zig");
const Kwemu = @import("options.zig").Kwemu;
const machine = &@import("machine.zig").machine;

const Cpu = kwemu_abi.Cpu;

extern fn w2c_unkernel_kw_run_wasm(instance: *wasm_runtime.Instance, cpu: u64, regs: u64) u32;
extern fn w2c_unkernel_kw_set_pgd_wasm(instance: *wasm_runtime.Instance, pgd: u64) void;
extern fn w2c_unkernel_kw_flush_tlb_all_wasm(instance: *wasm_runtime.Instance) void;
extern fn w2c_unkernel_kw_flush_tlb_range_wasm(
    instance: *wasm_runtime.Instance,
    cpu: u64,
    start: u64,
    end: u64,
) void;

// Native kwemu, kernel/obj-kwemu/kwemu.o, with the C ABI of kw_emu.h.
extern fn kw_cpu_init(cpu: *Cpu) void;
extern fn kw_run(cpu: *Cpu, regs: *anyopaque) u32;
extern fn kw_set_pgd(cpu: *Cpu, pgd: u64) void;
extern fn kw_flush_tlb_all(cpu: *Cpu) void;
extern fn kw_flush_tlb_range(cpu: *Cpu, start: u64, end: u64) void;
extern fn kw_clear_reservation(cpu: *Cpu) void;
extern fn kw_isa_supported() u64;
extern fn kw_set_isa(cpu: *Cpu, isa: u64) u64;
extern fn kw_njit_kwstats(cpu: *Cpu, out: [*]u64, count: usize) usize;
extern fn clock_gettime_nsec_np(clock_id: c_uint) u64;

pub var kwemu: Kwemu = .wasm;
var native_cpu: ?*Cpu = null;

pub const Counters = struct {
    runs: u64 = 0,
    run_ns: u64 = 0,
    set_pgds: u64 = 0,
    flush_alls: u64 = 0,
    flush_ranges: u64 = 0,
};

/// Native calls only; `run_ns` is host time spent in kwemu, which runs the
/// guest's user code.
pub var counters: Counters = .{};

fn guestCpu() *align(1) Cpu {
    return machine.memory.at(Cpu, kwcpu.guest_cpu);
}

/// Created on first use, from the guest kw_cpu's address space at that
/// moment.
fn nativeCpu() *Cpu {
    if (native_cpu) |cpu| return cpu;
    const mapping = std.c.mmap(
        null,
        kwemu_abi.cpu_bytes,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    if (mapping == std.c.MAP_FAILED) host.fatal("cannot map kw_cpu", .{});
    const cpu: *Cpu = @ptrCast(@alignCast(mapping));
    kw_cpu_init(cpu);
    _ = kw_set_isa(cpu, kw_isa_supported());
    const guest = guestCpu();
    // kw_cpu_init cleared the head: point it at the guest's memory and
    // interrupt word, as host addresses.
    cpu.phys_base = machine.memory.hostAddress(guest.phys_base);
    const irq_pending = guest.irq_pending;
    cpu.irq_pending = if (irq_pending != 0) machine.memory.hostAddress(irq_pending) else 0;
    kw_set_pgd(cpu, guest.pgd);
    native_cpu = cpu;
    return cpu;
}

/// kwemu's block-cache and page-walk counters (stats builds only; 0
/// fields written otherwise).
pub fn kwemuStats(out: []u64) usize {
    const cpu = native_cpu orelse return 0;
    return kw_njit_kwstats(cpu, out.ptr, out.len);
}

export fn w2c_unkernel_kw_run(
    instance: *wasm_runtime.Instance,
    cpu_address: u64,
    regs_address: u64,
) callconv(.c) u32 {
    if (kwemu == .wasm) return w2c_unkernel_kw_run_wasm(instance, cpu_address, regs_address);
    if (cpu_address != kwcpu.guest_cpu) {
        host.fatal("kw_run on cpu 0x{x}, expected 0x{x}", .{ cpu_address, kwcpu.guest_cpu });
    }
    const cpu = nativeCpu();
    const guest = guestCpu();
    cpu.budget = guest.budget;
    cpu.icount = guest.icount;
    kw_clear_reservation(cpu);
    const clock_uptime_raw = 8;
    const start_ns = clock_gettime_nsec_np(clock_uptime_raw);
    const event = kw_run(cpu, machine.memory.slice(regs_address, 8).ptr);
    counters.run_ns += clock_gettime_nsec_np(clock_uptime_raw) - start_ns;
    assert(cpu.icount >= guest.icount);
    guest.budget = cpu.budget;
    guest.icount = cpu.icount;
    guest.ev_kind = cpu.ev_kind;
    guest.ev_access = cpu.ev_access;
    guest.ev_addr = cpu.ev_addr;
    guest.ev_insn = cpu.ev_insn;
    counters.runs += 1;
    return event;
}

export fn w2c_unkernel_kw_set_pgd(instance: *wasm_runtime.Instance, pgd: u64) callconv(.c) void {
    if (kwemu == .wasm) return w2c_unkernel_kw_set_pgd_wasm(instance, pgd);
    counters.set_pgds += 1;
    guestCpu().pgd = pgd;
    kw_set_pgd(nativeCpu(), pgd);
}

export fn w2c_unkernel_kw_flush_tlb_all(instance: *wasm_runtime.Instance) callconv(.c) void {
    if (kwemu == .wasm) return w2c_unkernel_kw_flush_tlb_all_wasm(instance);
    counters.flush_alls += 1;
    kw_flush_tlb_all(nativeCpu());
}

export fn w2c_unkernel_kw_flush_tlb_range(
    instance: *wasm_runtime.Instance,
    cpu_address: u64,
    start: u64,
    end: u64,
) callconv(.c) void {
    if (kwemu == .wasm) {
        return w2c_unkernel_kw_flush_tlb_range_wasm(instance, cpu_address, start, end);
    }
    counters.flush_ranges += 1;
    kw_flush_tlb_range(nativeCpu(), start, end);
}
