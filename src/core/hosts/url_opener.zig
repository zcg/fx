//! Native system URL opener behind the host.UrlOpener contract. Opens a URL
//! in the user's default browser via the platform launcher; shared by
//! authentication and user-consented URL flows.

const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("../shared/debug_trace.zig");
const host = @import("host.zig");
const io_mod = @import("../shared/io.zig");
const process_group = @import("../shared/process_group.zig");
const testing_close_hold = @import("../shared/testing_close_hold.zig");

const Allocator = std.mem.Allocator;

pub const native_opener = host.UrlOpener{
    .open_fn = openUrlForHost,
    // `start` is a cmd.exe builtin that launches the URL handler in a new
    // child process, so Windows starts a child here too, as the other two
    // launchers do.
    .starts_child = true,
};

fn openUrlForHost(_: ?*anyopaque, alloc: Allocator, url: []const u8) host.UrlOpenError!bool {
    return openUrl(alloc, url);
}

fn openUrl(alloc: Allocator, url: []const u8) Allocator.Error!bool {
    return launchUrl(alloc, url, builtin.target.os.tag, .{}) == .opened;
}

const LaunchResult = struct {
    term: std.process.Child.Term,
};

const LaunchFn = *const fn (*anyopaque, Allocator, []const []const u8) anyerror!LaunchResult;

const Launcher = struct {
    ctx: *anyopaque = undefined,
    launch: LaunchFn = launchActual,
};

const LaunchOutcome = enum {
    opened,
    failed,
    unsupported,
};

fn launchActual(_: *anyopaque, arena: Allocator, argv: []const []const u8) anyerror!LaunchResult {
    const result = try process_group.runChild(arena, io_mod.getIo(), .{ .argv = argv });
    defer arena.free(result.stdout);
    defer arena.free(result.stderr);
    return .{ .term = result.term };
}

fn launchUrl(
    alloc: Allocator,
    url: []const u8,
    os_tag: std.Target.Os.Tag,
    launcher: Launcher,
) LaunchOutcome {
    // Windows has no launcher executable: `start` is a cmd.exe builtin. Its
    // first quoted argument is the window title, so an empty title keeps the
    // URL from being read as one, and the URL itself is still split by cmd on
    // `&`, `^`, and `|`, so those are escaped before it is handed over.
    const windows_url = escapeForCmdStart(alloc, url) catch return .failed;
    defer alloc.free(windows_url);
    var windows_argv = [_][]const u8{ "cmd.exe", "/c", "start", "", windows_url };

    var macos_argv = [_][]const u8{ "open", url };
    var linux_argv = [_][]const u8{ "xdg-open", url };
    const argv: []const []const u8 = switch (os_tag) {
        .macos => &macos_argv,
        .linux => &linux_argv,
        .windows => &windows_argv,
        else => return .unsupported,
    };

    const result = launcher.launch(launcher.ctx, alloc, argv) catch |err| {
        debug_trace.logf("core", "url opener launcher failed err={s}", .{@errorName(err)});
        return .failed;
    };
    switch (result.term) {
        .exited => |code| if (code == 0) return .opened,
        else => {},
    }

    logUnsuccessfulTerm(result.term);
    return .failed;
}

/// Escapes a URL for the `cmd.exe /c start` argv.
///
/// cmd reads `&`, `^`, `|`, `<`, and `>` as operators even inside an argument,
/// so a URL carrying a query string (`?a=1&b=2`) would be cut at the `&` and
/// the rest run as a second command. Each one is prefixed with `^`, which is
/// cmd's own escape. cmd also expands `%VAR%` pairs in an argument before
/// `start` sees it: an OAuth state with two percent escapes (`%XX%YY`) would
/// otherwise be read as an environment variable named `XX` and expanded away.
/// Each `%` is escaped as `^%` so percent-encoded URLs reach the handler whole.
fn escapeForCmdStart(alloc: Allocator, url: []const u8) Allocator.Error![]u8 {
    var escaped: std.ArrayList(u8) = .empty;
    errdefer escaped.deinit(alloc);
    for (url) |byte| {
        switch (byte) {
            '&', '^', '|', '<', '>', '(', ')', '"', '%' => try escaped.append(alloc, '^'),
            else => {},
        }
        try escaped.append(alloc, byte);
    }
    return escaped.toOwnedSlice(alloc);
}

fn logUnsuccessfulTerm(term: std.process.Child.Term) void {
    switch (term) {
        .exited => |code| debug_trace.logf("core", "url opener unsuccessful term=exited exit_code={d}", .{code}),
        .signal => |sig| debug_trace.logf("core", "url opener unsuccessful term=signal signal={d}", .{@backingInt(sig)}),
        .stopped => |sig| debug_trace.logf("core", "url opener unsuccessful term=stopped signal={d}", .{@backingInt(sig)}),
        .unknown => |code| debug_trace.logf("core", "url opener unsuccessful term=unknown status={d}", .{code}),
    }
}

