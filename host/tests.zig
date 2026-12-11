// SPDX-License-Identifier: GPL-2.0-or-later
//! Unit tests of the host modules that hold no C exports, so they build
//! without the translated kernel.

test {
    _ = @import("clock.zig");
    _ = @import("console.zig");
    _ = @import("disk.zig");
    _ = @import("options.zig");
    _ = @import("random.zig");
    _ = @import("report.zig");
    _ = @import("snapshot.zig");
}
