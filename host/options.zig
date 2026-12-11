// SPDX-License-Identifier: GPL-2.0-or-later
//! ndrun's command line: the seeds, the clock
//! step, the command typed at a virtual time, and the disk latencies.

const std = @import("std");
const assert = std.debug.assert;

const LatencyRange = @import("disk.zig").LatencyRange;

/// Which kwemu runs the guest's user code: the one translated with the
/// kernel, or kwemu built natively (where njit lives).
pub const Kwemu = enum { wasm, native };

pub const usage =
    \\usage: ndrun --snap SNAPSHOT --distro IMAGE --disk PAYLOAD [options]
    \\  --cmd COMMAND          typed at the console (default: true)
    \\  --at-ms MS             virtual time of the command (default: 200)
    \\  --seed N               random_get seed (default: 1)
    \\  --sched-seed N         disk latency seed (default: --seed)
    \\  --step-us US           virtual time per clock read (default: 5)
    \\  --data IMAGE           writable data disk (compact image)
    \\  --write-us US[-US]     write latency range (default: 0)
    \\  --flush-us US[-US]     flush latency range (default: 0)
    \\  --kwemu wasm|native    which kwemu runs user code (default: wasm)
    \\  --jit                  njit on (needs --kwemu native)
    \\  --jit-threshold N      passes before a block compiles (default: 32)
    \\  --jit-off LIST         turn off fp, chain and/or fill (comma-separated)
    \\  --jit-count            count helper calls (diagnostics)
    \\  --out FILE             full report with console lines
    \\  --dump FILE            guest memory at exit
    \\  --quiet                no console echo
    \\
;

pub const JitFeatures = struct {
    fp: bool = false,
    chain: bool = false,
    fill: bool = false,
};

pub const Jit = struct {
    enabled: bool = false,
    count_helpers: bool = false,
    threshold: u32 = 32,
    disabled: JitFeatures = .{},

    /// The ablation bits kw_njit_config takes and the report shows.
    pub fn disabledBits(self: Jit) u32 {
        var bits: u32 = 0;
        if (self.disabled.fp) bits |= 1 << 2;
        if (self.disabled.chain) bits |= 1 << 3;
        if (self.disabled.fill) bits |= 1 << 4;
        return bits;
    }

    pub fn configBits(self: Jit) u32 {
        const enabled: u32 = @intFromBool(self.enabled);
        const count_helpers: u32 = @intFromBool(self.count_helpers);
        return enabled | (count_helpers << 1) | self.disabledBits();
    }
};

pub const Options = struct {
    snapshot_path: []const u8,
    distro_path: []const u8,
    payload_path: []const u8,
    data_path: ?[]const u8 = null,
    write_latency: LatencyRange = .{},
    flush_latency: LatencyRange = .{},
    seed: u64 = 1,
    schedule_seed: ?u64 = null,
    step_us: f64 = 5,
    command: []const u8 = "true",
    command_at_ms: u64 = 200,
    report_path: ?[]const u8 = null,
    dump_path: ?[]const u8 = null,
    quiet: bool = false,
    kwemu: Kwemu = .wasm,
    jit: Jit = .{},

    pub fn stepNs(self: Options) u64 {
        return @intFromFloat(@round(self.step_us * 1000));
    }

    /// The disk latency stream is seeded from the schedule seed, salted
    /// with "disklat" so it never repeats the guest's random stream.
    pub fn diskLatencySeed(self: Options) u64 {
        return (self.schedule_seed orelse self.seed) ^ 0x6469736b6c6174;
    }
};

pub const Error = error{
    UnknownArgument,
    MissingValue,
    InvalidValue,
    MissingArgument,
    JitNeedsNativeKwemu,
};

