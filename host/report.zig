// SPDX-License-Identifier: GPL-2.0-or-later
//! The run report: one JSON object with the run's counters, the digests
//! that prove two runs identical, and the benchmark workloads timed from
//! the console. The benchmark summarizers read these keys, so their names
//! and formats are fixed.

const std = @import("std");
const assert = std.debug.assert;

const console = @import("console.zig");
const kwcpu = @import("kwcpu.zig");
const kwemu_abi = @import("kwemu_abi.zig");
const Options = @import("options.zig").Options;

const Sha256 = std.crypto.hash.sha2.Sha256;

/// njit's counters, in the order kw_njit_stats writes them.
pub const JitStats = extern struct {
    compiles: u64 = 0,
    fails: u64 = 0,
    truncated: u64 = 0,
    flushes: u64 = 0,
    entries: u64 = 0,
    handbacks: u64 = 0,
    code_bytes: u64 = 0,
    native_ops: u64 = 0,
    helper_ops: u64 = 0,
    guest_insns: u64 = 0,
    fills: u64 = 0,
};

pub const HelperCount = struct { word: u32, count: u64 };

pub const Timings = struct {
    start_ns: u64,
    read_ns: u64,
    restored_ns: u64,
    end_ns: u64,
    cpu_ns: u64,
};

/// The counters of a run, named as the report names them.
pub const Counters = struct {
    native_runs: u64,
    guest_run_ns: u64,
    set_pgds: u64,
    flush_alls: u64,
    flush_ranges: u64,
    exit_code: u32,
    virtual_ns: u64,
    idle_ns: u64,
    clock_reads: u64,
    idle_calls: u64,
    jumps: u64,
    stalls: u64,
    random_bytes: u64,
    yields: u64,
    disk_writes: u64,
    disk_flushes: u64,
    disk_delayed: u64,
    switches: u64,
    stacks_created: u64,
    stacks_freed: u64,
    disk_reads: u64,
    stub_calls: u64,
};

pub const Inputs = struct {
    options: *const Options,
    counters: Counters,
    console: *const console.Output,
    digests: Digests,
    timings: Timings,
    jit_stats: JitStats,
    kwemu_stats: ?[11]u64,
    helper_counts: ?[]const HelperCount,
};

pub const Workload = struct {
    name: []const u8,
    host_ms: f64,
    cpu_ms: f64,
    guest_ms: []const u8,
};

/// The benchmark prints "> name" before a workload and "name <ms> ms"
/// after it. A workload's host time is the time between the two lines.
pub fn parseWorkloads(gpa: std.mem.Allocator, output: *const console.Output) ![]Workload {
    var started: std.StringHashMapUnmanaged(console.Line) = .empty;
    defer started.deinit(gpa);
    var workloads: std.ArrayListUnmanaged(Workload) = .empty;
    errdefer workloads.deinit(gpa);
    for (output.lines.items) |line| {
        const text = std.mem.trimEnd(u8, output.text(line), "\r");
        if (std.mem.startsWith(u8, text, "> ") and text.len > 2) {
            if (std.mem.indexOfScalar(u8, text[2..], ' ') == null) {
                try started.put(gpa, text[2..], line);
                continue;
            }
        }
        const finished = parseFinished(text) orelse continue;
        const start = (started.fetchRemove(finished.name) orelse continue).value;
        try workloads.append(gpa, .{
            .name = finished.name,
            .host_ms = milliseconds(line.host_ns - start.host_ns),
            .cpu_ms = milliseconds(line.cpu_ns - start.cpu_ns),
            .guest_ms = finished.guest_ms,
        });
    }
    return workloads.toOwnedSlice(gpa);
}

const Finished = struct { name: []const u8, guest_ms: []const u8 };

fn parseFinished(text: []const u8) ?Finished {
    if (!std.mem.endsWith(u8, text, " ms")) return null;
    const body = text[0 .. text.len - " ms".len];
    const space = std.mem.lastIndexOfAny(u8, body, " \t") orelse return null;
    const name = std.mem.trimEnd(u8, body[0..space], " \t");
    const guest_ms = body[space + 1 ..];
    if (name.len == 0 or std.mem.indexOfAny(u8, name, " \t") != null) return null;
    _ = std.fmt.parseFloat(f64, guest_ms) catch return null;
    return .{ .name = name, .guest_ms = guest_ms };
}

fn firstLineTimeMs(output: *const console.Output, prefix: []const u8) ?f64 {
    for (output.lines.items) |line| {
        const text = std.mem.trimEnd(u8, output.text(line), "\r");
        if (std.mem.startsWith(u8, text, prefix)) return milliseconds(line.host_ns);
    }
    return null;
}

