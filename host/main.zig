// SPDX-License-Identifier: GPL-2.0-or-later
//! ndrun: one deterministic run of unkernel's native kernel from an
//! unkernel snapshot. It types a command at the console at a virtual time, runs
//! until the kernel powers off, and reports the run as JSON on stderr.

const std = @import("std");
const assert = std.debug.assert;

const disk = @import("disk.zig");
const host = @import("host.zig");
const kwemu_router = @import("kwemu_router.zig");
const machine_module = @import("machine.zig");
const options_module = @import("options.zig");
const report = @import("report.zig");
const snapshot_module = @import("snapshot.zig");
const tasks = @import("tasks.zig");
const Options = options_module.Options;
const machine = &machine_module.machine;

extern fn kw_njit_config(enable: u32, threshold: u32) void;
extern fn kw_njit_stats(out: [*]u64, count: usize) usize;
extern fn kw_njit_helper_top(words: [*]u32, counts: [*]u64, count: usize) usize;
extern fn kw_njit_report() void;
extern fn pthread_set_qos_class_self_np(qos_class: c_uint, relative_priority: c_int) c_int;

const file_bytes_max = 1 << 34;
const data_file_bytes_max = 1 << 36;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const arguments = try init.minimal.args.toSlice(arena);
    const options = parseOptions(arguments[1..]);
    kwemu_router.kwemu = options.kwemu;
    kw_njit_config(options.jit.configBits(), options.jit.threshold);
    preferPerformanceCores();

    const start_ns = host.monotonicNs();
    machine.host_start_ns = start_ns;
    const directory = std.Io.Dir.cwd();
    const snapshot_bytes = readFile(init.io, directory, gpa, options.snapshot_path, file_bytes_max);
    const disks: host.Disks = .{
        .distro = readFile(init.io, directory, gpa, options.distro_path, file_bytes_max),
        .payload = readFile(init.io, directory, gpa, options.payload_path, file_bytes_max),
        .data = if (options.data_path) |path| dataDisk(init.io, directory, gpa, path) else null,
    };
    const snapshot = snapshot_module.parse(arena, snapshot_bytes) catch |err| {
        host.fatal("{s}: {s}", .{ options.snapshot_path, @errorName(err) });
    };
    const read_ns = host.monotonicNs();

    host.boot(gpa, &options, snapshot, disks);
    const restored_ns = host.monotonicNs();
    tasks.run();
    const end_ns = host.monotonicNs();

    // Digests first: the reported CPU time has always included hashing.
    const digests = report.digests(machine.console_output.bytes.items, machine.memory.bytes());
    const timings: report.Timings = .{
        .start_ns = start_ns,
        .read_ns = read_ns,
        .restored_ns = restored_ns,
        .end_ns = end_ns,
        .cpu_ns = host.threadCpuNs(),
    };
    try writeReports(gpa, init.io, directory, &options, digests, timings);
    std.c.exit(if (machine.exit_code == 0) 0 else 1);
}

fn parseOptions(arguments: []const []const u8) Options {
    var culprit: []const u8 = "";
    return options_module.parse(arguments, &culprit) catch |err| {
        _ = std.c.write(2, options_module.usage.ptr, options_module.usage.len);
        host.fatal("{s}: {s}", .{ culprit, @errorName(err) });
    };
}

/// Guest user code is the hot loop; keep it off the efficiency cores.
fn preferPerformanceCores() void {
    const qos_class_user_interactive = 0x21;
    _ = pthread_set_qos_class_self_np(qos_class_user_interactive, 0);
}

fn readFile(
    io: std.Io,
    directory: std.Io.Dir,
    gpa: std.mem.Allocator,
    path: []const u8,
    bytes_max: u64,
) []u8 {
    return directory.readFileAlloc(io, path, gpa, .limited(bytes_max)) catch |err| {
        host.fatal("cannot read {s}: {s}", .{ path, @errorName(err) });
    };
}

fn dataDisk(
    io: std.Io,
    directory: std.Io.Dir,
    gpa: std.mem.Allocator,
    path: []const u8,
) *disk.SparseImage {
    const compact = readFile(io, directory, gpa, path, data_file_bytes_max);
    const image = gpa.create(disk.SparseImage) catch host.fatal("out of memory", .{});
    image.* = disk.SparseImage.initCompact(gpa, compact) catch |err| {
        host.fatal("{s}: {s}", .{ path, @errorName(err) });
    };
    return image;
}

fn writeReports(
    gpa: std.mem.Allocator,
    io: std.Io,
    directory: std.Io.Dir,
    options: *const Options,
    digests: report.Digests,
    timings: report.Timings,
) !void {
    var jit_stats: report.JitStats = .{};
    const jit_stats_count = @sizeOf(report.JitStats) / @sizeOf(u64);
    const jit_stats_written = kw_njit_stats(@ptrCast(&jit_stats), jit_stats_count);
    assert(jit_stats_written == jit_stats_count);
    var kwemu_stats: [11]u64 = @splat(0);
    const kwemu_stats_written = kwemu_router.kwemuStats(&kwemu_stats) != 0;
    var helper_counts: [60]report.HelperCount = undefined;
    const helpers = if (options.jit.count_helpers) helperCounts(&helper_counts) else null;

    const summary = try report.summary(gpa, .{
        .options = options,
        .counters = counters(),
        .console = &machine.console_output,
        .digests = digests,
        .timings = timings,
        .jit_stats = jit_stats,
        .kwemu_stats = if (kwemu_stats_written) kwemu_stats else null,
        .helper_counts = helpers,
    });
    _ = std.c.write(2, summary.ptr, summary.len);
    if (options.report_path) |path| {
        const full = try report.full(gpa, summary, &machine.console_output);
        try directory.writeFile(io, .{ .sub_path = path, .data = full });
    }
    if (options.dump_path) |path| {
        try directory.writeFile(io, .{ .sub_path = path, .data = machine.memory.bytes() });
    }
}

/// njit's most called helper words; it also prints hand-backs by op kind.
fn helperCounts(buffer: []report.HelperCount) []const report.HelperCount {
    kw_njit_report();
    var words: [60]u32 = undefined;
    var counts: [60]u64 = undefined;
    assert(buffer.len == words.len);
    const count = kw_njit_helper_top(&words, &counts, words.len);
    for (buffer[0..count], words[0..count], counts[0..count]) |*helper, word, call_count| {
        helper.* = .{ .word = word, .count = call_count };
    }
    return buffer[0..count];
}

fn counters() report.Counters {
    const router = kwemu_router.counters;
    const machine_counters = machine.counters;
    return .{
        .native_runs = router.runs,
        .guest_run_ns = router.run_ns,
        .set_pgds = router.set_pgds,
        .flush_alls = router.flush_alls,
        .flush_ranges = router.flush_ranges,
        .exit_code = machine.exit_code,
        .virtual_ns = machine.clock.elapsedNs(),
        .idle_ns = machine.clock.idle_ns,
        .clock_reads = machine.clock.reads,
        .idle_calls = machine_counters.idles,
        .jumps = machine.clock.jumps,
        .stalls = machine_counters.stalls,
        .random_bytes = machine_counters.random_bytes,
        .yields = machine_counters.yields,
        .disk_writes = machine_counters.disk_writes,
        .disk_flushes = machine_counters.disk_flushes,
        .disk_delayed = machine_counters.disk_delayed,
        .switches = machine.tasks.switches,
        .stacks_created = machine.tasks.created,
        .stacks_freed = machine.tasks.freed,
        .disk_reads = machine_counters.disk_reads,
        .stub_calls = machine_counters.stub_calls,
    };
}