/// Parses the arguments after the program name. On an error, `culprit`
/// names the argument at fault.
pub fn parse(arguments: []const []const u8, culprit: *[]const u8) Error!Options {
    var snapshot_path: ?[]const u8 = null;
    var distro_path: ?[]const u8 = null;
    var payload_path: ?[]const u8 = null;
    var options: Options = .{ .snapshot_path = "", .distro_path = "", .payload_path = "" };
    var index: usize = 0;
    while (index < arguments.len) : (index += 1) {
        const name = arguments[index];
        culprit.* = name;
        if (flag(name)) |switch_flag| {
            applySwitch(&options, switch_flag);
            continue;
        }
        index += 1;
        if (index == arguments.len) return error.MissingValue;
        const value = arguments[index];
        if (std.mem.eql(u8, name, "--snap")) {
            snapshot_path = value;
        } else if (std.mem.eql(u8, name, "--distro")) {
            distro_path = value;
        } else if (std.mem.eql(u8, name, "--disk")) {
            payload_path = value;
        } else {
            applyValue(&options, name, value) catch |err| {
                if (err != error.UnknownArgument) culprit.* = value;
                return err;
            };
        }
    }
    culprit.* = if (snapshot_path == null)
        "--snap"
    else if (distro_path == null)
        "--distro"
    else
        "--disk";
    options.snapshot_path = snapshot_path orelse return error.MissingArgument;
    options.distro_path = distro_path orelse return error.MissingArgument;
    options.payload_path = payload_path orelse return error.MissingArgument;
    culprit.* = "--jit";
    if (options.jit.enabled and options.kwemu != .native) return error.JitNeedsNativeKwemu;
    return options;
}

const Switch = enum { jit, jit_count, quiet };

fn flag(name: []const u8) ?Switch {
    if (std.mem.eql(u8, name, "--jit")) return .jit;
    if (std.mem.eql(u8, name, "--jit-count")) return .jit_count;
    if (std.mem.eql(u8, name, "--quiet")) return .quiet;
    return null;
}

fn applySwitch(options: *Options, switch_flag: Switch) void {
    switch (switch_flag) {
        .jit => options.jit.enabled = true,
        .jit_count => options.jit.count_helpers = true,
        .quiet => options.quiet = true,
    }
}

fn applyValue(options: *Options, name: []const u8, value: []const u8) Error!void {
    if (std.mem.eql(u8, name, "--cmd")) {
        options.command = value;
    } else if (std.mem.eql(u8, name, "--at-ms")) {
        options.command_at_ms = try integer(u64, value);
    } else if (std.mem.eql(u8, name, "--seed")) {
        options.seed = try integer(u64, value);
    } else if (std.mem.eql(u8, name, "--sched-seed")) {
        options.schedule_seed = try integer(u64, value);
    } else if (std.mem.eql(u8, name, "--step-us")) {
        options.step_us = std.fmt.parseFloat(f64, value) catch return error.InvalidValue;
        if (!(options.step_us > 0)) return error.InvalidValue;
    } else if (std.mem.eql(u8, name, "--data")) {
        options.data_path = value;
    } else if (std.mem.eql(u8, name, "--write-us")) {
        options.write_latency = try latencyRange(value);
    } else if (std.mem.eql(u8, name, "--flush-us")) {
        options.flush_latency = try latencyRange(value);
    } else if (std.mem.eql(u8, name, "--kwemu")) {
        options.kwemu = std.meta.stringToEnum(Kwemu, value) orelse return error.InvalidValue;
    } else if (std.mem.eql(u8, name, "--jit-threshold")) {
        options.jit.threshold = try integer(u32, value);
    } else if (std.mem.eql(u8, name, "--jit-off")) {
        try disableJitFeatures(&options.jit.disabled, value);
    } else if (std.mem.eql(u8, name, "--out")) {
        options.report_path = value;
    } else if (std.mem.eql(u8, name, "--dump")) {
        options.dump_path = value;
    } else {
        return error.UnknownArgument;
    }
}

fn integer(comptime T: type, value: []const u8) Error!T {
    return std.fmt.parseInt(T, value, 10) catch error.InvalidValue;
}