fn milliseconds(nanoseconds: u64) f64 {
    return @as(f64, @floatFromInt(nanoseconds)) / 1e6;
}

fn seconds(nanoseconds: u64) f64 {
    return @as(f64, @floatFromInt(nanoseconds)) / 1e9;
}

/// SHA-256 of the SHA-256s of each 64 MiB piece, so a run's memory can be
/// compared without hashing gigabytes in one stream.
pub fn memoryDigest(memory: []const u8) [Sha256.digest_length]u8 {
    const piece_bytes = 64 << 20;
    var all = Sha256.init(.{});
    var offset: usize = 0;
    while (offset < memory.len) : (offset += piece_bytes) {
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(memory[offset..@min(memory.len, offset + piece_bytes)], &digest, .{});
        all.update(&digest);
    }
    var digest: [Sha256.digest_length]u8 = undefined;
    all.final(&digest);
    return digest;
}

/// SHA-256 of memory without the private part of the kernel's kw_cpu,
/// which only the kwemu inside the translated kernel writes. It compares
/// runs across kwemu builds.
pub fn memoryDigestWithoutKwemu(memory: []const u8) [Sha256.digest_length]u8 {
    const private_start: usize = @intCast(kwcpu.guest_cpu + @sizeOf(kwemu_abi.Cpu));
    const private_end: usize = @intCast(kwcpu.guest_cpu + kwemu_abi.cpu_bytes);
    assert(private_end <= memory.len);
    var hash = Sha256.init(.{});
    hash.update(memory[0..private_start]);
    hash.update(memory[private_end..]);
    var digest: [Sha256.digest_length]u8 = undefined;
    hash.final(&digest);
    return digest;
}

fn hex(digest: [Sha256.digest_length]u8) [2 * Sha256.digest_length]u8 {
    return std.fmt.bytesToHex(digest, .lower);
}

/// Builds a JSON object field by field. Every value is followed by a comma,
/// which `close` turns into the object's closing brace.
const Json = struct {
    gpa: std.mem.Allocator,
    bytes: std.ArrayListUnmanaged(u8) = .empty,

    fn field(
        self: *Json,
        comptime key: []const u8,
        comptime format: []const u8,
        value: anytype,
    ) !void {
        try self.bytes.print(self.gpa, "\"" ++ key ++ "\":" ++ format ++ ",", .{value});
    }

    fn open(self: *Json, key: []const u8) !void {
        try self.bytes.print(self.gpa, "\"{s}\":{{", .{key});
    }

    fn close(self: *Json) !void {
        const items = self.bytes.items;
        assert(items.len > 0);
        if (items[items.len - 1] == ',') {
            items[items.len - 1] = '}';
        } else {
            assert(items[items.len - 1] == '{');
            try self.bytes.append(self.gpa, '}');
        }
        try self.bytes.append(self.gpa, ',');
    }

    /// Closes the outermost object and ends the line.
    fn finish(self: *Json) ![]u8 {
        try self.close();
        assert(self.bytes.items[0] == '{');
        self.bytes.items[self.bytes.items.len - 1] = '\n';
        return self.bytes.toOwnedSlice(self.gpa);
    }
};

/// The summary line ndrun prints to stderr.
pub fn summary(gpa: std.mem.Allocator, inputs: Inputs) ![]u8 {
    var json: Json = .{ .gpa = gpa };
    errdefer json.bytes.deinit(gpa);
    try json.bytes.append(gpa, '{');
    try writeRun(&json, inputs);
    try writeDigests(&json, inputs.digests);
    try writeTimes(&json, inputs.timings);
    try writeJit(&json, inputs);
    try writeWorkloads(&json, inputs.console);
    return json.finish();
}