const MockLauncher = struct {
    argv_joined: std.ArrayList(u8) = .empty,
    result: anyerror!LaunchResult = .{ .term = .{ .exited = 0 } },

    fn launch(raw: *anyopaque, alloc: Allocator, argv: []const []const u8) anyerror!LaunchResult {
        const self: *MockLauncher = @ptrCast(@alignCast(raw));
        for (argv, 0..) |arg, i| {
            if (i > 0) try self.argv_joined.append(alloc, ' ');
            try self.argv_joined.appendSlice(alloc, arg);
        }
        return self.result;
    }

    fn launcher(self: *MockLauncher) Launcher {
        return .{ .ctx = self, .launch = launch };
    }

    fn deinit(self: *MockLauncher, alloc: Allocator) void {
        self.argv_joined.deinit(alloc);
    }
};

test "url opener selects the platform launcher argv" {
    const alloc = std.testing.allocator;

    var macos = MockLauncher{};
    defer macos.deinit(alloc);
    try std.testing.expectEqual(LaunchOutcome.opened, launchUrl(alloc, "http://localhost:3000", .macos, macos.launcher()));
    try std.testing.expectEqualStrings("open http://localhost:3000", macos.argv_joined.items);

    var linux = MockLauncher{};
    defer linux.deinit(alloc);
    try std.testing.expectEqual(LaunchOutcome.opened, launchUrl(alloc, "http://localhost:3000", .linux, linux.launcher()));
    try std.testing.expectEqualStrings("xdg-open http://localhost:3000", linux.argv_joined.items);

    var windows = MockLauncher{};
    defer windows.deinit(alloc);
    try std.testing.expectEqual(LaunchOutcome.opened, launchUrl(alloc, "http://localhost:3000", .windows, windows.launcher()));
    try std.testing.expectEqualStrings("cmd.exe /c start  http://localhost:3000", windows.argv_joined.items);
}

test "the Windows launcher escapes cmd operators in the URL" {
    const alloc = std.testing.allocator;
    var mock = MockLauncher{};
    defer mock.deinit(alloc);
    try std.testing.expectEqual(
        LaunchOutcome.opened,
        launchUrl(alloc, "http://localhost:3000/cb?a=1&b=2", .windows, mock.launcher()),
    );
    // The `&` is escaped, so cmd cannot read the rest as a second command.
    try std.testing.expectEqualStrings(
        "cmd.exe /c start  http://localhost:3000/cb?a=1^&b=2",
        mock.argv_joined.items,
    );
}

test "the Windows launcher escapes percent signs in OAuth state URLs" {
    const alloc = std.testing.allocator;
    var mock = MockLauncher{};
    defer mock.deinit(alloc);
    try std.testing.expectEqual(
        LaunchOutcome.opened,
        launchUrl(alloc, "http://localhost/cb?state=%3A%2F%2F", .windows, mock.launcher()),
    );
    // Each `%` is escaped so cmd cannot expand `%XX%YY` as a variable name.
    try std.testing.expectEqualStrings(
        "cmd.exe /c start  http://localhost/cb?state=^%3A^%2F^%2F",
        mock.argv_joined.items,
    );
}

test "url opener reports unsupported platforms without launching" {
    const alloc = std.testing.allocator;
    var mock = MockLauncher{};
    defer mock.deinit(alloc);
    try std.testing.expectEqual(LaunchOutcome.unsupported, launchUrl(alloc, "http://x", .wasi, mock.launcher()));
    try std.testing.expectEqualStrings("", mock.argv_joined.items);
}

test "url opener treats nonzero exit, bad terms, and launch errors as failed" {
    const alloc = std.testing.allocator;

    var nonzero = MockLauncher{ .result = .{ .term = .{ .exited = 3 } } };
    defer nonzero.deinit(alloc);
    try std.testing.expectEqual(LaunchOutcome.failed, launchUrl(alloc, "http://x", .macos, nonzero.launcher()));

    var signaled = MockLauncher{ .result = .{ .term = .{ .signal = @fromBackingInt(@intCast(2)) } } };
    defer signaled.deinit(alloc);
    try std.testing.expectEqual(LaunchOutcome.failed, launchUrl(alloc, "http://x", .macos, signaled.launcher()));

    var erroring = MockLauncher{ .result = error.SpawnFailed };
    defer erroring.deinit(alloc);
    try std.testing.expectEqual(LaunchOutcome.failed, launchUrl(alloc, "http://x", .linux, erroring.launcher()));
}

test "the browser launch holds at the process door once a close saved" {
    const Launch = struct {
        fn run() void {
            var unused: u8 = 0;
            // Only whether the start held counts.
            _ = launchActual(&unused, std.testing.allocator, &.{ "/bin/sh", "-c", "exit 0" }) catch return;
        }
    };
    try std.testing.expect(try testing_close_hold.heldAfterSave(Launch.run, .{}));
}