fn disableJitFeatures(disabled: *JitFeatures, list: []const u8) Error!void {
    var names = std.mem.splitScalar(u8, list, ',');
    while (names.next()) |name| {
        if (std.mem.eql(u8, name, "fp")) {
            disabled.fp = true;
        } else if (std.mem.eql(u8, name, "chain")) {
            disabled.chain = true;
        } else if (std.mem.eql(u8, name, "fill")) {
            disabled.fill = true;
        } else {
            return error.InvalidValue;
        }
    }
}

/// The latency syntax: "100" or "50.5-200", in microseconds, rounded
/// to nanoseconds.
pub fn latencyRange(text: []const u8) Error!LatencyRange {
    var bounds = std.mem.splitScalar(u8, text, '-');
    const min_us = std.fmt.parseFloat(f64, bounds.first()) catch return error.InvalidValue;
    const max_us = if (bounds.next()) |bound|
        std.fmt.parseFloat(f64, bound) catch return error.InvalidValue
    else
        min_us;
    if (bounds.next() != null) return error.InvalidValue;
    if (!(min_us >= 0) or !(max_us >= min_us)) return error.InvalidValue;
    return .{
        .min_ns = @intFromFloat(@round(min_us * 1000)),
        .max_ns = @intFromFloat(@round(max_us * 1000)),
    };
}

const testing = std.testing;

fn parseForTest(arguments: []const []const u8) Error!Options {
    var culprit: []const u8 = "";
    return parse(arguments, &culprit);
}

test "the required files and the defaults" {
    const options = try parseForTest(&.{ "--snap", "s", "--distro", "d", "--disk", "p" });
    try testing.expectEqualStrings("s", options.snapshot_path);
    try testing.expectEqual(@as(u64, 1), options.seed);
    try testing.expectEqual(@as(u64, 5000), options.stepNs());
    try testing.expectEqual(@as(u64, 200), options.command_at_ms);
    try testing.expectEqual(@as(u64, 1 ^ 0x6469736b6c6174), options.diskLatencySeed());
    try testing.expectEqual(Kwemu.wasm, options.kwemu);
}

test "values, switches and the jit configuration bits" {
    const options = try parseForTest(&.{
        "--snap",     "s",        "--distro",  "d",          "--disk",       "p",
        "--kwemu",    "native",   "--jit",     "--quiet",    "--sched-seed", "40961",
        "--write-us", "50.5-200", "--jit-off", "chain,fill", "--step-us",    "2.5",
    });
    try testing.expect(options.quiet);
    try testing.expectEqual(@as(?u64, 40961), options.schedule_seed);
    try testing.expectEqual(@as(u64, 50_500), options.write_latency.min_ns);
    try testing.expectEqual(@as(u64, 200_000), options.write_latency.max_ns);
    try testing.expectEqual(@as(u64, 2500), options.stepNs());
    try testing.expectEqual(@as(u32, 8 | 16), options.jit.disabledBits());
    try testing.expectEqual(@as(u32, 1 | 8 | 16), options.jit.configBits());
}

test "bad command lines name the argument at fault" {
    var culprit: []const u8 = "";
    try testing.expectError(error.MissingArgument, parse(&.{ "--snap", "s" }, &culprit));
    try testing.expectEqualStrings("--distro", culprit);
    try testing.expectError(error.MissingValue, parse(&.{"--seed"}, &culprit));
    try testing.expectError(error.InvalidValue, parse(&.{ "--seed", "x" }, &culprit));
    try testing.expectEqualStrings("x", culprit);
    try testing.expectError(error.UnknownArgument, parse(&.{ "--colour", "red" }, &culprit));
    const jit_only = [_][]const u8{ "--snap", "s", "--distro", "d", "--disk", "p", "--jit" };
    try testing.expectError(error.JitNeedsNativeKwemu, parse(&jit_only, &culprit));
}

test "latency ranges" {
    const hundred_us: LatencyRange = .{ .min_ns = 100_000, .max_ns = 100_000 };
    try testing.expectEqual(hundred_us, try latencyRange("100"));
    try testing.expectEqual(LatencyRange{}, try latencyRange("0"));
    try testing.expectError(error.InvalidValue, latencyRange("200-100"));
    try testing.expectError(error.InvalidValue, latencyRange("1-2-3"));
}