fn writeRun(json: *Json, inputs: Inputs) !void {
    const options = inputs.options;
    const counters = inputs.counters;
    const timings = inputs.timings;
    try json.field("env", "\"{s}\"", "ndrun");
    try json.field("kwemu", "\"{s}\"", @tagName(options.kwemu));
    try json.field("nativeRuns", "{d}", counters.native_runs);
    try json.field("guestRunMs", "{d:.1}", milliseconds(counters.guest_run_ns));
    try json.field("setPgd", "{d}", counters.set_pgds);
    try json.field("flushAll", "{d}", counters.flush_alls);
    try json.field("flushRange", "{d}", counters.flush_ranges);
    try json.field("seed", "{d}", options.seed);
    try json.field("stepUs", "{d}", options.step_us);
    try json.field("exitCode", "{d}", counters.exit_code);
    try json.field("wallS", "{d:.2}", milliseconds(timings.end_ns - timings.restored_ns) / 1000);
    try json.field("virtualS", "{d:.3}", seconds(counters.virtual_ns));
    try json.field("idleSkippedS", "{d:.3}", seconds(counters.idle_ns));
    try json.field("clockReads", "{d}", counters.clock_reads);
    try json.field("idleCalls", "{d}", counters.idle_calls);
    try json.field("jumps", "{d}", counters.jumps);
    try json.field("stalls", "{d}", counters.stalls);
    try json.field("randBytes", "{d}", counters.random_bytes);
    try json.field("yields", "{d}", counters.yields);
    try json.field("schedSeed", "{d}", options.schedule_seed orelse options.seed);
    try json.field("diskWrites", "{d}", counters.disk_writes);
    try json.field("diskFlushes", "{d}", counters.disk_flushes);
    try json.field("diskDelayed", "{d}", counters.disk_delayed);
    try json.field("switches", "{d}", counters.switches);
    try json.field("stacksMade", "{d}", counters.stacks_created);
    try json.field("stacksFreed", "{d}", counters.stacks_freed);
    try json.field("diskReads", "{d}", counters.disk_reads);
    try json.field("stubCalls", "{d}", counters.stub_calls);
}

pub const Digests = struct {
    console_bytes: usize,
    console: [2 * Sha256.digest_length]u8,
    memory: [2 * Sha256.digest_length]u8,
    memory_without_kwemu: [2 * Sha256.digest_length]u8,
};

/// The digests that show two runs identical, as hex.
pub fn digests(console_bytes: []const u8, memory: []const u8) Digests {
    var console_digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(console_bytes, &console_digest, .{});
    return .{
        .console_bytes = console_bytes.len,
        .console = hex(console_digest),
        .memory = hex(memoryDigest(memory)),
        .memory_without_kwemu = hex(memoryDigestWithoutKwemu(memory)),
    };
}

fn writeDigests(json: *Json, run: Digests) !void {
    try json.field("consoleBytes", "{d}", run.console_bytes);
    try json.field("consoleSha256", "\"{s}\"", &run.console);
    try json.field("memoryDigest", "\"{s}\"", &run.memory);
    try json.field("memoryDigestNoKw", "\"{s}\"", &run.memory_without_kwemu);
}

fn writeTimes(json: *Json, timings: Timings) !void {
    try json.field("cpuTotalMs", "{d:.1}", milliseconds(timings.cpu_ns));
    try json.field("hostTotalMs", "{d:.1}", milliseconds(timings.end_ns - timings.start_ns));
    try json.field("readMs", "{d:.1}", milliseconds(timings.read_ns - timings.start_ns));
    try json.field("restoreMs", "{d:.1}", milliseconds(timings.restored_ns - timings.read_ns));
}

fn writeJit(json: *Json, inputs: Inputs) !void {
    const jit = inputs.options.jit;
    const stats = inputs.jit_stats;
    try json.open("jit");
    try json.field("on", "{}", jit.enabled);
    try json.field("off", "{d}", jit.disabledBits());
    try json.field("threshold", "{d}", jit.threshold);
    try json.field("compiles", "{d}", stats.compiles);
    try json.field("fails", "{d}", stats.fails);
    try json.field("truncated", "{d}", stats.truncated);
    try json.field("flushes", "{d}", stats.flushes);
    try json.field("codeBytes", "{d}", stats.code_bytes);
    try json.field("nativeOps", "{d}", stats.native_ops);
    try json.field("helperOps", "{d}", stats.helper_ops);
    try json.field("guestInsns", "{d}", stats.guest_insns);
    try json.field("entries", "{d}", stats.entries);
    try json.field("handbacks", "{d}", stats.handbacks);
    try json.field("fills", "{d}", stats.fills);
    try json.close();
    if (inputs.kwemu_stats) |kwemu_stats| try writeKwemuStats(json, kwemu_stats);
    if (inputs.helper_counts) |helpers| try writeHelperCounts(json, helpers);
}

/// kwemu's own counters (kw_njit_kwstats), in the order it writes them.
fn writeKwemuStats(json: *Json, kwemu_stats: [11]u64) !void {
    const keys = .{
        "lookupsSlow", "revalidated", "decoded", "resets", "blocks",     "blockInsns",
        "singleSteps", "walksR",      "walksW",  "walksX", "genericOps",
    };
    comptime assert(keys.len == kwemu_stats.len);
    try json.open("kwStats");
    inline for (keys, kwemu_stats) |key, value| try json.field(key, "{d}", value);
    try json.close();
}

