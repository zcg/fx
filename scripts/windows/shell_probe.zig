//! Confirms which shells are installed and which one is the default.
//!
//! The default is not one of the three explicit requests: with no preference
//! detection picks Git Bash, then PowerShell 7, then cmd. A configured shell
//! (`FX_SHELL` or the profile's `shell` key) overrides that order, so both the
//! configured preference and the resolved default are reported here.

const std = @import("std");
const windows_shell = @import("windows_shell");

fn report(alloc: std.mem.Allocator, label: []const u8, preference: ?[]const u8) !void {
    if (try windows_shell.detectPreferred(alloc, preference)) |found| {
        var shell = found;
        defer shell.deinit(alloc);
        std.debug.print("{s}: {s} (kind={s})\n", .{ label, shell.path, @tagName(shell.kind) });
    } else {
        std.debug.print("{s}: not found\n", .{label});
    }
}

/// The shell preference fx reads for a run: `FX_SHELL` first, then the profile
/// `shell` key, matching the precedence in shell_resolver.zig. Returns null
/// when neither is set, which is when detection chooses the default.
fn configuredPreference(alloc: std.mem.Allocator, io: std.Io) ?[]u8 {
    if (std.c.getenv("FX_SHELL")) |value_z| {
        const value = std.mem.span(value_z);
        const trimmed = std.mem.trim(u8, value, " \t\r\n");
        if (trimmed.len > 0) return alloc.dupe(u8, trimmed) catch null;
    }
    const home_z = std.c.getenv("USERPROFILE") orelse std.c.getenv("HOME") orelse return null;
    const path = std.Io.Dir.path.join(alloc, &.{ std.mem.span(home_z), ".fx", "settings.json" }) catch return null;
    defer alloc.free(path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1024 * 1024)) catch return null;
    defer alloc.free(bytes);
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const value = parsed.value.object.get("shell") orelse return null;
    if (value != .string or value.string.len == 0) return null;
    return alloc.dupe(u8, value.string) catch null;
}

pub fn main() !void {
    const alloc = std.heap.page_allocator;
    var threaded = std.Io.Threaded.init(alloc, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const preference = configuredPreference(alloc, io);
    defer if (preference) |value| alloc.free(value);
    if (preference) |value| {
        std.debug.print("configured preference: {s}\n", .{value});
    } else {
        std.debug.print("configured preference: (none)\n", .{});
    }

    // The shell a command actually runs in: configured preference when it is
    // installed, otherwise the detected default.
    try report(alloc, "default", preference);

    // Availability of each shell when explicitly requested, independent of the
    // configured preference (which is why these use fixed labels).
    try report(alloc, "requested bash", "bash");
    try report(alloc, "requested pwsh", "pwsh");
    try report(alloc, "requested cmd", "cmd");
}