fn writeHelperCounts(json: *Json, helpers: []const HelperCount) !void {
    try json.bytes.appendSlice(json.gpa, "\"helperTop\":[");
    for (helpers, 0..) |helper, index| {
        const separator = if (index == 0) "" else ",";
        try json.bytes.print(json.gpa, "{s}[{d},{d}]", .{ separator, helper.word, helper.count });
    }
    try json.bytes.appendSlice(json.gpa, "],");
}

fn writeWorkloads(json: *Json, output: *const console.Output) !void {
    if (firstLineTimeMs(output, "ND-INIT")) |time_ms| try json.field("initMs", "{d:.1}", time_ms);
    if (firstLineTimeMs(output, "ND-DONE")) |time_ms| try json.field("doneMs", "{d:.1}", time_ms);
    const workloads = try parseWorkloads(json.gpa, output);
    defer json.gpa.free(workloads);
    try json.open("workloads");
    for (workloads) |workload| {
        try json.open(workload.name);
        try json.field("hostMs", "{d:.1}", workload.host_ms);
        try json.field("cpuMs", "{d:.1}", workload.cpu_ms);
        try json.field("guestMs", "{s}", workload.guest_ms);
        try json.close();
    }
    try json.close();
}

/// The --out file: the summary with every console line and its host time.
pub fn full(
    gpa: std.mem.Allocator,
    summary_json: []const u8,
    output: *const console.Output,
) ![]u8 {
    assert(std.mem.endsWith(u8, summary_json, "}\n"));
    var json: std.ArrayListUnmanaged(u8) = .empty;
    errdefer json.deinit(gpa);
    try json.appendSlice(gpa, summary_json[0 .. summary_json.len - 2]);
    try json.appendSlice(gpa, ",\"lines\":[");
    for (output.lines.items, 0..) |line, index| {
        const separator = if (index == 0) "" else ",";
        const time_ms = milliseconds(line.host_ns);
        try json.print(gpa, "{s}{{\"t\":{d:.3},\"s\":", .{ separator, time_ms });
        try appendJsonString(gpa, &json, output.text(line));
        try json.appendSlice(gpa, "}");
    }
    try json.appendSlice(gpa, "]}\n");
    return json.toOwnedSlice(gpa);
}

fn appendJsonString(
    gpa: std.mem.Allocator,
    json: *std.ArrayListUnmanaged(u8),
    text: []const u8,
) !void {
    try json.append(gpa, '"');
    for (text) |byte| {
        switch (byte) {
            '"' => try json.appendSlice(gpa, "\\\""),
            '\\' => try json.appendSlice(gpa, "\\\\"),
            0...0x1f, 0x7f => try json.print(gpa, "\\u{x:0>4}", .{byte}),
            else => try json.append(gpa, byte),
        }
    }
    try json.append(gpa, '"');
}

const testing = std.testing;

test "workloads are timed between their start and end lines" {
    const gpa = testing.allocator;
    var output: console.Output = .{ .echo = false };
    defer output.bytes.deinit(gpa);
    defer output.lines.deinit(gpa);
    try output.append(gpa, "> sha256\r\n", 1_000_000, 10_000_000);
    try output.append(gpa, "noise line\n> two words\n", 2_000_000, 20_000_000);
    try output.append(gpa, "sha256 12.5 ms\nunknown 3 ms\nsha256 x ms\n", 4_000_000, 50_000_000);
    const workloads = try parseWorkloads(gpa, &output);
    defer gpa.free(workloads);
    try testing.expectEqual(@as(usize, 1), workloads.len);
    try testing.expectEqualStrings("sha256", workloads[0].name);
    try testing.expectEqual(@as(f64, 3), workloads[0].host_ms);
    try testing.expectEqual(@as(f64, 40), workloads[0].cpu_ms);
    try testing.expectEqualStrings("12.5", workloads[0].guest_ms);
}

test "console lines are escaped as JSON strings" {
    const gpa = testing.allocator;
    var json: std.ArrayListUnmanaged(u8) = .empty;
    defer json.deinit(gpa);
    try appendJsonString(gpa, &json, "a\"b\\c\x01\x7f");
    try testing.expectEqualStrings("\"a\\\"b\\\\c\\u0001\\u007f\"", json.items);
}

test "the memory digest hashes 64 MiB pieces" {
    const memory = [_]u8{ 1, 2, 3 };
    var piece: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(&memory, &piece, .{});
    var expected: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(&piece, &expected, .{});
    try testing.expectEqualSlices(u8, &expected, &memoryDigest(&memory));
}
