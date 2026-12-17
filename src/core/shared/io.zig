const std = @import("std");
const builtin = @import("builtin");
const testing_fifo = @import("testing_fifo.zig");
const posix_symbols = @import("posix_symbols.zig");
const darwin_process_spawn = @import("darwin_process_spawn.zig");
const net_connect = @import("net_connect.zig");
const os_errors = @import("os_errors.zig");
const input_loop_guard = @import("input_loop_guard.zig");
const profile_paths = @import("profile_paths.zig");

pub const RawEnviron = [*:null]const ?[*:0]const u8;

// Process globals are installed before threads start and remain read-only.
var real_io: ?std.Io = null;

// The fallback is built once, by the first thread that needs it, because
// building it installs process storage: the Darwin process adapter,
// `net_connect.wrap`, and `os_errors.wrap` each write one vtable there before
// returning it, so a second builder would race with the first. The other
// threads read the finished value after `fallback_phase` turns `ready`.
var fallback_io: std.Io = undefined;

const FallbackPhase = enum(u8) { empty, building, ready };
var fallback_phase: std.atomic.Value(FallbackPhase) = .init(.empty);

var global_environ: ?*const std.process.Environ.Map = null;
var global_environ_block: ?std.process.Environ.Block = null;
var global_raw_environ: ?RawEnviron = null;
// Set when another program owns the process environment and may change it,
// as Node.js does for the N-API addon: the environment is read from libc at
// each use and no pointer to it is kept.
var global_libc_environ: bool = false;

/// The `async_limit` of every process Io: the native binary's and the Node
/// addon's. std's default, one less than the CPU count, lets only that many
/// `io.async` calls run on workers, and runs each one past it inline on its
/// caller. `HostName.connect` starts one `io.async` for each address, so with
/// a low limit it tries a host's addresses one at a time and waits on an
/// unreachable address instead of returning the reachable one; on 2 CPUs it
/// does so with nothing else running. fx's own `io.concurrent` tasks count
/// against the same limit.
pub const process_async_limit: std.Io.Limit = .unlimited;

pub fn setIo(zio: std.Io) void {
    real_io = processIo(zio);
}

/// `zio` with fx's process spawn on Darwin and fx's TCP connect, with the
/// errno kept for `/trace` when a network read, write, receive, send, or DNS
/// lookup returns `error.Unexpected`, and with each task and group wait
/// reported to the input loop guard.
fn processIo(zio: std.Io) std.Io {
    return input_loop_guard.wrap(os_errors.wrap(net_connect.wrap(process_io_for(builtin.target.os.tag, zio))));
}

/// Tests only: `getIo` returns `zio`, as given, until `restoreIoForTest`
/// puts the returned value back. Unlike `setIo`, it skips the Darwin
/// process selection, so `zio` must come from `getIo` to keep it.
pub fn replaceIoForTest(zio: std.Io) ?std.Io {
    comptime std.debug.assert(builtin.is_test);
    const previous = real_io;
    real_io = zio;
    return previous;
}

pub fn restoreIoForTest(previous: ?std.Io) void {
    comptime std.debug.assert(builtin.is_test);
    real_io = previous;
}

/// Tests only: forgets the fallback Io, so the next `getIo` call builds it
/// again. A test starts several threads on that first call with it.
fn forgetFallbackIoForTest() void {
    comptime std.debug.assert(builtin.is_test);
    fallback_phase.store(.empty, .monotonic);
}

fn process_io_for(comptime os_tag: std.Target.Os.Tag, zio: std.Io) std.Io {
    return if (os_tag == .macos) darwin_process_spawn.wrap(zio) else zio;
}

// Thousands of call sites reach `getIo`, so it stays out of line: an inlined
// copy at each one costs more code than the call. The fallback is reached only
// before main installs the process Io and in tests.
pub noinline fn getIo() std.Io {
    if (real_io) |zio| return zio;
    return fallbackIo();
}

noinline fn fallbackIo() std.Io {
    while (true) {
        switch (fallback_phase.load(.acquire)) {
            .ready => return fallback_io,
            // Building installs one vtable and keeps no lock, so a waiter spins
            // for a few stores. It cannot wait on `std.Io.Mutex` here: the
            // fallback Io is that mutex's own `Io` parameter.
            .building => std.atomic.spinLoopHint(),
            .empty => {
                if (fallback_phase.cmpxchgStrong(.empty, .building, .acquire, .acquire) != null) continue;
                const io = buildFallbackIo();
                fallback_io = io;
                fallback_phase.store(.ready, .release);
                return io;
            },
        }
    }
}

fn buildFallbackIo() std.Io {
    if (comptime builtin.is_test) return processIo(std.testing.io);
    return processIo(std.Io.Threaded.global_single_threaded.io());
}

/// Opens an absolute directory path without following any path component.
/// The caller owns the returned directory handle.
pub fn openDirAbsoluteNoFollow(path: []const u8, options: std.Io.Dir.OpenOptions) !std.Io.Dir {
    if (!std.Io.Dir.path.isAbsolute(path)) return error.InvalidPath;
    var components = std.Io.Dir.path.componentIterator(path);
    const root = components.root() orelse return error.InvalidPath;
    var component = components.next() orelse {
        var root_options = options;
        root_options.follow_symlinks = false;
        return openRootNoFollow(root, root_options);
    };

    var dir = try openRootNoFollow(root, .{ .follow_symlinks = false });
    errdefer dir.close(getIo());
    while (components.next()) |next_component| {
        if (std.mem.eql(u8, component.name, ".") or std.mem.eql(u8, component.name, "..")) {
            return error.InvalidPath;
        }
        const next_dir = try openDirStep(dir, component.name, .{ .follow_symlinks = false });
        dir.close(getIo());
        dir = next_dir;
        component = next_component;
    }
    if (std.mem.eql(u8, component.name, ".") or std.mem.eql(u8, component.name, "..")) {
        return error.InvalidPath;
    }
    var final_options = options;
    final_options.follow_symlinks = false;
    const result = try openDirStep(dir, component.name, final_options);
    dir.close(getIo());
    return result;
}

/// Opens an absolute path that must not lead out of itself.
///
/// On Windows a drive root can be a mounted volume, so the same reparse-point
/// reasoning as `openDirStep` applies before any component is walked.
fn openRootNoFollow(root: []const u8, options: std.Io.Dir.OpenOptions) !std.Io.Dir {
    if (comptime builtin.target.os.tag == .windows) {
        // `OPEN_REPARSE_POINT` makes a later stat of the handle fail with
        // `STATUS_REPARSE_POINT_NOT_RESOLVED`, so the flag is not used here.
        return std.Io.Dir.openDirAbsolute(getIo(), root, .{ .follow_symlinks = true });
    }
    return std.Io.Dir.openDirAbsolute(getIo(), root, options);
}

/// Opens one directory component without leaving the tree the caller named.
///
/// A Windows file system attaches reparse points to directories for ordinary
/// reasons: a package manager's link farm, a user's own junction, and a
/// redirected profile folder are all one. Opening those with
/// `OPEN_REPARSE_POINT` succeeds, but statting the resulting handle then fails
/// with `STATUS_REPARSE_POINT_NOT_RESOLVED` (`0xc0000280`), which surfaces as
/// `error.Unexpected`. Zig's `follow_symlinks = false` sets exactly that flag.
///
/// So a component is opened with following allowed and the result is checked
/// instead: the resolved path must stay inside the directory the component was
/// found in. A link that leaves is refused, and a junction that stays is opened
/// normally, which is the behaviour the callers want.
fn openDirStep(dir: std.Io.Dir, name: []const u8, options: std.Io.Dir.OpenOptions) !std.Io.Dir {
    if (comptime builtin.target.os.tag == .windows) {
        if (!options.follow_symlinks) return openReparsePointInside(dir, name);
        return dir.openDir(getIo(), name, options);
    }
    return dir.openDir(getIo(), name, options);
}

/// Opens a directory that may be a reparse point, and confirms it did not leave
/// the directory it was found in.
///
/// The check composes the child's path from the parent's resolved path rather
/// than asking the kernel for the opened handle's path: `GetFinalPathNameByHandle`
/// refuses a handle opened with `OPEN_REPARSE_POINT`, which is the very case this
/// exists for. Comparing the composed path catches a link that redirects outside,
/// and lets a junction that stays inside through.
fn openReparsePointInside(dir: std.Io.Dir, name: []const u8) !std.Io.Dir {
    if (comptime builtin.target.os.tag != .windows) return error.UnsupportedReparsePointType;

    const parent_path = dirRealpathAlloc(std.heap.page_allocator, dir, ".") catch
        return error.UnsupportedReparsePointType;
    defer std.heap.page_allocator.free(parent_path);

    // Open with following allowed, then verify the result still lies beneath the
    // parent. The resolved child path comes from the platform's own resolver.
    const opened = dir.openDir(getIo(), name, .{ .follow_symlinks = true }) catch
        return error.UnsupportedReparsePointType;
    errdefer opened.close(getIo());

    const opened_path = dirRealpathAlloc(std.heap.page_allocator, opened, ".") catch
        return error.UnsupportedReparsePointType;
    defer std.heap.page_allocator.free(opened_path);
    if (!pathIsInside(parent_path, opened_path)) return error.UnsupportedReparsePointType;
    return opened;
}

/// Whether two paths name the same location.
///
/// Outside Windows this is a byte-for-byte comparison. Windows compares paths
/// without regard to letter case and accepts either separator, so
/// `C:\Users\Ann\repo`, `c:\users\ann\repo` and `c:/users/ann/repo` all name one
/// location. Callers that already hold resolved paths use this so two spellings
/// of the same directory do not become a false mismatch, for example git's
/// `--absolute-git-dir` against the case `GetFinalPathNameByHandleW` preserved.
pub fn pathEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    if (comptime builtin.target.os.tag == .windows) {
        for (a, b) |x, y| {
            if (isPathSeparator(x) and isPathSeparator(y)) continue;
            if (std.ascii.toLower(x) != std.ascii.toLower(y)) return false;
        }
        return true;
    }
    return std.mem.eql(u8, a, b);
}

/// Whether `child` lies beneath `parent`, comparing whole path components.
///
/// Windows compares paths without regard to letter case, so a comparison that
/// respected it would reject `C:\Users\Ann` against `c:\users\ann`, the same
/// directory written two ways. A separator counts as a boundary on either
/// platform, because a path can arrive with either one.
fn pathIsInside(parent: []const u8, child: []const u8) bool {
    if (child.len < parent.len) return false;
    if (!pathEql(parent, child[0..parent.len])) return false;
    if (child.len == parent.len) return true;
    // A parent that already ends at a separator ("C:\\") has no boundary byte
    // of its own to check; everything after it is beneath it.
    if (parent.len == 0 or isPathSeparator(parent[parent.len - 1])) return true;
    return isPathSeparator(child[parent.len]);
}

fn isPathSeparator(byte: u8) bool {
    return byte == std.Io.Dir.path.sep or byte == '/' or byte == '\\';
}

test "pathEql matches a git dir spelled with different case and separators on Windows, byte exact elsewhere" {
    if (comptime builtin.target.os.tag == .windows) {
        // git's --absolute-git-dir and GetFinalPathNameByHandleW can spell the
        // same repository with different drive and directory case; that must
        // not be reported as a repository mismatch.
        try std.testing.expect(pathEql("C:\\Users\\Ann\\repo\\.git", "c:\\users\\ann\\REPO\\.git"));
        try std.testing.expect(pathEql("C:\\Users\\Ann\\repo\\.git", "c:/users/ann/repo/.git"));
        try std.testing.expect(!pathEql("C:\\Users\\Ann\\repo\\.git", "C:\\Users\\Bob\\repo\\.git"));
        try std.testing.expect(!pathEql("C:\\Users\\Ann\\repo\\.git", "C:\\Users\\Ann\\repo"));
    } else {
        try std.testing.expect(pathEql("/Users/Ann/repo/.git", "/Users/Ann/repo/.git"));
        try std.testing.expect(!pathEql("/Users/Ann/repo/.git", "/Users/ann/repo/.git"));
        try std.testing.expect(!pathEql("/Users/Ann/repo/.git", "/Users/Ann/repo"));
    }
}

test "Darwin process I/O replaces only processSpawn with stable storage" {
    const original = std.testing.io;
    const selected = process_io_for(.macos, original);
    const selected_again = process_io_for(.macos, original);

    try std.testing.expect(selected.userdata == original.userdata);
    try std.testing.expect(selected.vtable == selected_again.vtable);
    inline for (@typeInfo(std.Io.VTable).@"struct".field_names) |field_name| {
        if (comptime std.mem.eql(u8, field_name, "processSpawn")) {
            try std.testing.expect(@field(selected.vtable, field_name) != @field(original.vtable, field_name));
        } else {
            try std.testing.expectEqual(@field(original.vtable, field_name), @field(selected.vtable, field_name));
        }
    }
}

test "getIo applies Darwin process selection to the test fallback" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;

    const previous = real_io;
    real_io = null;
    defer real_io = previous;

    const selected = getIo();
    try std.testing.expect(selected.userdata == std.testing.io.userdata);
    try std.testing.expect(selected.vtable.processSpawn != std.testing.io.vtable.processSpawn);
}

test "getIo Darwin test fallback runs a child through the selected backend" {
    if (builtin.target.os.tag != .macos) return error.SkipZigTest;

    const previous = real_io;
    real_io = null;
    defer real_io = previous;

    const alloc = std.testing.allocator;
    const io = getIo();
    const result = try std.process.run(alloc, io, .{
        .argv = &.{ "/usr/bin/printf", "get-io-spawn-ok" },
    });
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);

    switch (result.term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        else => return error.UnexpectedTermination,
    }
    try std.testing.expectEqualStrings("get-io-spawn-ok", result.stdout);
    try std.testing.expectEqualStrings("", result.stderr);
}

test "every thread on the first fallback getIo call gets the same complete vtable" {
    const Caller = struct {
        const thread_count = 4;

        const Result = struct {
            io: std.Io,
            vtable: std.Io.VTable,
        };

        fn run(start: *std.atomic.Value(bool), results: *[thread_count]Result, index: usize) void {
            while (!start.load(.acquire)) std.atomic.spinLoopHint();
            const io = getIo();
            // The copy is taken on the calling thread, so a caller that read a
            // half-written vtable records it here.
            results[index] = .{ .io = io, .vtable = io.vtable.* };
        }
    };

    const previous = real_io;
    real_io = null;
    defer real_io = previous;
    forgetFallbackIoForTest();

    var results: [Caller.thread_count]Caller.Result = undefined;
    var threads: [Caller.thread_count]std.Thread = undefined;
    var start = std.atomic.Value(bool).init(false);
    // Every thread joins once when this block ends, so a failing assertion
    // below cannot join one twice.
    {
        var spawned: usize = 0;
        defer {
            // A failed spawn must not leave the threads already started waiting.
            start.store(true, .release);
            for (threads[0..spawned]) |*thread| thread.join();
        }
        for (&threads, 0..) |*thread, index| {
            thread.* = try std.Thread.spawn(.{}, Caller.run, .{ &start, &results, index });
            spawned += 1;
        }
        start.store(true, .release);
    }

    const expected = getIo();
    for (results) |result| {
        try std.testing.expectEqual(std.testing.io.userdata, result.io.userdata);
        try std.testing.expectEqual(expected.vtable, result.io.vtable);
        try std.testing.expectEqualDeep(expected.vtable.*, result.vtable);
    }
}

test "process I/O connects TCP through net_connect, checks network errors, reports task waits, and keeps every other entry" {
    @setEvalBranchQuota(10_000);
    const original = std.testing.io;
    const selected = processIo(original);
    const spawn_selected = process_io_for(builtin.target.os.tag, original);

    try std.testing.expect(selected.userdata == original.userdata);
    try std.testing.expect(selected.vtable == processIo(original).vtable);
    const replaced = builtin.target.os.tag == .macos or builtin.target.os.tag == .linux;
    inline for (@typeInfo(std.Io.VTable).@"struct".field_names) |field_name| {
        if (comptime std.mem.eql(u8, field_name, "netConnectIp") or
            std.mem.eql(u8, field_name, "operate") or
            std.mem.eql(u8, field_name, "netLookup"))
        {
            try std.testing.expectEqual(replaced, @field(selected.vtable, field_name) != @field(original.vtable, field_name));
        } else if (comptime std.mem.eql(u8, field_name, "await") or
            std.mem.eql(u8, field_name, "cancel") or
            std.mem.eql(u8, field_name, "groupAwait") or
            std.mem.eql(u8, field_name, "groupCancel"))
        {
            try std.testing.expect(@field(selected.vtable, field_name) != @field(original.vtable, field_name));
        } else {
            try std.testing.expectEqual(@field(spawn_selected.vtable, field_name), @field(selected.vtable, field_name));
        }
    }
}

test "process I/O keeps the errno behind a network read that std reports as Unexpected" {
    if (builtin.target.os.tag != .macos and builtin.target.os.tag != .linux) return error.SkipZigTest;
    const io = processIo(std.testing.io);
    os_errors.reset(io);
    defer os_errors.reset(io);

    // recvmsg on a pipe fails with ENOTSOCK, which std's socket read has no
    // name for, so it returns error.Unexpected.
    var fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(std.c.pipe(&fds)));
    defer for (fds) |fd| {
        _ = std.c.close(fd);
    };
    const stream: std.Io.net.Stream = .{ .socket = .{ .handle = fds[0], .address = .{ .ip4 = .loopback(0) } } };
    var buffer: [16]u8 = undefined;
    var data = [_][]u8{&buffer};
    // Zig 0.17's `Stream.read` does not compile, so this reads through
    // `readWithControl`, which issues the same `net_read`.
    try std.testing.expectError(error.Unexpected, stream.readWithControl(io, &data, &.{}));

    var notes: [os_errors.capacity]os_errors.Note = undefined;
    try std.testing.expectEqual(@as(usize, 1), os_errors.snapshot(io, &notes));
    try std.testing.expectEqual(os_errors.Call.read, notes[0].call);
    if (std.options.unexpected_error_tracing) {
        // Debug builds cannot check the errno. Before std returns, it prints
        // the code and a stack trace, which can change errno, so
        // `errnoAfterUnexpected` gives 0 here on purpose. CI's unit tests
        // build ReleaseSafe on Linux and macOS, where this checks NOTSOCK.
        try std.testing.expectEqual(@as(u16, 0), notes[0].errno);
    } else {
        try std.testing.expectEqualStrings("NOTSOCK", notes[0].errnoName().?);
    }
}

test "non-Darwin process I/O keeps the original vtable" {
    const original = std.testing.io;
    const selected = process_io_for(.linux, original);

    try std.testing.expect(selected.userdata == original.userdata);
    try std.testing.expect(selected.vtable == original.vtable);
}

test "openDirAbsoluteNoFollow rejects unsafe path components" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(getIo(), "real/child");
    try writeTempFile(tmp.dir, "plain-file", "not a directory");
    tmp.dir.symLink(std.testing.io, "real", "linked", .{ .is_directory = true }) catch |err| {
        if (err == error.AccessDenied or err == error.FileSystem) return error.SkipZigTest;
        return err;
    };

    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const linked_child = try std.Io.Dir.path.join(alloc, &.{ root, "linked/child" });
    defer alloc.free(linked_child);
    const missing = try std.Io.Dir.path.join(alloc, &.{ root, "missing" });
    defer alloc.free(missing);
    const wrong_kind = try std.Io.Dir.path.join(alloc, &.{ root, "plain-file" });
    defer alloc.free(wrong_kind);

    if (openDirAbsoluteNoFollow(linked_child, .{})) |dir| {
        dir.close(getIo());
        return error.TestExpectedError;
    } else |err| switch (err) {
        error.NotDir, error.SymLinkLoop => {},
        else => return err,
    }
    try std.testing.expectError(error.FileNotFound, openDirAbsoluteNoFollow(missing, .{}));
    try std.testing.expectError(error.NotDir, openDirAbsoluteNoFollow(wrong_kind, .{}));
}

test "openExistingRegularFileWithPolicy returns NotDir when parent or ancestor is a regular file" {
    const alloc = std.testing.allocator;
    const io = getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    try tmp.dir.createDirPath(io, "dir");
    try tmp.dir.writeFile(io, .{ .sub_path = "dir/plain", .data = "ok" });
    try tmp.dir.writeFile(io, .{ .sub_path = "blocker", .data = "x" });

    const missing_path = try std.Io.Dir.path.join(alloc, &.{ root, "missing", "child" });
    defer alloc.free(missing_path);
    try std.testing.expectError(error.FileNotFound, openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), missing_path, .no_follow));
    try std.testing.expectError(error.FileNotFound, openExistingRegularFile(std.Io.Dir.cwd(), missing_path, .read_only));
    try std.testing.expectEqual(std.meta.Tag(FileRead).missing, std.meta.activeTag(readRegularFile(alloc, missing_path, 64)));

    const present_path = try std.Io.Dir.path.join(alloc, &.{ root, "dir", "plain" });
    defer alloc.free(present_path);
    {
        var file = try openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), present_path, .no_follow);
        defer file.close(io);
        const bytes = try readFileToEnd(alloc, &file, 64);
        defer alloc.free(bytes);
        try std.testing.expectEqualStrings("ok", bytes);
    }
    switch (readRegularFile(alloc, present_path, 64)) {
        .bytes => |bytes| {
            defer alloc.free(bytes);
            try std.testing.expectEqualStrings("ok", bytes);
        },
        else => return error.TestExpectedBytes,
    }

    const parent_blocked = try std.Io.Dir.path.join(alloc, &.{ root, "blocker", "child" });
    defer alloc.free(parent_blocked);
    try std.testing.expectError(error.NotDir, openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), parent_blocked, .no_follow));
    try std.testing.expectError(error.NotDir, openExistingRegularFile(std.Io.Dir.cwd(), parent_blocked, .read_only));
    try std.testing.expectEqual(std.meta.Tag(FileRead).unreadable, std.meta.activeTag(readRegularFile(alloc, parent_blocked, 64)));

    const ancestor_blocked = try std.Io.Dir.path.join(alloc, &.{ root, "blocker", "sub", "child" });
    defer alloc.free(ancestor_blocked);
    try std.testing.expectError(error.NotDir, openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), ancestor_blocked, .no_follow));
    try std.testing.expectError(error.NotDir, openExistingRegularFile(std.Io.Dir.cwd(), ancestor_blocked, .read_only));
    try std.testing.expectEqual(std.meta.Tag(FileRead).unreadable, std.meta.activeTag(readRegularFile(alloc, ancestor_blocked, 64)));
}

/// Stats `path` relative to `base`, returning `error.NotDir` when a parent or
/// ancestor is not a directory and `error.NameTooLong` when one name is too
/// long. Zig 0.17's POSIX `fstatat` path maps `ENOTDIR` to
/// `error.FileNotFound`, and its Linux `statx` path panics in Debug on
/// `ENAMETOOLONG`, so fx makes those calls itself on those targets.
pub fn statFile(
    base: std.Io.Dir,
    path: []const u8,
    options: std.Io.Dir.StatFileOptions,
) std.Io.Dir.StatFileError!std.Io.File.Stat {
    return statFileWithIo(getIo(), base, path, options);
}

/// Same as `statFile`, honoring cancellation on `io`.
pub fn statFileWithIo(
    io: std.Io,
    base: std.Io.Dir,
    path: []const u8,
    options: std.Io.Dir.StatFileOptions,
) std.Io.Dir.StatFileError!std.Io.File.Stat {
    if (comptime builtin.target.os.tag == .linux) {
        const statx = try linuxStatx(io, base.handle, path, options.follow_symlinks);
        return std.Io.Threaded.statFromLinux(&statx);
    }
    if (comptime builtin.target.os.tag != .windows and
        builtin.target.os.tag != .wasi and
        builtin.target.os.tag != .freestanding and
        builtin.link_libc)
    {
        const st = try posixStat(io, base.handle, path, options.follow_symlinks);
        return std.Io.Threaded.statFromPosix(&st);
    }
    return base.statFile(io, path, options);
}

/// Test only: answers the cancel check of `linuxStatx` and `posixStat` for `path` first, so a test that plans a
/// cancel or a failure at a stat reaches it where the stat skips the Io's own `dirStatFile`.
pub var stat_check_for_test: if (builtin.is_test) ?*const fn (path: []const u8) std.Io.Dir.StatFileError!void else void = if (builtin.is_test) null else {};

/// Linux's own stat of `path` relative to `dir_fd`, with the device that Zig's `File.Stat` leaves out.
/// Zig 0.17's Linux `statFile` takes ENAMETOOLONG for a programmer bug, a panic in Debug and
/// `error.Unexpected` otherwise, but a path shorter than PATH_MAX can still hold one name
/// longer than the 255 bytes Linux allows.
pub fn linuxStatx(
    io: std.Io,
    dir_fd: std.posix.fd_t,
    path: []const u8,
    follow_symlinks: bool,
) std.Io.Dir.StatFileError!std.os.linux.Statx {
    if (comptime builtin.is_test) if (stat_check_for_test) |check| try check(path);
    try io.checkCancel();
    const linux = std.os.linux;
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    const path_z = try std.Io.Threaded.pathToPosix(path, &buf);
    const flags: u32 = linux.AT.NO_AUTOMOUNT | @as(u32, if (!follow_symlinks) linux.AT.SYMLINK_NOFOLLOW else 0);
    while (true) {
        var statx = std.mem.zeroes(linux.Statx);
        switch (linux.errno(linux.statx(dir_fd, path_z, flags, std.Io.Threaded.linux_statx_request, &statx))) {
            .SUCCESS => return statx,
            .INTR => {
                try io.checkCancel();
                continue;
            },
            .NOMEM => return error.SystemResources,
            .ACCES => return error.AccessDenied,
            .NAMETOOLONG => return error.NameTooLong,
            .LOOP => return error.SymLinkLoop,
            .NOENT => return error.FileNotFound,
            .NOTDIR => return error.NotDir,
            .INVAL, .BADF, .FAULT => return error.Unexpected,
            else => |e| return std.posix.unexpectedErrno(e),
        }
    }
}

/// The POSIX stat of `path` relative to `dir_fd`, with the device that Zig's `File.Stat` leaves out.
pub fn posixStat(
    io: std.Io,
    dir_fd: std.posix.fd_t,
    path: []const u8,
    follow_symlinks: bool,
) std.Io.Dir.StatFileError!std.posix.Stat {
    if (comptime builtin.is_test) if (stat_check_for_test) |check| try check(path);
    try io.checkCancel();
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    const path_z = try std.Io.Threaded.pathToPosix(path, &buf);
    const flags: u32 = if (!follow_symlinks) std.posix.AT.SYMLINK_NOFOLLOW else 0;
    const fstatat_sym = if (std.posix.lfs64_abi) std.posix.system.fstatat64 else std.posix.system.fstatat;
    while (true) {
        var st: std.posix.Stat = std.mem.zeroes(std.posix.Stat);
        switch (std.posix.errno(fstatat_sym(dir_fd, path_z, &st, flags))) {
            .SUCCESS => return st,
            .INTR => {
                try io.checkCancel();
                continue;
            },
            .NOMEM => return error.SystemResources,
            .ACCES => return error.AccessDenied,
            .PERM => return error.PermissionDenied,
            .NAMETOOLONG => return error.NameTooLong,
            .LOOP => return error.SymLinkLoop,
            .NOENT => return error.FileNotFound,
            .NOTDIR => return error.NotDir,
            .ILSEQ => return error.BadPathName,
            .INVAL, .BADF, .FAULT => return error.Unexpected,
            else => |e| return std.posix.unexpectedErrno(e),
        }
    }
}

test "statFile returns NotDir when parent or ancestor is a regular file" {
    const alloc = std.testing.allocator;
    const io = getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    try tmp.dir.createDirPath(io, "dir");
    var plain = try tmp.dir.createFile(io, "dir/plain", .{});
    plain.close(io);
    var blocker = try tmp.dir.createFile(io, "blocker", .{});
    blocker.close(io);
    try tmp.dir.symLink(io, "no-such-target", "dir/dangling", .{});

    const missing_path = try std.Io.Dir.path.join(alloc, &.{ root, "missing", "child" });
    defer alloc.free(missing_path);
    try std.testing.expectError(error.FileNotFound, statFile(std.Io.Dir.cwd(), missing_path, .{}));

    const present_path = try std.Io.Dir.path.join(alloc, &.{ root, "dir", "plain" });
    defer alloc.free(present_path);
    try std.testing.expectEqual(std.Io.File.Kind.file, (try statFile(std.Io.Dir.cwd(), present_path, .{})).kind);

    const parent_blocked = try std.Io.Dir.path.join(alloc, &.{ root, "blocker", "child" });
    defer alloc.free(parent_blocked);
    try std.testing.expectError(error.NotDir, statFile(std.Io.Dir.cwd(), parent_blocked, .{}));

    const ancestor_blocked = try std.Io.Dir.path.join(alloc, &.{ root, "blocker", "sub", "child" });
    defer alloc.free(ancestor_blocked);
    try std.testing.expectError(error.NotDir, statFile(std.Io.Dir.cwd(), ancestor_blocked, .{}));

    const trailing_file = try alloc.print("{s}/", .{present_path});
    defer alloc.free(trailing_file);
    try std.testing.expectError(error.NotDir, statFile(std.Io.Dir.cwd(), trailing_file, .{ .follow_symlinks = false }));

    const trailing_dir = try alloc.print("{s}/dir/", .{root});
    defer alloc.free(trailing_dir);
    try std.testing.expectEqual(std.Io.File.Kind.directory, (try statFile(std.Io.Dir.cwd(), trailing_dir, .{ .follow_symlinks = false })).kind);

    const dangling_path = try std.Io.Dir.path.join(alloc, &.{ root, "dir", "dangling" });
    defer alloc.free(dangling_path);
    try std.testing.expectEqual(std.Io.File.Kind.sym_link, (try statFile(std.Io.Dir.cwd(), dangling_path, .{ .follow_symlinks = false })).kind);
    try std.testing.expectError(error.FileNotFound, statFile(std.Io.Dir.cwd(), dangling_path, .{ .follow_symlinks = true }));

    // Execute-only (0111) parent directory still allows statFile without +r.
    if (comptime builtin.target.os.tag != .windows and builtin.target.os.tag != .wasi) {
        try tmp.dir.createDirPath(io, "exec_only");
        var secret = try tmp.dir.createFile(io, "exec_only/secret", .{});
        secret.close(io);
        const exec_dir = try std.Io.Dir.path.join(alloc, &.{ root, "exec_only" });
        defer alloc.free(exec_dir);
        try std.Io.Dir.cwd().setFilePermissions(io, exec_dir, std.Io.File.Permissions.fromMode(0o111), .{});
        // Restore write/read permissions for tmpDir cleanup; ignore if already gone.
        defer std.Io.Dir.cwd().setFilePermissions(io, exec_dir, std.Io.File.Permissions.fromMode(0o755), .{}) catch {};

        const exec_file = try std.Io.Dir.path.join(alloc, &.{ exec_dir, "secret" });
        defer alloc.free(exec_file);
        try std.testing.expectEqual(std.Io.File.Kind.file, (try statFile(std.Io.Dir.cwd(), exec_file, .{})).kind);

        const exec_missing = try std.Io.Dir.path.join(alloc, &.{ exec_dir, "missing" });
        defer alloc.free(exec_missing);
        try std.testing.expectError(error.FileNotFound, statFile(std.Io.Dir.cwd(), exec_missing, .{}));

        const exec_trailing = try alloc.print("{s}/", .{exec_dir});
        defer alloc.free(exec_trailing);
        try std.testing.expectEqual(std.Io.File.Kind.directory, (try statFile(std.Io.Dir.cwd(), exec_trailing, .{ .follow_symlinks = false })).kind);

        try std.testing.expectError(error.BadPathName, statFile(tmp.dir, "a\x00b", .{}));
        try std.testing.expectError(error.FileNotFound, statFile(tmp.dir, "", .{}));
        const overlong = try alloc.alloc(u8, std.posix.PATH_MAX + 1);
        defer alloc.free(overlong);
        @memset(overlong, 'a');
        try std.testing.expectError(error.NameTooLong, statFile(tmp.dir, overlong, .{}));
    }
}

test "statFileWithIo returns Canceled when its task is canceled" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var plain = try tmp.dir.createFile(io, "plain", .{});
    plain.close(io);

    const Worker = struct {
        fn run(
            task_io: std.Io,
            dir: std.Io.Dir,
            started: *std.Io.Event,
            gate: *std.Io.Event,
        ) std.Io.Dir.StatFileError!std.Io.File.Stat {
            started.set(task_io);
            gate.wait(task_io) catch |err| switch (err) {
                error.Canceled => task_io.recancel(),
            };
            return statFileWithIo(task_io, dir, "plain", .{});
        }
    };

    var started: std.Io.Event = .unset;
    var gate: std.Io.Event = .unset;
    var future = try io.concurrent(Worker.run, .{ io, tmp.dir, &started, &gate });
    started.waitUncancelable(io);
    try std.testing.expectError(error.Canceled, future.cancel(io));
}

test "statFile returns SymLinkLoop for a self-referencing symlink" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.symLink(io, "self_loop", "self_loop", .{});

    try std.testing.expectEqual(std.Io.File.Kind.sym_link, (try statFile(tmp.dir, "self_loop", .{ .follow_symlinks = false })).kind);
    try std.testing.expectError(error.SymLinkLoop, statFile(tmp.dir, "self_loop", .{ .follow_symlinks = true }));

    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const loop_abs = try std.Io.Dir.path.join(alloc, &.{ root, "self_loop" });
    defer alloc.free(loop_abs);
    try std.testing.expectError(error.SymLinkLoop, statFile(std.Io.Dir.cwd(), loop_abs, .{ .follow_symlinks = true }));
}

test "statFile returns NotDir on a relative open Dir handle" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const io = getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "dir");
    var plain = try tmp.dir.createFile(io, "dir/plain", .{});
    plain.close(io);
    var blocker = try tmp.dir.createFile(io, "blocker", .{});
    blocker.close(io);

    try std.testing.expectEqual(std.Io.File.Kind.file, (try statFile(tmp.dir, "dir/plain", .{})).kind);
    try std.testing.expectError(error.FileNotFound, statFile(tmp.dir, "missing/child", .{}));
    try std.testing.expectError(error.NotDir, statFile(tmp.dir, "blocker/child", .{}));
    try std.testing.expectError(error.NotDir, statFile(tmp.dir, "blocker/sub/child", .{}));
}

test "statFile enforces the exact PATH_MAX boundary with short components" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const buildPath = struct {
        fn build(a: std.mem.Allocator, total_len: usize) ![]u8 {
            const buf = try a.alloc(u8, total_len);
            buf[0] = 'm';
            buf[1] = '/';
            var i: usize = 2;
            while (i + 2 < total_len) : (i += 2) {
                buf[i] = 'a';
                buf[i + 1] = '/';
            }
            while (i < total_len) : (i += 1) {
                buf[i] = 'a';
            }
            return buf;
        }
    }.build;

    const max_valid = try buildPath(alloc, std.posix.PATH_MAX - 1);
    defer alloc.free(max_valid);
    try std.testing.expectEqual(@as(usize, std.posix.PATH_MAX - 1), max_valid.len);
    try std.testing.expectError(error.FileNotFound, statFile(tmp.dir, max_valid, .{}));

    const too_long = try buildPath(alloc, std.posix.PATH_MAX);
    defer alloc.free(too_long);
    try std.testing.expectEqual(@as(usize, std.posix.PATH_MAX), too_long.len);
    try std.testing.expectError(error.NameTooLong, statFile(tmp.dir, too_long, .{}));
}

test "statFile returns NameTooLong for one name past 255 bytes in a short path" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(getIo(), "dir", .default_dir);

    // Linux and macOS allow 255 bytes in one name, far fewer than PATH_MAX in a path.
    const long_name: [260]u8 = @splat('a');
    try std.testing.expectError(error.NameTooLong, statFile(tmp.dir, &long_name, .{}));
    try std.testing.expectError(error.NameTooLong, statFile(tmp.dir, "dir/" ++ long_name, .{ .follow_symlinks = false }));
}

/// Opens an existing regular file without following the final symlink and
/// without waiting on a special file that races the initial metadata check.
/// The caller owns the returned file.
pub fn openExistingRegularFile(
    dir: std.Io.Dir,
    sub_path: []const u8,
    mode: std.Io.Dir.OpenFileOptions.Mode,
) !std.Io.File {
    return openExistingRegularFileWithPolicy(dir, sub_path, .{
        .mode = mode,
        .final_symlink = .no_follow,
        .hardlinks = .reject,
    });
}

/// Opens a regular file for appending, creating it with owner-only mode when it is missing. A symbolic
/// link at that name is refused, never followed, and every write goes to the end of the file. A FIFO or
/// other non-regular file fails with `error.DurablePathUnsafe` at once, without waiting for a reader.
pub fn openAppendNoFollow(dir: std.Io.Dir, sub_path: []const u8) !std.Io.File {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.Unsupported;
    return openRegularFileForAppend(dir, sub_path, .no_follow);
}

/// Opens an existing read-only regular file according to `final_symlink`.
/// Hardlinks are accepted. Following a link does not authorize its target;
/// the caller owns that policy and the returned file.
pub fn openExistingReadOnlyRegularFile(
    dir: std.Io.Dir,
    sub_path: []const u8,
    final_symlink: FinalSymlinkPolicy,
) !std.Io.File {
    return openExistingRegularFileWithPolicy(dir, sub_path, .{
        .mode = .read_only,
        .final_symlink = final_symlink,
        .hardlinks = .allow,
    });
}

pub const FinalSymlinkPolicy = enum {
    no_follow,
    follow,
};

const HardlinkPolicy = enum {
    reject,
    allow,
};

const RegularFileOpenPolicy = struct {
    mode: std.Io.Dir.OpenFileOptions.Mode,
    final_symlink: FinalSymlinkPolicy,
    hardlinks: HardlinkPolicy,
};

fn openExistingRegularFileWithPolicy(
    dir: std.Io.Dir,
    sub_path: []const u8,
    policy: RegularFileOpenPolicy,
) !std.Io.File {
    const initial = try statFile(dir, sub_path, .{
        .follow_symlinks = policy.final_symlink == .follow,
    });
    // A lookup that races an atomic replacement can return the replaced file
    // after its last link is gone. Apply the opened-file policy, so a
    // read-only open accepts that snapshot as the check after the open does.
    try verifyOpenedRegularFileWithPolicy(initial, policy);

    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        var file = try dir.openFile(getIo(), sub_path, .{
            .mode = policy.mode,
            .allow_directory = false,
            .follow_symlinks = policy.final_symlink == .follow,
        });
        errdefer file.close(getIo());
        const stat = try file.stat(getIo());
        try verifyOpenedRegularFileWithPolicy(stat, policy);
        return file;
    }

    var flags: std.posix.O = .{
        .ACCMODE = switch (policy.mode) {
            .read_only => .RDONLY,
            .write_only => .WRONLY,
            .read_write => .RDWR,
        },
        .NOFOLLOW = policy.final_symlink == .no_follow,
        .NONBLOCK = true,
    };
    if (@hasField(std.posix.O, "CLOEXEC")) flags.CLOEXEC = true;
    if (@hasField(std.posix.O, "LARGEFILE")) flags.LARGEFILE = true;
    if (@hasField(std.posix.O, "NOCTTY")) flags.NOCTTY = true;

    const fd = openat(dir.handle, sub_path, flags, 0) catch |err| switch (err) {
        error.NoDevice, error.SymLinkLoop, error.NotDir => return error.DurablePathUnsafe,
        else => return err,
    };
    var file = std.Io.File{
        .handle = fd,
        .flags = .{ .nonblocking = true },
    };
    errdefer file.close(getIo());
    const stat = try file.stat(getIo());
    try verifyOpenedRegularFileWithPolicy(stat, policy);
    try makeFileBlocking(&file);
    return file;
}

pub fn verifyOpenedRegularFile(
    stat: std.Io.File.Stat,
    mode: std.Io.Dir.OpenFileOptions.Mode,
) !void {
    return verifyOpenedRegularFileWithPolicy(stat, .{
        .mode = mode,
        .final_symlink = .no_follow,
        .hardlinks = .reject,
    });
}

fn verifyOpenedRegularFileWithPolicy(stat: std.Io.File.Stat, policy: RegularFileOpenPolicy) !void {
    if (stat.kind != .file) {
        return error.DurablePathUnsafe;
    }
    if (policy.hardlinks == .reject and stat.nlink > 1) {
        return error.DurablePathUnsafe;
    }
    if (policy.hardlinks == .reject and policy.mode != .read_only and !isSingleLinkRegularFile(stat.kind, stat.nlink)) {
        return error.DurablePathUnsafe;
    }
}

fn makeFileBlocking(file: *std.Io.File) !void {
    const current = while (true) {
        const rc = std.posix.system.fcntl(
            file.handle,
            std.posix.F.GETFL,
            @as(usize, 0),
        );
        switch (std.posix.errno(rc)) {
            .SUCCESS => break @as(usize, @intCast(rc)),
            .INTR => continue,
            else => return error.FileControlFailed,
        }
    };
    const nonblock = @as(usize, 1) << @bitOffsetOf(std.posix.O, "NONBLOCK");
    while (true) {
        const rc = std.posix.system.fcntl(
            file.handle,
            std.posix.F.SETFL,
            current & ~nonblock,
        );
        switch (std.posix.errno(rc)) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.FileControlFailed,
        }
    }
    file.flags.nonblocking = false;
}

/// The open system call on `path`, with EINTR retried. `std.posix.openat` has
/// no case for EROFS, and macOS reports a Unix socket as errno 102, which
/// `std.c.E` does not name: both reached `unexpectedErrno` and came back as
/// `error.Unexpected`, so this maps the errno itself (see `openErrno`). A path
/// with a NUL byte is `error.BadPathName`, where `toPosixPath` would trap.
/// Errno 102 is EOPNOTSUPP on macOS, which `open` also returns for `O_SHLOCK`
/// or `O_EXLOCK` on a file system without locks; no caller passes those flags,
/// and one that does must read `NoDevice` as that too.
pub fn openat(dir_fd: std.posix.fd_t, path: []const u8, flags: std.posix.O, mode: std.posix.mode_t) std.posix.OpenError!std.posix.fd_t {
    if (std.mem.findScalar(u8, path, 0) != null) return error.BadPathName;
    const path_z = try std.posix.toPosixPath(path);
    while (true) {
        if (comptime builtin.target.os.tag == .linux) {
            const rc = std.os.linux.openat(dir_fd, &path_z, flags, mode);
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => return @intCast(rc),
                .INTR => continue,
                else => |err| return openErrno(err),
            }
        } else if (comptime builtin.target.os.tag == .macos) {
            const rc = std.c.openat(dir_fd, &path_z, flags, @as(c_uint, mode));
            if (rc != -1) return rc;
            const err = std.c.errno(rc);
            if (err == .INTR) continue;
            return openErrno(err);
        } else {
            return std.posix.openatZ(dir_fd, &path_z, flags, mode);
        }
    }
}

/// The error for a failed open, named as `std.posix.openatZ` names it, with
/// two additions. A macOS socket (errno 102) is `NoDevice`, as Linux reports a
/// socket (ENXIO), because a socket is not a regular file. EROFS keeps its
/// cause, and EFAULT is a typed error, not `unreachable`.
fn openErrno(err: anytype) std.posix.OpenError {
    if (comptime builtin.target.os.tag == .macos) {
        if (@backingInt(err) == 102) return error.NoDevice;
    }
    return switch (err) {
        .ROFS => error.ReadOnlyFileSystem,
        .FAULT, .INVAL, .ILSEQ => error.BadPathName,
        .ACCES => error.AccessDenied,
        .FBIG, .OVERFLOW => error.FileTooBig,
        .ISDIR => error.IsDir,
        .LOOP => error.SymLinkLoop,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NAMETOOLONG => error.NameTooLong,
        .NFILE => error.SystemFdQuotaExceeded,
        .NODEV, .NXIO => error.NoDevice,
        .NOENT, .SRCH => error.FileNotFound,
        .NOMEM => error.SystemResources,
        .NOSPC => error.NoSpaceLeft,
        .NOTDIR => error.NotDir,
        .PERM => error.PermissionDenied,
        .EXIST => error.PathAlreadyExists,
        .BUSY => error.DeviceBusy,
        .OPNOTSUPP => error.FileLocksUnsupported,
        .AGAIN => error.WouldBlock,
        .TXTBSY => error.FileBusy,
        else => |e| std.posix.unexpectedErrno(e),
    };
}

/// Owner-only: a trace log can carry request details.
const append_file_mode = 0o600;

/// Opens `sub_path` for appending, creating it when missing, and returns it only
/// when it is a regular file. A relative path is taken from `dir`. The open never
/// waits: `O_NONBLOCK` makes a FIFO with no reader fail with `ENXIO`, and a FIFO
/// with a reader opens and is then refused by the descriptor check. Every other
/// non-regular file is refused by that check too.
fn openRegularFileForAppend(
    dir: std.Io.Dir,
    sub_path: []const u8,
    final_symlink: FinalSymlinkPolicy,
) !std.Io.File {
    const zio = getIo();
    const policy: RegularFileOpenPolicy = .{
        .mode = .write_only,
        .final_symlink = final_symlink,
        .hardlinks = .allow,
    };

    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        if (final_symlink == .no_follow) {
            const link = dir.statFile(zio, sub_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            };
            if (link) |stat| {
                if (stat.kind == .sym_link) return error.DurablePathUnsafe;
            }
        }
        // Windows and WASI have no POSIX mode bits, so the default permissions apply.
        // Windows refuses to stat a write-only handle, and the regular-file check
        // below stats the handle it just opened, so the open needs read access too.
        var file = try dir.createFile(zio, sub_path, .{ .truncate = false, .read = true });
        errdefer file.close(zio);
        try verifyOpenedRegularFileWithPolicy(try file.stat(zio), policy);
        return file;
    }

    var flags: std.posix.O = .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .APPEND = true,
        .NOFOLLOW = final_symlink == .no_follow,
        .NONBLOCK = true,
    };
    if (@hasField(std.posix.O, "CLOEXEC")) flags.CLOEXEC = true;
    if (@hasField(std.posix.O, "LARGEFILE")) flags.LARGEFILE = true;
    if (@hasField(std.posix.O, "NOCTTY")) flags.NOCTTY = true;

    const fd = openat(dir.handle, sub_path, flags, append_file_mode) catch |err| switch (err) {
        error.NoDevice, error.SymLinkLoop, error.NotDir, error.IsDir => return error.DurablePathUnsafe,
        else => return err,
    };
    var file = std.Io.File{
        .handle = fd,
        .flags = .{ .nonblocking = true },
    };
    errdefer file.close(zio);
    try verifyOpenedRegularFileWithPolicy(try file.stat(zio), policy);
    try makeFileBlocking(&file);
    return file;
}

/// `openRegularFileForAppend` for a path taken from the current directory. The
/// path may be absolute or relative to it.
pub fn openRegularFileForAppendAbsolute(path: []const u8, final_symlink: FinalSymlinkPolicy) !std.Io.File {
    return openRegularFileForAppend(std.Io.Dir.cwd(), path, final_symlink);
}

/// Appends `bytes` to the end of `file`, which an append open returned.
///
/// POSIX opens the file with `O_APPEND`, so a streaming write lands at the end
/// whatever the handle's offset says. Windows has no such open flag in `std.Io`,
/// and a streaming write there lands at the handle's offset, which is 0 on a
/// reopened file, so the write would overwrite the file's first bytes. Windows
/// therefore writes at the length read from the handle. A caller that needs
/// several appends under one lock still holds it, so the read and the write
/// cannot interleave with another writer.
pub fn appendAll(file: std.Io.File, bytes: []const u8) !void {
    const zio = getIo();
    if (comptime builtin.target.os.tag == .windows) {
        const end = try file.length(zio);
        try file.writePositionalAll(zio, bytes, end);
        return;
    }
    try file.writeStreamingAll(zio, bytes);
}

test "append open creates a missing regular file and appends to an existing one" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const alloc = std.testing.allocator;

    var first = try openRegularFileForAppend(tmp.dir, "trace.log", .follow);
    try appendAll(first, "one ");
    first.close(getIo());

    var second = try openRegularFileForAppend(tmp.dir, "trace.log", .follow);
    try appendAll(second, "two");
    second.close(getIo());

    var read = try tmp.dir.openFile(getIo(), "trace.log", .{});
    defer read.close(getIo());
    const bytes = try readFileToEnd(alloc, &read, 64);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("one two", bytes);
}

test "append open refuses a FIFO with no reader without blocking" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return error.SkipZigTest;
    }
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const fifo = try std.Io.Dir.path.join(alloc, &.{ root, "trace.fifo" });
    defer alloc.free(fifo);
    const fifo_z = try alloc.allocSentinel(u8, fifo.len, 0);
    defer alloc.free(fifo_z);
    @memcpy(fifo_z, fifo);
    if (posix_symbols.mkfifo(fifo_z, 0o600) != 0) return error.SkipZigTest;

    try std.testing.expectError(error.DurablePathUnsafe, openRegularFileForAppendAbsolute(fifo, .follow));
}

test "append open refuses a FIFO that has a reader, after the open" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return error.SkipZigTest;
    }
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const fifo = try std.Io.Dir.path.join(alloc, &.{ root, "trace.fifo" });
    defer alloc.free(fifo);
    const fifo_z = try alloc.allocSentinel(u8, fifo.len, 0);
    defer alloc.free(fifo_z);
    @memcpy(fifo_z, fifo);
    if (posix_symbols.mkfifo(fifo_z, 0o600) != 0) return error.SkipZigTest;

    // A reader is open, so the write open succeeds and the descriptor check decides.
    const reader_fd = try std.posix.openat(std.Io.Dir.cwd().handle, fifo, .{ .ACCMODE = .RDONLY, .NONBLOCK = true }, 0);
    var reader: std.Io.File = .{ .handle = reader_fd, .flags = .{ .nonblocking = true } };
    defer reader.close(getIo());
    try std.testing.expectError(error.DurablePathUnsafe, openRegularFileForAppendAbsolute(fifo, .follow));
}

test "append open refuses a symlink to a FIFO under either policy, and refuses a directory" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return error.SkipZigTest;
    }
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const fifo = try std.Io.Dir.path.join(alloc, &.{ root, "trace.fifo" });
    defer alloc.free(fifo);
    const fifo_z = try alloc.allocSentinel(u8, fifo.len, 0);
    defer alloc.free(fifo_z);
    @memcpy(fifo_z, fifo);
    if (posix_symbols.mkfifo(fifo_z, 0o600) != 0) return error.SkipZigTest;
    try tmp.dir.symLink(std.testing.io, fifo, "trace-link", .{});
    const link = try std.Io.Dir.path.join(alloc, &.{ root, "trace-link" });
    defer alloc.free(link);

    try std.testing.expectError(error.DurablePathUnsafe, openRegularFileForAppendAbsolute(link, .follow));
    try std.testing.expectError(error.DurablePathUnsafe, openRegularFileForAppendAbsolute(link, .no_follow));
    try tmp.dir.createDirPath(getIo(), "trace-dir");
    const dir_path = try std.Io.Dir.path.join(alloc, &.{ root, "trace-dir" });
    defer alloc.free(dir_path);
    try std.testing.expectError(error.DurablePathUnsafe, openRegularFileForAppendAbsolute(dir_path, .follow));
}

test "append open follows a symlink to a regular file, but not under no_follow" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return error.SkipZigTest;
    }
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try tmp.dir.writeFile(getIo(), .{ .sub_path = "target.log", .data = "" });
    try tmp.dir.symLink(std.testing.io, "target.log", "link.log", .{});
    const link = try std.Io.Dir.path.join(alloc, &.{ root, "link.log" });
    defer alloc.free(link);

    var file = try openRegularFileForAppendAbsolute(link, .follow);
    try file.writeStreamingAll(getIo(), "through link");
    file.close(getIo());
    try std.testing.expectError(error.DurablePathUnsafe, openRegularFileForAppendAbsolute(link, .no_follow));

    var target = try tmp.dir.openFile(getIo(), "target.log", .{});
    defer target.close(getIo());
    const bytes = try readFileToEnd(alloc, &target, 64);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("through link", bytes);
}

test "FXC-2689: openAppendNoFollow refuses a FIFO at once and never waits for a reader" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return error.SkipZigTest;
    }
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const fifo = try std.Io.Dir.path.join(alloc, &.{ root, "journal.fifo" });
    defer alloc.free(fifo);
    const fifo_z = try alloc.dupeSentinel(u8, fifo, 0);
    defer alloc.free(fifo_z);
    try testing_fifo.makeFifo(fifo_z.ptr);

    var guard: testing_fifo.ReaderGuard = .{};
    try guard.start(fifo_z.ptr);
    defer guard.finish();
    const opened = openAppendNoFollow(tmp.dir, "journal.fifo");
    if (guard.fired.load(.seq_cst)) return error.FifoOpenBlocked;
    try std.testing.expectError(error.DurablePathUnsafe, opened);
}

test "FXC-2689: openAppendNoFollow creates a missing file with mode 0600 and appends to it" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return error.SkipZigTest;
    }
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var first = try openAppendNoFollow(tmp.dir, "journal.jsonl");
    try first.writeStreamingAll(getIo(), "one\n");
    first.close(getIo());

    var second = try openAppendNoFollow(tmp.dir, "journal.jsonl");
    try second.writeStreamingAll(getIo(), "two\n");
    second.close(getIo());

    const stat = try tmp.dir.statFile(getIo(), "journal.jsonl", .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    var read = try tmp.dir.openFile(getIo(), "journal.jsonl", .{});
    defer read.close(getIo());
    const bytes = try readFileToEnd(alloc, &read, 64);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("one\ntwo\n", bytes);
}

test "read-only regular files remain valid when atomic replacement unlinks the descriptor" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return error.SkipZigTest;
    }
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(getIo(), .{ .sub_path = "target", .data = "old" });

    var file = try openExistingRegularFile(tmp.dir, "target", .read_only);
    defer file.close(getIo());
    try tmp.dir.writeFile(getIo(), .{ .sub_path = "replacement", .data = "new" });
    try tmp.dir.rename("replacement", tmp.dir, "target", getIo());

    const stat = try file.stat(getIo());
    try std.testing.expectEqual(@as(u64, 0), stat.nlink);
    try verifyOpenedRegularFile(stat, .read_only);
    try std.testing.expectError(
        error.DurablePathUnsafe,
        verifyOpenedRegularFile(stat, .read_write),
    );
    const bytes = try readFileToEnd(alloc, &file, 16);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("old", bytes);
}

test "read-only opens accept a file that a concurrent atomic replacement unlinks" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        return error.SkipZigTest;
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(getIo(), .{ .sub_path = "target", .data = "v" });
    const Replacer = struct {
        dir: std.Io.Dir,
        stop: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            while (!self.stop.load(.acquire)) {
                self.dir.writeFile(getIo(), .{ .sub_path = "next", .data = "v" }) catch return;
                self.dir.rename("next", self.dir, "target", getIo()) catch return;
            }
        }
    };
    var replacer: Replacer = .{ .dir = tmp.dir };
    const thread = try std.Thread.spawn(.{}, Replacer.run, .{&replacer});
    defer {
        replacer.stop.store(true, .release);
        thread.join();
    }
    // Some lookups see the replaced file after its last link is gone.
    for (0..5000) |_| {
        var file = try openExistingRegularFile(tmp.dir, "target", .read_only);
        file.close(getIo());
    }
}

test "read-only regular file policy accepts hardlinks while durable policy rejects" {
    // A hard link is made with `linkat`, which Windows has no name for in
    // Zig's C bindings, and the policy it checks reads link counts.
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(getIo(), .{ .sub_path = "target", .data = "metadata" });
    try std.testing.expectEqual(
        @as(c_int, 0),
        std.c.linkat(tmp.dir.handle, "target", tmp.dir.handle, "alias", 0),
    );

    try std.testing.expectError(
        error.DurablePathUnsafe,
        openExistingRegularFile(tmp.dir, "target", .read_only),
    );
    var file = try openExistingReadOnlyRegularFile(tmp.dir, "target", .no_follow);
    defer file.close(getIo());
    const bytes = try readFileToEnd(alloc, &file, 64);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("metadata", bytes);
}

test "opened file path evidence rejects a deleted handle" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(getIo(), .{ .sub_path = "target", .data = "metadata" });

    var file = try openExistingReadOnlyRegularFile(tmp.dir, "target", .no_follow);
    defer file.close(getIo());
    try tmp.dir.deleteFile(getIo(), "target");
    try std.testing.expectError(error.HandlePathUnavailable, openedFilePathAlloc(alloc, file));
}

test "a failed open names EROFS, a device, a loop, a directory and a fault, and keeps the rest as std gives them" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const E = if (builtin.target.os.tag == .linux) std.os.linux.E else std.c.E;
    try std.testing.expectEqual(error.ReadOnlyFileSystem, openErrno(E.ROFS));
    try std.testing.expectEqual(error.NoDevice, openErrno(E.NXIO));
    try std.testing.expectEqual(error.NoDevice, openErrno(E.NODEV));
    try std.testing.expectEqual(error.SymLinkLoop, openErrno(E.LOOP));
    try std.testing.expectEqual(error.NotDir, openErrno(E.NOTDIR));
    try std.testing.expectEqual(error.IsDir, openErrno(E.ISDIR));
    try std.testing.expectEqual(error.AccessDenied, openErrno(E.ACCES));
    try std.testing.expectEqual(error.BadPathName, openErrno(E.FAULT));
    try std.testing.expectEqual(error.FileNotFound, openErrno(E.NOENT));
    try std.testing.expectEqual(error.PathAlreadyExists, openErrno(E.EXIST));
    if (comptime builtin.target.os.tag == .macos) {
        try std.testing.expectEqual(error.NoDevice, openErrno(@as(E, @fromBackingInt(@intCast(102)))));
    }
}

test "a Unix socket at a durable path is DurablePathUnsafe for read-only, read-write, and append opens" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const sys = std.posix.system;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rc = sys.socket(sys.AF.UNIX, sys.SOCK.STREAM, 0);
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(rc));
    const sock: std.posix.fd_t = @intCast(rc);
    defer _ = sys.close(sock);
    // The path is relative to the working folder, so it fits macOS's 104-byte socket name.
    var addr: sys.sockaddr.un = .{ .path = @splat(0) };
    _ = try std.mem.print(addr.path[0 .. addr.path.len - 1], ".zig-cache/tmp/{s}/sock", .{&tmp.sub_path});
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(sys.bind(sock, @ptrCast(&addr), @sizeOf(sys.sockaddr.un))));
    try std.testing.expectError(error.DurablePathUnsafe, openExistingRegularFile(tmp.dir, "sock", .read_only));
    try std.testing.expectError(error.DurablePathUnsafe, openExistingRegularFile(tmp.dir, "sock", .read_write));
    try std.testing.expectError(error.DurablePathUnsafe, openAppendNoFollow(tmp.dir, "sock"));
}

test "openat refuses a path with a NUL byte as BadPathName instead of trapping" {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectError(
        error.BadPathName,
        openat(tmp.dir.handle, "a\x00b", .{ .ACCMODE = .RDONLY }, 0),
    );
}

pub fn setEnvironMap(m: *const std.process.Environ.Map) void {
    global_environ = m;
    global_environ_block = null;
    global_raw_environ = null;
    global_libc_environ = false;
}

pub fn setEnvironBlock(block: std.process.Environ.Block) void {
    global_environ = null;
    global_environ_block = block;
    global_raw_environ = null;
    global_libc_environ = false;
}

/// Reads the process environment as UTF-8 on Windows.
///
/// The C runtime hands `main` `GetEnvironmentStringsA`, which encodes values in
/// the system ANSI code page: 936 (GBK) on a Chinese Windows, not UTF-8. Every
/// reader here parses those bytes as UTF-8, so a path such as `C:\Users\张三`
/// would arrive as invalid bytes. The process environment block itself holds
/// UTF-16, so it is read from there and converted once at startup instead.
///
/// The returned array and its strings are owned by `alloc`; the caller keeps
/// them for the process lifetime.
pub fn windowsEnvironFromPeb(alloc: std.mem.Allocator) ?[*:null]const ?[*:0]const u8 {
    if (comptime builtin.target.os.tag != .windows) return null;
    const block = windows_env.GetEnvironmentStringsW() orelse return null;
    defer _ = windows_env.FreeEnvironmentStringsW(block);

    var strings: std.ArrayList(?[*:0]const u8) = .empty;
    var offset: usize = 0;
    while (block[offset] != 0) {
        const len = std.mem.len(@as([*:0]const u16, block + offset));
        const wide = block[offset .. offset + len];
        offset += len + 1;
        // A per-drive current directory is stored as `=C:=C:\dir`. It has no
        // name a child could inherit, and its leading `=` would reach the
        // environment map as an empty key, so it is left out here.
        if (wide.len == 0 or wide[0] == '=') continue;
        const utf8 = std.unicode.utf16LeToUtf8AllocZ(alloc, wide) catch continue;
        strings.append(alloc, utf8.ptr) catch continue;
    }
    if (strings.items.len == 0) return null;
    strings.append(alloc, null) catch return null;
    return @ptrCast(strings.items.ptr);
}

/// Installs the environment `main` received. libc never frees that array,
/// so it stays readable even after the process changes its environment.
pub fn setRawEnviron(raw: RawEnviron) void {
    global_environ = null;
    global_environ_block = null;
    global_raw_environ = raw;
    global_libc_environ = false;
}

/// Reads the environment from libc at each use, for a library loaded into a
/// process whose host can change the environment at any time. Growing the
/// environment lets libc move its array and free the old one, so no pointer
/// to it is kept between uses.
pub fn setLibcEnviron() void {
    global_environ = null;
    global_environ_block = null;
    global_raw_environ = null;
    global_libc_environ = true;
}

/// Test-only: removes the installed environment, returning to the state a
/// test binary starts in. `getenv` then finds nothing, as with an empty map,
/// but child processes inherit the test runner's environment instead of none.
/// A fixture that installs its own environment calls this on teardown, so a
/// later test sees the same environment whichever tests ran before it.
pub fn resetEnvironForTest() void {
    if (comptime !builtin.is_test) @compileError("resetEnvironForTest is test-only");
    global_environ = null;
    global_environ_block = null;
    global_raw_environ = null;
    global_libc_environ = false;
}

pub fn getenv(key: []const u8) ?[]const u8 {
    if (global_environ) |m| return m.get(key);
    if (global_environ_block) |block| return getenvFromBlock(block, key);
    if (global_raw_environ) |raw| return getenvFromLibc(key) orelse getenvFromRaw(raw, key);
    if (global_libc_environ) {
        if (getenvFromLibc(key)) |value| return value;
        // getenvFromLibc copies the key into a 128-byte buffer.
        if (key.len < 128) return null;
        return getenvFromRaw(liveLibcEnviron() orelse return null, key);
    }
    return null;
}

/// The text of an `FX_*` override, by `overrideText`, or null when it is
/// unset. Every reader of an override's text goes through it. Borrows
/// process environment storage.
pub fn envOverrideText(name: []const u8) ?[]const u8 {
    return overrideText(getenv(name) orelse return null);
}

/// An override's text: `raw` trimmed, or null when it is blank. A blank
/// override names no value, so it never applies and is never refused. A host
/// that hands in such a value another way, such as libfx's native `model`
/// option, reads it by this rule too.
pub fn overrideText(raw: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    return if (trimmed.len > 0) trimmed else null;
}

/// The value of `key` when it is an absolute path, else null. A test control
/// reads its file path with this: the absolute file calls take no other kind,
/// and a relative path would crash fx or put a file in the workspace.
pub fn getenvAbsolutePath(key: []const u8) ?[]const u8 {
    return absolutePath(getenv(key));
}

/// `value` when it is an absolute path, else null.
pub fn absolutePath(value: ?[]const u8) ?[]const u8 {
    const path = value orelse return null;
    return if (std.Io.Dir.path.isAbsolute(path)) path else null;
}

/// The environment array libc holds now, valid only until the process next
/// changes its environment.
///
/// Windows has no `environ`: the process environment block holds the strings,
/// and `std.c.getenv` reads them. A caller that needs the whole block gets null
/// here, which sends it through `getenvFromLibc` for the keys it asks about.
fn liveLibcEnviron() ?RawEnviron {
    if (comptime !builtin.link_libc) return null;
    if (comptime builtin.target.os.tag == .windows) return null;
    return @ptrCast(std.c.environ);
}

/// What fx tells the user when `homeDir` returns null, after a prefix such as
/// `fx mcp: `.
pub const no_home_dir_reason = "HOME is not set to an absolute path";

/// The home directory fx keeps its own files under: `HOME` when it is an
/// absolute path, otherwise `FX_HOME`'s parent, or null when `FX_HOME` is
/// unset too. An empty or relative `HOME` counts as unset, so fx never builds
/// profile paths relative to the current folder. Child processes still
/// inherit `HOME` unchanged.
pub fn homeDir() ?[]const u8 {
    // With HOME unset, FX_HOME alone names fx's files, so its parent serves.
    // A relative HOME counts the same way, so fx never builds profile paths
    // relative to the current folder. Windows sets `USERPROFILE` and usually
    // leaves `HOME` unset, so the Windows fallback below runs there.
    const home = homeDirectoryEnv() orelse return profile_paths.fxHomeParent();
    if (!std.Io.Dir.path.isAbsolute(home)) return profile_paths.fxHomeParent();
    return home;
}

/// The environment variable that names this account's home directory.
///
/// Windows sets `USERPROFILE` and usually leaves `HOME` unset, so reading only
/// `HOME` would put fx's profile in the working directory there. `HOME` is still
/// checked first, because a user who sets it on Windows means it.
fn homeDirectoryEnv() ?[]const u8 {
    if (getenv("HOME")) |home| {
        if (home.len != 0) return home;
    }
    if (comptime builtin.target.os.tag == .windows) {
        if (getenv("USERPROFILE")) |profile| {
            if (profile.len != 0) return profile;
        }
        // A service account can have neither, and `HOMEDRIVE` plus `HOMEPATH`
        // is what those sessions still carry. The two are joined into a buffer
        // that outlives the call, because a home directory is read repeatedly
        // and never freed.
        return joinedHomeDrive();
    }
    return null;
}

/// Caches `HOMEDRIVE` plus `HOMEPATH` the first time it is needed.
///
/// The result is process-global exact like the environment it came from: it is
/// read once, kept for the life of the process, and never mutated afterwards.
/// Only Windows reaches it, and only when neither `HOME` nor `USERPROFILE` is
/// set.
fn joinedHomeDrive() ?[]const u8 {
    const S = struct {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var length: usize = 0;
        var ready = false;
        var present = false;
    };
    if (S.ready) return if (S.present) S.buffer[0..S.length] else null;
    S.ready = true;

    const drive = getenv("HOMEDRIVE") orelse return null;
    const path = getenv("HOMEPATH") orelse return null;
    if (drive.len == 0 or path.len == 0) return null;
    if (drive.len + path.len > S.buffer.len) return null;
    @memcpy(S.buffer[0..drive.len], drive);
    @memcpy(S.buffer[drive.len..][0..path.len], path);
    S.length = drive.len + path.len;
    S.present = true;
    return S.buffer[0..S.length];
}

/// A scratch directory for temporary files, without a trailing separator.
///
/// POSIX callers read `TMPDIR` and fall back to `/tmp`. Windows names it `TEMP`
/// or `TMP` and has no `/tmp`, so asking `GetTempPath` is the only way that
/// always answers.
pub fn tempDir(alloc: std.mem.Allocator) ![]u8 {
    if (comptime builtin.target.os.tag == .windows) {
        var wide: [windows_path_max_wide]u16 = undefined;
        const len = windows_temp.GetTempPathW(wide.len, &wide);
        if (len == 0 or len >= wide.len) return error.TempDirUnavailable;
        const path = try std.unicode.utf16LeToUtf8Alloc(alloc, wide[0..len]);
        defer alloc.free(path);
        return alloc.dupe(u8, std.mem.trimEnd(u8, path, "\\/"));
    }
    if (getenv("TMPDIR")) |dir| {
        if (dir.len != 0) return alloc.dupe(u8, dir);
    }
    return alloc.dupe(u8, "/tmp");
}

const windows_temp = if (builtin.target.os.tag != .windows) struct {} else struct {
    extern "kernel32" fn GetTempPathW(buffer_length: u32, buffer: [*]u16) callconv(.winapi) u32;
};

pub fn e2eFailIfDurableMutationAttempted() void {
    const enabled = getenv("FX_TEST_FAIL_ON_DURABLE_MUTATION") orelse return;
    if (!std.mem.eql(u8, enabled, "1")) return;
    std.process.exit(86);
}

pub fn environMap() ?*const std.process.Environ.Map {
    return global_environ;
}

pub const CloneEnvironMapError = std.mem.Allocator.Error ||
    std.process.Environ.CreateMapError ||
    error{EnvironmentUnavailable};

pub fn cloneEnvironMap(
    alloc: std.mem.Allocator,
) CloneEnvironMapError!std.process.Environ.Map {
    if (global_environ) |map| return map.clone(alloc);
    if (global_environ_block) |block| {
        return std.process.Environ.createMap(.{ .block = block }, alloc);
    }
    if (global_raw_environ) |raw| return mapFromRaw(alloc, raw);
    if (global_libc_environ) return mapFromRaw(alloc, liveLibcEnviron() orelse return error.EnvironmentUnavailable);
    if (comptime builtin.is_test) return std.process.Environ.createMap(std.testing.environ, alloc);
    return error.EnvironmentUnavailable;
}

/// A copy of `raw`, owned by the caller.
fn mapFromRaw(alloc: std.mem.Allocator, raw: RawEnviron) CloneEnvironMapError!std.process.Environ.Map {
    var len: usize = 0;
    while (raw[len] != null) : (len += 1) {}
    const entries: []const [*:0]const u8 = @ptrCast(raw[0..len]);
    var map = std.process.Environ.Map.init(alloc);
    errdefer map.deinit();
    // Windows keeps a per-drive current directory in the environment block as
    // `=C:=C:\dir`. Its first character is the separator, so the POSIX block
    // reader would hand `put` an empty key and trip its assert. Those entries
    // are not variables a child should inherit by name, so they are skipped.
    try putEntries(&map, entries);
    return map;
}

fn putEntries(map: *std.process.Environ.Map, entries: []const [*:0]const u8) std.mem.Allocator.Error!void {
    for (entries) |entry| {
        var key_end: usize = 0;
        while (entry[key_end] != 0 and entry[key_end] != '=') : (key_end += 1) {}
        if (key_end == 0 or entry[key_end] == 0) continue;
        var value_end = key_end + 1;
        while (entry[value_end] != 0) : (value_end += 1) {}
        map.put(entry[0..key_end], entry[key_end + 1 .. value_end]) catch |err| return err;
    }
}

fn getenvFromBlock(block: std.process.Environ.Block, key: []const u8) ?[]const u8 {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .freestanding or builtin.target.os.tag == .other) {
        return null;
    }
    if (comptime (builtin.target.os.tag == .wasi or builtin.target.os.tag == .emscripten) and !builtin.link_libc) {
        return null;
    }

    const view = block.view();
    for (view.slice) |entry_z| {
        const entry = std.mem.sliceTo(entry_z, 0);
        if (entry.len <= key.len or entry[key.len] != '=') continue;
        if (std.mem.eql(u8, entry[0..key.len], key)) return entry[key.len + 1 ..];
    }
    return null;
}

fn getenvFromRaw(raw: RawEnviron, key: []const u8) ?[]const u8 {
    @setRuntimeSafety(false);
    var i: usize = 0;
    while (raw[i]) |entry_z| : (i += 1) {
        const entry = std.mem.sliceTo(entry_z, 0);
        if (entry.len <= key.len or entry[key.len] != '=') continue;
        if (std.mem.eql(u8, entry[0..key.len], key)) return entry[key.len + 1 ..];
    }
    return null;
}

fn getenvFromLibc(key: []const u8) ?[]const u8 {
    if (comptime !builtin.link_libc) return null;
    if (key.len >= 128) return null;

    var key_buf: [128]u8 = undefined;
    @memcpy(key_buf[0..key.len], key);
    key_buf[key.len] = 0;
    const value_z = std.c.getenv(key_buf[0..key.len :0].ptr) orelse return null;
    return std.mem.sliceTo(value_z, 0);
}

pub var test_after_reader_init: if (builtin.is_test) ?*const fn (*std.Io.File.Reader) void else void =
    if (builtin.is_test) null else {};

/// Bytes that `readFileToEnd` asks for in one step, which is also the size of
/// its file reader's buffer.
const read_chunk_bytes: usize = 8192;

/// Reads all of `file` into memory, owned by `alloc`. A file of `max_bytes` or
/// more bytes is `error.StreamTooLong`.
pub fn readFileToEnd(alloc: std.mem.Allocator, file: *std.Io.File, max_bytes: usize) ![]u8 {
    var reader_err: ?anyerror = null;
    return readFileToEndWithReaderErr(alloc, file, max_bytes, &reader_err);
}

/// `readFileToEnd`, except that a read a cancel ended fails with `error.Canceled`, not `error.ReadFailed`.
pub fn readFileToEndPassingCancel(alloc: std.mem.Allocator, file: *std.Io.File, max_bytes: usize) ![]u8 {
    var reader_err: ?anyerror = null;
    return readFileToEndWithReaderErr(alloc, file, max_bytes, &reader_err) catch |err| {
        if (err == error.ReadFailed) if (reader_err) |read_err| if (read_err == error.Canceled) return error.Canceled;
        return err;
    };
}

/// `readFileToEnd`, and on `error.ReadFailed` it stores the file reader's own
/// error in `reader_err`. A failed read reports only `ReadFailed`, so a caller
/// that tells a revoked terminal from a read error needs the stored one.
pub fn readFileToEndWithReaderErr(
    alloc: std.mem.Allocator,
    file: *std.Io.File,
    max_bytes: usize,
    reader_err: *?anyerror,
) ![]u8 {
    const zio = getIo();
    var read_buf: [read_chunk_bytes]u8 = undefined;
    var r = file.reader(zio, &read_buf);
    // The reader's buffer, `read_buf`, keeps file bytes past the last step, and a file can hold a
    // secret, such as a saved login. A test hook may give the reader a buffer of its own to look at.
    defer std.crypto.secureZero(u8, r.interface.buffer);
    if (comptime builtin.is_test) {
        if (test_after_reader_init) |hook| hook(&r);
    }
    // A file of exactly `max_bytes` is too long. The loop reads with
    // `readSliceShort`, not `appendRemaining`: that one sends through
    // `Writer.Allocating.sendFile`, which keeps one `stat` size and overflows
    // `size - pos` when the file grows during the read. A short step means the
    // stream ended, so the loop stops there.
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(alloc);
    while (true) {
        const remaining = max_bytes - content.items.len;
        if (remaining == 0) return error.StreamTooLong;
        const grow_by = @min(remaining, read_chunk_bytes);
        try content.ensureUnusedCapacity(alloc, grow_by);
        const dest = content.unusedCapacitySlice()[0..grow_by];
        const n = r.interface.readSliceShort(dest) catch |err| {
            reader_err.* = r.err;
            return err;
        };
        content.items.len += n;
        if (n < grow_by) break;
    }
    return content.toOwnedSlice(alloc);
}

pub fn readFileToEndZ(alloc: std.mem.Allocator, file: *std.Io.File, max_bytes: usize) ![:0]u8 {
    const data = try readFileToEnd(alloc, file, max_bytes);
    errdefer alloc.free(data);
    const result = try alloc.realloc(data, data.len + 1);
    result[data.len] = 0;
    return result[0..data.len :0];
}

/// What reading a file at a path found. `unreadable` covers a failed open or
/// read, and any path that is not a regular file, such as a FIFO, a device, or
/// a directory.
pub const FileRead = union(enum) {
    missing,
    unreadable,
    too_large,
    bytes: []const u8,
};

/// Reads the regular file at the absolute `path`, up to `max_bytes`, and returns
/// its bytes in `alloc`. A file of exactly `max_bytes` is too large, as with
/// `readFileToEnd`. The open is `openExistingReadOnlyRegularFile`, which refuses
/// a FIFO or another special file before it opens the path, and checks the
/// opened file again. A symbolic link is followed, as the crash and shutdown
/// readers did before. An allocation failure reads as unreadable.
pub fn readRegularFile(alloc: std.mem.Allocator, path: []const u8, max_bytes: usize) FileRead {
    var file = openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), path, .follow) catch |err| return switch (err) {
        error.FileNotFound => .missing,
        else => .unreadable,
    };
    defer file.close(getIo());
    const bytes = readFileToEnd(alloc, &file, max_bytes) catch |err| return switch (err) {
        error.StreamTooLong => .too_large,
        else => .unreadable,
    };
    return .{ .bytes = bytes };
}

// Called from hundreds of sites; one out-of-line copy keeps each call small.
pub noinline fn milliTimestamp() i64 {
    const ts = std.Io.Timestamp.now(getIo(), .real);
    return @intCast(@divFloor(ts.nanoseconds, 1_000_000));
}

pub noinline fn nanoTimestamp() i128 {
    const ts = std.Io.Timestamp.now(getIo(), .real);
    return @intCast(ts.nanoseconds);
}

/// A file time in milliseconds on the real clock, held at the ends of `i64`.
/// A file system can report any time, also one whose milliseconds do not fit
/// an `i64`, so a time far in the past stays the oldest and one far in the
/// future stays the newest when files are sorted by it (R3.1).
pub fn fileTimeMs(time: std.Io.Timestamp) i64 {
    const ms = @divFloor(time.nanoseconds, std.time.ns_per_ms);
    return std.math.cast(i64, ms) orelse if (ms < 0) std.math.minInt(i64) else std.math.maxInt(i64);
}

test "a file time holds at the ends of i64 on both sides" {
    const at = struct {
        fn ns(value: i96) std.Io.Timestamp {
            return .{ .nanoseconds = value };
        }
    };
    try std.testing.expectEqual(@as(i64, 0), fileTimeMs(at.ns(0)));
    try std.testing.expectEqual(@as(i64, 1_800_000_000_000), fileTimeMs(at.ns(1_800_000_000_000 * std.time.ns_per_ms + 999_999)));
    try std.testing.expectEqual(@as(i64, -1), fileTimeMs(at.ns(-1)));
    const far_ns = @as(i96, 10_000_000_000_000_000) * std.time.ns_per_s;
    try std.testing.expectEqual(std.math.maxInt(i64), fileTimeMs(at.ns(far_ns)));
    try std.testing.expectEqual(std.math.minInt(i64), fileTimeMs(at.ns(-far_ns)));
    try std.testing.expectEqual(std.math.maxInt(i64), fileTimeMs(at.ns(std.math.maxInt(i96))));
    try std.testing.expectEqual(std.math.minInt(i64), fileTimeMs(at.ns(std.math.minInt(i96))));
}

/// The deadline `duration_ms` after `now_ms`, held at the largest time
/// instead of overflowing.
pub fn addMillis(now_ms: i64, duration_ms: i64) i64 {
    return std.math.add(i64, now_ms, duration_ms) catch std.math.maxInt(i64);
}

/// How long before `now_ms`, on the real clock, a file was last changed at
/// `modified`, in milliseconds, held at the ends of `i64`. A file system can
/// report any time, also one whose milliseconds do not fit an `i64`, so the
/// difference is taken in nanoseconds, where it always fits (R3.1). A time
/// after `now_ms` gives a negative age.
pub fn fileAgeMs(now_ms: i64, modified: std.Io.Timestamp) i64 {
    const age_ns = @as(i128, now_ms) * std.time.ns_per_ms - modified.nanoseconds;
    const age_ms = @divFloor(age_ns, std.time.ns_per_ms);
    return std.math.cast(i64, age_ms) orelse if (age_ms < 0) std.math.minInt(i64) else std.math.maxInt(i64);
}

test "a file's age holds at the ends of i64 for any time the file system gives" {
    const now_ms: i64 = 1_800_000_000_000;
    const at = struct {
        fn ns(value: i96) std.Io.Timestamp {
            return .{ .nanoseconds = value };
        }
    };
    try std.testing.expectEqual(@as(i64, 0), fileAgeMs(now_ms, at.ns(@as(i96, now_ms) * std.time.ns_per_ms)));
    try std.testing.expectEqual(@as(i64, 60_000), fileAgeMs(now_ms, at.ns(@as(i96, now_ms - 60_000) * std.time.ns_per_ms)));
    try std.testing.expectEqual(@as(i64, -1), fileAgeMs(now_ms, at.ns(@as(i96, now_ms) * std.time.ns_per_ms + 1)));
    try std.testing.expectEqual(now_ms, fileAgeMs(now_ms, at.ns(0)));
    const far_ns = @as(i96, 10_000_000_000_000_000) * std.time.ns_per_s;
    try std.testing.expectEqual(std.math.minInt(i64), fileAgeMs(now_ms, at.ns(far_ns)));
    try std.testing.expectEqual(std.math.maxInt(i64), fileAgeMs(now_ms, at.ns(-far_ns)));
    try std.testing.expectEqual(std.math.minInt(i64), fileAgeMs(std.math.minInt(i64), at.ns(std.math.maxInt(i96))));
    try std.testing.expectEqual(std.math.maxInt(i64), fileAgeMs(std.math.maxInt(i64), at.ns(std.math.minInt(i96))));
}

/// Milliseconds on the awake clock, which every process on the machine shares
/// and which stops while the machine sleeps (mach uptime on macOS). For
/// timeouts one process sets and another reads.
pub fn awakeMilliTimestamp() i64 {
    const ts = std.Io.Timestamp.now(getIo(), .awake);
    return @intCast(@divFloor(ts.nanoseconds, 1_000_000));
}

/// How long a closer waits for a lock before it skips what it holds, so fx's
/// close path always reaches its exit (`session_adapter.closeOpenTurns`,
/// `request_recovery.closeActive`).
pub const close_wait_ms: u64 = 1_000;

/// Tries `mutex` until `ms` milliseconds have passed on the awake clock, polling
/// about every 5 ms, and reports whether it got the lock. The bound is that
/// clock, not a count of polls: a sleep that runs long only makes the next
/// check come later, and a sleep that fails only makes the next try come sooner.
pub fn lockWithin(mutex: *std.Io.Mutex, ms: u64) bool {
    const started_ms = awakeMilliTimestamp();
    const budget_ms: i64 = @intCast(ms);
    while (!mutex.tryLock()) {
        if (awakeMilliTimestamp() - started_ms >= budget_ms) return false;
        // Dropped on purpose: the clock check above ends the wait, so a failed
        // sleep cannot stretch it (RULES R3.1).
        getIo().sleep(.fromNanoseconds(5 * std.time.ns_per_ms), .awake) catch {};
    }
    return true;
}

/// Nanoseconds on the awake clock. A wall-clock step (NTP, a manual change)
/// must not stretch or shorten a busy wait, so the writer measures its wait
/// against this monotonic source.
pub fn awakeNanoTimestamp() i128 {
    const ts = std.Io.Timestamp.now(getIo(), .awake);
    return @intCast(ts.nanoseconds);
}

pub fn writeFileAtomic(alloc: std.mem.Allocator, path: []const u8, text: []const u8) !void {
    e2eFailIfDurableMutationAttempted();
    const maybe_existing_permissions = existingFilePermissions(path);
    if (maybe_existing_permissions) |existing_permissions| {
        if (deniesWrites(existing_permissions)) return error.AccessDenied;
    }
    const permissions = maybe_existing_permissions orelse .default_file;
    const temp_path = try alloc.print("{s}.tmp.{d}", .{ path, nanoTimestamp() });
    defer alloc.free(temp_path);

    var cleanup_temp = true;
    defer if (cleanup_temp) std.Io.Dir.deleteFileAbsolute(getIo(), temp_path) catch {};

    {
        var file = try std.Io.Dir.createFileAbsolute(getIo(), temp_path, .{ .truncate = true, .permissions = permissions });
        defer file.close(getIo());
        try file.writeStreamingAll(getIo(), text);
        try file.sync(getIo());
    }

    try std.Io.Dir.renameAbsolute(temp_path, path, getIo());
    cleanup_temp = false;
}

const private_dir_permissions = permissionsForMode(0o700);
const private_file_permissions = permissionsForMode(0o600);

pub const VerifiedDir = struct {
    dir: std.Io.Dir,

    pub fn close(self: *VerifiedDir) void {
        self.dir.close(getIo());
        self.* = undefined;
    }
};

fn defaultSyncFile(_: ?*anyopaque, file: std.Io.File) anyerror!void {
    try file.sync(getIo());
}

fn defaultSyncDir(_: ?*anyopaque, dir: std.Io.Dir) anyerror!void {
    try syncVerifiedDir(dir);
}

pub const DurableOps = struct {
    ctx: ?*anyopaque = null,
    sync_file: *const fn (?*anyopaque, std.Io.File) anyerror!void = defaultSyncFile,
    sync_dir: *const fn (?*anyopaque, std.Io.Dir) anyerror!void = defaultSyncDir,
    /// When set, a replace that fails before its rename also records the
    /// error that stopped it, which `DurableReplacePreRenameFailed` omits.
    pre_rename_cause: ?*?anyerror = null,
};

fn defaultTryLock(_: ?*anyopaque, file: std.Io.File) anyerror!bool {
    return file.tryLock(getIo(), .exclusive);
}

fn defaultLockNow(_: ?*anyopaque) i64 {
    return milliTimestamp();
}

fn defaultLockSleep(_: ?*anyopaque, millis: u64) void {
    sleep(lockSleepNanos(millis));
}

fn lockSleepNanos(millis: u64) u64 {
    return millis *| std.time.ns_per_ms;
}

test "a lock sleep of the largest millisecond count saturates instead of overflowing" {
    try std.testing.expectEqual(std.math.maxInt(u64), lockSleepNanos(std.math.maxInt(u64)));
}

pub const LockOps = struct {
    ctx: ?*anyopaque = null,
    try_lock: *const fn (?*anyopaque, std.Io.File) anyerror!bool = defaultTryLock,
    now_ms: *const fn (?*anyopaque) i64 = defaultLockNow,
    sleep_ms: *const fn (?*anyopaque, u64) void = defaultLockSleep,
};
pub const TimedAdvisoryLock = struct {
    file: std.Io.File,

    pub fn release(self: *TimedAdvisoryLock) void {
        self.file.unlock(getIo());
        self.file.close(getIo());
        self.* = undefined;
    }
};

fn validateRelativeLeaf(name: []const u8) !void {
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) {
        return error.DurablePathUnsafe;
    }
    if (std.mem.findAny(u8, name, "/\\") != null) return error.DurablePathUnsafe;
}

fn verifyPrivateRegularFile(file: std.Io.File) !void {
    const stat = try file.stat(getIo());
    if (!isSingleLinkRegularFile(stat.kind, stat.nlink)) return error.DurablePathUnsafe;
    if (comptime modeIsEnforced) {
        if (stat.permissions.toMode() & 0o777 != 0o600) return error.PrivateStatePermissionsUnsupported;
    }
}

/// The mode-independent half of `verifyPrivateRegularFile`: the entry is a
/// regular file with a single link. Platforms without POSIX modes check only
/// this, because a mode they cannot set is not evidence of a restriction.
fn verifyPrivateRegularFilePath(file: std.Io.File) !void {
    const stat = try file.stat(getIo());
    if (!isSingleLinkRegularFile(stat.kind, stat.nlink)) return error.DurablePathUnsafe;
}

fn verifyPrivateDirectory(dir: std.Io.Dir) !void {
    const stat = try dir.stat(getIo());
    if (stat.kind != .directory) return error.DurablePathUnsafe;
    if (comptime modeIsEnforced) {
        if (stat.permissions.toMode() & 0o777 != 0o700) return error.PrivateStatePermissionsUnsupported;
    }
}

/// The handle must come from an `openDir` that requested iteration. Linux returns an
/// `O_PATH` descriptor otherwise, and `fsync` rejects those with `EBADF`.
///
/// On Windows this is a no-op: `windowsFlushDirectory` returns without asking
/// the volume to flush the directory's name entry. See that function's comment
/// for why Windows offers no usable directory-sync call here. Callers pair this
/// with the file's own sync before the rename, so file data is durable; the
/// one thing left unflushed is the directory entry, which is a platform
/// limitation rather than a reported failure.
pub fn syncVerifiedDir(dir: std.Io.Dir) !void {
    if (comptime builtin.target.os.tag == .windows) return windowsFlushDirectory(dir.handle);
    while (true) {
        const rc = std.c.fsync(dir.handle);
        if (rc == 0) return;
        switch (std.c.errno(rc)) {
            .INTR => continue,
            .INVAL, .OPNOTSUPP => return error.OperationUnsupported,
            .NOSPC => return error.NoSpaceLeft,
            .DQUOT => return error.DiskQuota,
            .ROFS => return error.ReadOnlyFileSystem,
            else => return error.DirectorySyncFailed,
        }
    }
}

/// Windows has no directory-sync call fx can use, so this reports that there
/// is nothing left to ask and the state stays as durable as the platform
/// allows.
///
/// POSIX makes a rename or a create durable by syncing the directory, and fx
/// pairs every durable write with this call. Windows offers no equivalent:
/// `FlushFileBuffers` and the `NtFlushBuffersFile` it wraps both answer
/// `STATUS_ACCESS_DENIED` for a directory handle, because a directory opened
/// for backup semantics is not open for writing and the flush would have to
/// update its timestamps. `zig build probe-dir-sync` confirms that the
/// directory handle `openDir` returns cannot be flushed on Windows 11.
///
/// The file's own data is flushed by the caller before the rename, so what
/// remains unflushed is the name entry in the directory. Refusing here would
/// fail every durable write on the platform, which is worse than a name entry
/// that the volume may still be holding when the power goes out.
fn windowsFlushDirectory(handle: std.posix.fd_t) !void {
    _ = handle;
}

fn openOrCreateVerifiedPrivateChild(parent: std.Io.Dir, name: []const u8) !VerifiedDir {
    e2eFailIfDurableMutationAttempted();
    try validateRelativeLeaf(name);
    const zio = getIo();

    var created = false;
    var dir = parent.openDir(zio, name, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.FileNotFound => blk: {
            parent.createDir(zio, name, private_dir_permissions) catch |create_err| switch (create_err) {
                error.PathAlreadyExists => {},
                else => return create_err,
            };
            created = true;
            break :blk try parent.openDir(zio, name, .{
                .iterate = true,
                .follow_symlinks = false,
            });
        },
        error.SymLinkLoop, error.NotDir => return error.DurablePathUnsafe,
        else => return err,
    };
    errdefer dir.close(zio);

    if (comptime modeIsEnforced) {
        setPermissions(dir, private_dir_permissions) catch return error.PrivateStatePermissionsUnsupported;
    }
    try verifyPrivateDirectory(dir);
    if (comptime builtin.target.os.tag != .windows) {
        if (created) try syncVerifiedDir(parent);
    }
    return .{ .dir = dir };
}

/// Opens an existing private folder, checked as
/// `openOrCreateVerifiedPrivateDir` checks it, without creating it: null
/// when it is missing.
pub fn openVerifiedPrivateDirIfPresent(parent: *VerifiedDir, name: []const u8) !?VerifiedDir {
    try validateRelativeLeaf(name);
    var dir = parent.dir.openDir(getIo(), name, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.SymLinkLoop, error.NotDir => return error.DurablePathUnsafe,
        else => return err,
    };
    errdefer dir.close(getIo());
    try verifyPrivateDirectory(dir);
    return .{ .dir = dir };
}

/// Opens an existing folder that need not be private: a real folder, never
/// through a symlink, whatever its mode, as an old release left a profile's
/// folders readable by others. Null when it is missing.
pub fn openRealDirIfPresent(parent: *VerifiedDir, name: []const u8) !?VerifiedDir {
    try validateRelativeLeaf(name);
    var dir = parent.dir.openDir(getIo(), name, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.SymLinkLoop, error.NotDir => return error.DurablePathUnsafe,
        else => return err,
    };
    errdefer dir.close(getIo());
    if ((try dir.stat(getIo())).kind != .directory) return error.DurablePathUnsafe;
    return .{ .dir = dir };
}

pub fn openOrCreateVerifiedPrivateDir(parent: *VerifiedDir, name: []const u8) !VerifiedDir {
    return openOrCreateVerifiedPrivateChild(parent.dir, name);
}

pub fn openOrCreateVerifiedPrivateDirFromDir(parent: std.Io.Dir, name: []const u8) !VerifiedDir {
    return openOrCreateVerifiedPrivateChild(parent, name);
}

fn validateReplaceTarget(dir: std.Io.Dir, name: []const u8) !void {
    const stat = dir.statFile(getIo(), name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        error.SymLinkLoop, error.NotDir => return error.DurablePathUnsafe,
        else => return err,
    };
    if (!isSingleLinkRegularFile(stat.kind, stat.nlink)) return error.DurablePathUnsafe;
    if (deniesWrites(stat.permissions)) return error.AccessDenied;
}

fn cleanupVerifiedTemp(dir: std.Io.Dir, name: []const u8) void {
    const stat = dir.statFile(getIo(), name, .{ .follow_symlinks = false }) catch return;
    if (!isSingleLinkRegularFile(stat.kind, stat.nlink)) return;
    dir.deleteFile(getIo(), name) catch {};
}

pub fn durableReplaceVerified(
    alloc: std.mem.Allocator,
    dir: *VerifiedDir,
    name: []const u8,
    bytes: []const u8,
) !void {
    return durableReplaceVerifiedWithOps(alloc, dir, name, bytes, .{});
}

fn preRenameFailed(ops: DurableOps, cause: anyerror) error{DurableReplacePreRenameFailed} {
    if (ops.pre_rename_cause) |slot| slot.* = cause;
    return error.DurableReplacePreRenameFailed;
}

/// The errors a durable write may report.
///
/// Every platform reports the same set so a caller can switch on one list. The
/// permission variants are only produced where a POSIX mode is enforced, but
/// naming them everywhere keeps the contract stable: a Windows caller still
/// compiles the arm it will never take.
pub const DurableError = error{
    OutOfMemory,
    AccessDenied,
    PermissionDenied,
    FileNotFound,
    NotDir,
    SymLinkLoop,
    NameTooLong,
    BadPathName,
    InputOutput,
    NoSpaceLeft,
    ReadOnlyFileSystem,
    FileTooBig,
    DeviceBusy,
    FileBusy,
    Unseekable,
    NotOpenForWriting,
    PrivateStatePermissionsUnsupported,
    DurablePathUnsafe,
    DurableReplacePostRenameFailed,
    DurableReplacePreRenameFailed,
    Unexpected,
};

pub fn durableReplaceVerifiedWithOps(
    alloc: std.mem.Allocator,
    dir: *VerifiedDir,
    name: []const u8,
    bytes: []const u8,
    ops: DurableOps,
) !void {
    e2eFailIfDurableMutationAttempted();
    try validateRelativeLeaf(name);
    validateReplaceTarget(dir.dir, name) catch |err| switch (err) {
        error.DurablePathUnsafe, error.AccessDenied => return err,
        else => return preRenameFailed(ops, err),
    };

    var random_bytes: [16]u8 = undefined;
    getIo().random(&random_bytes);
    const suffix = std.fmt.bytesToHex(random_bytes, .lower);
    const temp_name = try alloc.print(".{s}.tmp.{s}", .{ name, suffix });
    defer alloc.free(temp_name);

    var temp_exists = false;
    defer if (temp_exists) cleanupVerifiedTemp(dir.dir, temp_name);

    var file = dir.dir.createFile(getIo(), temp_name, .{
        .read = true,
        .truncate = false,
        .exclusive = true,
        .permissions = private_file_permissions,
        .resolve_beneath = true,
    }) catch |err| return preRenameFailed(ops, err);
    temp_exists = true;
    defer file.close(getIo());

    if (comptime modeIsEnforced) {
        setPermissions(file, private_file_permissions) catch return error.PrivateStatePermissionsUnsupported;
    }
    if (comptime modeIsEnforced) {
        verifyPrivateRegularFile(file) catch |err| switch (err) {
            error.DurablePathUnsafe, error.PrivateStatePermissionsUnsupported => return err,
            else => return preRenameFailed(ops, err),
        };
    } else {
        // Windows cannot mark a file `0600`, so the mode half of this check has
        // no member there and only the path check runs.
        verifyPrivateRegularFilePath(file) catch |err| return preRenameFailed(ops, err);
    }
    file.writeStreamingAll(getIo(), bytes) catch |err| return preRenameFailed(ops, err);
    ops.sync_file(ops.ctx, file) catch |err| return preRenameFailed(ops, err);
    dir.dir.rename(temp_name, dir.dir, name, getIo()) catch |err| return preRenameFailed(ops, err);
    temp_exists = false;

    // The file was just created and renamed into place, so this only confirms it
    // landed as a single regular file. On Windows, asking without following sets
    // `OPEN_REPARSE_POINT`, and any later query on such a handle fails with
    // `STATUS_REPARSE_POINT_NOT_RESOLVED`, which would report a successful write
    // as an indeterminate one.
    const final_stat = dir.dir.statFile(getIo(), name, .{ .follow_symlinks = !modeIsEnforced }) catch {
        return error.DurableReplacePostRenameFailed;
    };
    if (final_stat.kind != .file) {
        return error.DurableReplacePostRenameFailed;
    }
    // A POSIX filesystem reports links this way, and a count other than one there
    // means the name is shared with something fx does not control. Windows has no
    // equivalent guarantee for a freshly renamed file, so the check is limited to
    // the platforms where it means what it says.
    if (comptime modeIsEnforced) {
        if (!isSingleLinkRegularFile(final_stat.kind, final_stat.nlink)) return error.DurableReplacePostRenameFailed;
    }
    if (comptime modeIsEnforced) {
        if (final_stat.permissions.toMode() & 0o777 != 0o600) return error.DurableReplacePostRenameFailed;
    }
    // A directory sync is what makes a rename durable on a POSIX filesystem.
    // Windows cannot sync a directory handle at all, which is a platform limit
    // rather than a failed write, so that one answer is not a failure here.
    ops.sync_dir(ops.ctx, dir.dir) catch |err| switch (err) {
        error.OperationUnsupported => {},
        else => return error.DurableReplacePostRenameFailed,
    };
}

/// What an existing lock file's mode must be. A missing one is always
/// created private.
const LockFileMode = enum {
    /// 0600, as fx makes every lock file.
    private,
    /// Writable by its owner only, readable by anyone: a lock an older fx
    /// release left readable by others.
    owner_writable,
};

/// The group and other write bits.
const others_write_bits = 0o022;

/// Whether a group or other write bit is set: the one rule for state an
/// older fx release left readable by others, which fx reads only while no
/// one else can change it (D61 in `tests/tla/session_manager/system-design.md`).
/// Windows has no mode bits to leak, so it never reports one.
pub fn othersCanWrite(permissions: std.Io.File.Permissions) bool {
    if (comptime modeIsEnforced) return permissions.toMode() & 0o022 != 0;
    return false;
}

/// A regular file only its owner can write, though others may read it.
fn verifyOwnerWritableRegularFile(file: std.Io.File) !void {
    const stat = try file.stat(getIo());
    if (!isSingleLinkRegularFile(stat.kind, stat.nlink)) return error.DurablePathUnsafe;
    if (othersCanWrite(stat.permissions)) return error.PrivateStatePermissionsUnsupported;
}

fn openOrCreatePrivateLockFile(dir: *VerifiedDir, name: []const u8, existing: LockFileMode) !std.Io.File {
    try validateRelativeLeaf(name);
    const zio = getIo();

    var file = dir.dir.openFile(zio, name, .{
        .mode = .read_write,
        .allow_directory = false,
        .follow_symlinks = false,
        .resolve_beneath = true,
    }) catch |err| switch (err) {
        error.FileNotFound => blk: {
            const created = dir.dir.createFile(zio, name, .{
                .read = true,
                .truncate = false,
                .exclusive = true,
                .permissions = private_file_permissions,
                .resolve_beneath = true,
            }) catch |create_err| switch (create_err) {
                error.PathAlreadyExists => break :blk try dir.dir.openFile(zio, name, .{
                    .mode = .read_write,
                    .allow_directory = false,
                    .follow_symlinks = false,
                    .resolve_beneath = true,
                }),
                else => return create_err,
            };
            if (comptime modeIsEnforced) {
                setPermissions(created, private_file_permissions) catch {
                    created.close(zio);
                    return error.PrivateStatePermissionsUnsupported;
                };
            }
            syncVerifiedDir(dir.dir) catch {
                created.close(zio);
                return error.DirectorySyncFailed;
            };
            break :blk created;
        },
        error.SymLinkLoop, error.IsDir, error.NotDir => return error.DurablePathUnsafe,
        else => return err,
    };
    errdefer file.close(zio);
    switch (existing) {
        .private => try verifyPrivateRegularFile(file),
        .owner_writable => try verifyOwnerWritableRegularFile(file),
    }
    return file;
}

pub fn acquireTimedAdvisoryLock(
    dir: *VerifiedDir,
    name: []const u8,
    deadline_ms: u64,
) !TimedAdvisoryLock {
    return acquireTimedAdvisoryLockControlled(dir, name, deadline_ms, null, .{});
}

/// `acquireTimedAdvisoryLock` on a lock file an older fx release made,
/// which may be readable by others, as such a release left its session
/// folders (D61 in `tests/tla/session_manager/system-design.md`). The file
/// keeps its mode; one others can write is refused.
pub fn acquireTimedAdvisoryLockOnOlderFile(
    dir: *VerifiedDir,
    name: []const u8,
    deadline_ms: u64,
) !TimedAdvisoryLock {
    return acquireTimedAdvisoryLockFile(dir, name, deadline_ms, null, .{}, .owner_writable);
}

pub fn acquireTimedAdvisoryLockWithOps(
    dir: *VerifiedDir,
    name: []const u8,
    deadline_ms: u64,
    ops: LockOps,
) !TimedAdvisoryLock {
    return acquireTimedAdvisoryLockControlled(dir, name, deadline_ms, null, ops);
}

pub fn acquireTimedAdvisoryLockCancellable(
    dir: *VerifiedDir,
    name: []const u8,
    deadline_ms: u64,
    cancel_flag: *const std.atomic.Value(bool),
) !TimedAdvisoryLock {
    return acquireTimedAdvisoryLockControlled(
        dir,
        name,
        deadline_ms,
        cancel_flag,
        .{},
    );
}

pub fn acquireTimedAdvisoryLockCancellableWithOps(
    dir: *VerifiedDir,
    name: []const u8,
    deadline_ms: u64,
    cancel_flag: *const std.atomic.Value(bool),
    ops: LockOps,
) !TimedAdvisoryLock {
    return acquireTimedAdvisoryLockControlled(
        dir,
        name,
        deadline_ms,
        cancel_flag,
        ops,
    );
}

fn acquireTimedAdvisoryLockControlled(
    dir: *VerifiedDir,
    name: []const u8,
    deadline_ms: u64,
    cancel_flag: ?*const std.atomic.Value(bool),
    ops: LockOps,
) !TimedAdvisoryLock {
    return acquireTimedAdvisoryLockFile(dir, name, deadline_ms, cancel_flag, ops, .private);
}

fn acquireTimedAdvisoryLockFile(
    dir: *VerifiedDir,
    name: []const u8,
    deadline_ms: u64,
    cancel_flag: ?*const std.atomic.Value(bool),
    ops: LockOps,
    existing: LockFileMode,
) !TimedAdvisoryLock {
    const file = try openOrCreatePrivateLockFile(dir, name, existing);
    errdefer file.close(getIo());

    const started = ops.now_ms(ops.ctx);
    const deadline: i64 = started + @as(i64, @intCast(deadline_ms));
    while (true) {
        if (cancel_flag) |flag| {
            if (flag.load(.acquire)) return error.Cancelled;
        }
        const locked = ops.try_lock(ops.ctx, file) catch |err| switch (err) {
            error.FileLocksUnsupported => return error.LockUnsupported,
            else => return err,
        };
        if (locked) return .{ .file = file };
        if (ops.now_ms(ops.ctx) >= deadline) return error.LockBusy;
        if (builtin.is_test) noteLockSleep();
        ops.sleep_ms(ops.ctx, @min(@as(u64, 10), deadline_ms));
    }
}

/// Test only: how many times a timed lock wait went to sleep because another holder had the lock.
var lock_sleeps: if (builtin.is_test) std.atomic.Value(u32) else void = if (builtin.is_test) .init(0) else {};

fn noteLockSleep() void {
    _ = lock_sleeps.fetchAdd(1, .acq_rel);
    getIo().futexWake(u32, &lock_sleeps.raw, std.math.maxInt(u32));
}

/// Test only: how many times a timed lock wait went to sleep, for `lockSleptSince`.
pub fn lockSleeps() u32 {
    if (!builtin.is_test) @compileError("lockSleeps is for tests");
    return lock_sleeps.load(.acquire);
}

/// Test only: waits until a timed lock wait went to sleep after `lockSleeps` was `count`, at most `limit_ms`; whether
/// one did.
pub fn lockSleptSince(count: u32, limit_ms: i64) bool {
    if (!builtin.is_test) @compileError("lockSleptSince is for tests");
    const deadline = milliTimestamp() + limit_ms;
    while (true) {
        const now = lock_sleeps.load(.acquire);
        if (now != count) return true;
        const left = deadline - milliTimestamp();
        if (left <= 0) return false;
        // A timeout or a cancel only goes back to the check.
        getIo().futexWaitTimeout(u32, &lock_sleeps.raw, now, .{ .duration = .{ .raw = .fromMilliseconds(left), .clock = .awake } }) catch {};
    }
}

pub fn copyFileAtomic(alloc: std.mem.Allocator, source_path: []const u8, dest_path: []const u8) !void {
    const zio = getIo();
    var source = openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), source_path, .follow) catch |err| return switch (err) {
        error.DurablePathUnsafe => error.NotRegularFile,
        else => err,
    };
    defer source.close(zio);

    const stat = try source.stat(zio);
    if (existingFilePermissions(dest_path)) |existing_permissions| {
        if (deniesWrites(existing_permissions)) return error.AccessDenied;
    }

    const temp_path = try alloc.print("{s}.tmp.{d}", .{ dest_path, nanoTimestamp() });
    defer alloc.free(temp_path);

    var cleanup_temp = true;
    defer if (cleanup_temp) std.Io.Dir.deleteFileAbsolute(zio, temp_path) catch {};

    {
        var dest = try std.Io.Dir.createFileAbsolute(zio, temp_path, .{ .truncate = true, .permissions = stat.permissions });
        defer dest.close(zio);

        var read_buf: [8192]u8 = undefined;
        var reader = source.readerStreaming(zio, &read_buf);
        var transfer_buf: [64 * 1024]u8 = undefined;
        while (true) {
            const n = try reader.interface.readSliceShort(&transfer_buf);
            try dest.writeStreamingAll(zio, transfer_buf[0..n]);
            if (n < transfer_buf.len) break;
        }
        try dest.sync(zio);
    }

    try std.Io.Dir.renameAbsolute(temp_path, dest_path, zio);
    cleanup_temp = false;
}

fn existingFilePermissions(path: []const u8) ?std.Io.File.Permissions {
    const stat = std.Io.Dir.cwd().statFile(getIo(), path, .{}) catch return null;
    if (stat.kind != .file) return null;
    return stat.permissions;
}

/// Builds the permissions a new private directory or file is created with.
///
/// POSIX expresses this as a mode, so `0700` and `0600` keep other accounts
/// out. Windows has no mode: its `Permissions` is a `DWORD` of file attributes
/// whose only security-relevant bit is READONLY, and access is decided by the
/// ACL the new entry inherits from its parent. `default_dir` and
/// `default_file` therefore request nothing beyond that inherited ACL, and fx
/// must not claim a restriction it did not apply; `privateStateIsRestricted`
/// reports the difference to callers that verify it.
pub inline fn permissionsForMode(mode: u32) std.Io.File.Permissions {
    // `fromMode` takes the platform's own mode type: u16 on aarch64-macos,
    // u32 elsewhere. Narrow it at this one border rather than at every caller.
    if (comptime modeIsEnforced) return std.Io.File.Permissions.fromMode(@intCast(mode));
    return switch (mode & 0o040) {
        0 => .default_file,
        else => .default_dir,
    };
}

/// Whether this platform enforces the POSIX mode bits fx puts on its profile
/// state. Windows does not: its files carry an inherited ACL instead. Use this
/// to skip a mode check rather than converting one this platform cannot answer.
pub const modeIsEnforced = builtin.target.os.tag != .windows and builtin.target.os.tag != .wasi;

/// Whether the entry a permissions value describes refuses writes. POSIX reads
/// the mode's write bits. Windows reads the READONLY file attribute, which is
/// the only permission bit its `Permissions` carries.
///
/// This does not call `std.Io.File.Permissions.readOnly`. Zig 0.17.0's Windows
/// implementation of that method names `std.os.windows.FILE_ATTRIBUTE_READONLY`,
/// which the same release does not declare, so it fails to compile on Windows.
pub inline fn deniesWrites(permissions: std.Io.File.Permissions) bool {
    if (comptime modeIsEnforced) return permissions.readOnly();
    return @backingInt(permissions) & windows_readonly_attribute != 0;
}

/// The Windows READONLY file attribute, `0x1`. `std.os.windows` spells the file
/// attribute set as a packed struct rather than this constant, so fx names it.
const windows_readonly_attribute: u32 = 0x1;

/// A process id as a number, which every platform has even where `pid_t` does
/// not express one.
///
/// A POSIX `pid_t` is already a number, so this is the same value. A Windows
/// `pid_t` is an opaque handle whose pointer value is not the process id, so the
/// number has to come from `GetProcessId` or from the id a child reports. Code
/// that records, compares, or parses an id uses this type and `pidFromNumber`,
/// and only the platform edge converts to or from `pid_t`.
pub const ProcessId = u32;

/// The id number a `pid_t` carries.
///
/// POSIX widens its number. A Windows `pid_t` is an opaque handle, and fx's
/// Windows paths keep the id as a number from the moment a child reports it, so
/// the handle stores that number in its pointer value: `pidFromNumber` built
/// it that way, and this reads it back.
pub fn pidNumber(pid: std.posix.pid_t) ProcessId {
    if (comptime builtin.target.os.tag == .windows) return @truncate(@intFromPtr(pid));
    return @intCast(pid);
}

/// A signal a tracker or a command may send to a process tree, named the same
/// on every platform.
///
/// Windows has no signals: `std.c.SIG` there is a short `enum(u32)` of the C
/// runtime's own conditions, with no KILL, no STOP, and no CONT, and a process
/// is ended by `TerminateProcess` instead. fx's tree code needs three verbs on
/// every platform, so it names them here and each platform carries out the one
/// it has: POSIX sends the signal, and Windows terminates the process, which is
/// the whole meaning KILL has there. STOP and CONT have no Windows equivalent
/// (nothing can halt a process from outside it), so they do nothing, and the
/// caller's stop-then-kill ordering still ends the tree.
pub const Signal = enum {
    /// End the process now. `TerminateProcess` on Windows.
    kill,
    /// Halt the process so it can be resumed. Nothing on Windows.
    stop,
    /// Resume a halted process. Nothing on Windows.
    cont,
    /// Ask the process to end. `TerminateProcess` on Windows, which has no
    /// cooperative signal, so this is as final as `kill`.
    terminate,
    /// The terminal went away. `TerminateProcess` on Windows.
    hangup,
    /// The user asked the process to stop. `TerminateProcess` on Windows, which
    /// cannot deliver it as a keystroke's control character.
    interrupt,
    /// The user asked for a core image. `TerminateProcess` on Windows.
    quit,

    /// The `std.posix.SIG` this names on a platform that has one.
    pub fn posix(self: Signal) std.posix.SIG {
        if (comptime builtin.target.os.tag == .windows) unreachable;
        return switch (self) {
            .kill => .KILL,
            .stop => .STOP,
            .cont => .CONT,
            .terminate, .hangup, .interrupt, .quit => .TERM,
        };
    }
};

/// Reads a process id from text, for a caller that stored one as digits.
pub fn parseProcessId(text: []const u8) error{InvalidProcessId}!ProcessId {
    return std.fmt.parseInt(ProcessId, text, 10) catch error.InvalidProcessId;
}

/// The number that identifies this process.
pub fn currentProcessIdNumber() ProcessId {
    return @truncate(currentProcessIdRaw());
}

fn currentProcessIdRaw() u64 {
    if (comptime builtin.target.os.tag == .windows) {
        return @intCast(windows_process.GetCurrentProcessId());
    }
    if (comptime builtin.target.os.tag == .wasi) return 0;
    return @intCast(std.c.getpid());
}

/// Turns a process id number back into the platform's `pid_t`, for the calls
/// that take one.
///
/// POSIX passes the number through. Windows has no way to turn a process id into
/// a handle: the handle it accepts for process operations comes from a spawn or
/// from `OpenProcess`, so callers there use `killProcessNumber` instead of
/// building a `pid_t`.
pub fn pidFromNumber(number: ProcessId) std.posix.pid_t {
    if (comptime builtin.target.os.tag == .windows) {
        // An opaque handle cannot be produced from an id, and no caller on
        // Windows reaches this: the process operations take the number.
        return @ptrFromInt(@as(usize, number));
    }
    return @intCast(number);
}

/// Sends `signal` to a process by its id number.
///
/// Windows has no signals, so `kill`, `terminate`, and `stop` all end the
/// process with `TerminateProcess`, which is the only way to stop one there.
/// `cont` has nothing to resume and succeeds without doing anything.
pub fn signalProcessNumber(number: ProcessId, signal: Signal) error{ ProcessNotFound, AccessDenied, Unexpected }!void {
    if (comptime builtin.target.os.tag == .windows) {
        if (signal == .cont) return;
        if (number == 0) return error.ProcessNotFound;
        const process = windows_process.OpenProcess(windows_process_terminate, 0, number) orelse
            return error.ProcessNotFound;
        defer _ = windows_process.CloseHandle(process);
        if (windows_process.TerminateProcess(process, 1) == 0) return error.Unexpected;
        return;
    }
    std.posix.kill(pidFromNumber(number), signal.posix()) catch |err| switch (err) {
        error.ProcessNotFound => return error.ProcessNotFound,
        error.PermissionDenied => return error.AccessDenied,
        else => return error.Unexpected,
    };
}

/// Terminates a process by its id number.
pub fn killProcessNumber(number: ProcessId) error{ ProcessNotFound, AccessDenied, Unexpected }!void {
    if (comptime builtin.target.os.tag == .windows) {
        if (number == 0) return error.ProcessNotFound;
        const process = windows_process.OpenProcess(windows_process_terminate, 0, number) orelse
            return error.ProcessNotFound;
        defer _ = windows_process.CloseHandle(process);
        if (windows_process.TerminateProcess(process, 1) == 0) return error.Unexpected;
        return;
    }
    std.posix.kill(pidFromNumber(number), std.posix.SIG.KILL) catch |err| switch (err) {
        error.ProcessNotFound => return error.ProcessNotFound,
        error.PermissionDenied => return error.AccessDenied,
        else => return error.Unexpected,
    };
}

/// This process's id, as a plain integer on every platform.
///
/// `std.c.getpid` cannot serve: on Windows `pid_t` is a `HANDLE`, so the call
/// yields `*anyopaque` and a cast that assumes a number fails to compile. The
/// Windows kernel answers with a `DWORD` of the same meaning. Callers that need
/// to name or signal a POSIX process still go through their own platform code;
/// this is only the identity a log line, a lock file, or a temporary path needs.
pub fn currentProcessId() u64 {
    if (comptime builtin.target.os.tag == .windows) {
        return @intCast(windows_process.GetCurrentProcessId());
    }
    if (comptime builtin.target.os.tag == .wasi) return 0;
    return @intCast(std.c.getpid());
}

const windows_process = if (builtin.target.os.tag != .windows) struct {} else struct {
    extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
    extern "kernel32" fn GetProcessId(process: std.posix.fd_t) callconv(.winapi) u32;
    extern "kernel32" fn OpenProcess(desired_access: u32, inherit_handle: c_int, process_id: u32) callconv(.winapi) ?std.posix.fd_t;
    extern "kernel32" fn TerminateProcess(process: std.posix.fd_t, exit_code: u32) callconv(.winapi) c_int;
    extern "kernel32" fn CloseHandle(handle: std.posix.fd_t) callconv(.winapi) c_int;
    extern "kernel32" fn GetExitCodeProcess(process: std.posix.fd_t, exit_code: *u32) callconv(.winapi) c_int;
    extern "kernel32" fn WaitForSingleObject(handle: std.posix.fd_t, milliseconds: u32) callconv(.winapi) u32;
    extern "kernel32" fn ResumeThread(thread: std.posix.fd_t) callconv(.winapi) u32;
};

/// Whether a process id refers to a process at all.
///
/// A POSIX pid is a small positive integer, so zero and negatives mean "none"
/// or "a process group". A Windows `pid_t` is an opaque handle pointer, which no
/// integer comparison applies to, so the only question that is well formed there
/// is whether the handle is null.
pub fn pidIsValid(pid: std.posix.pid_t) bool {
    if (comptime builtin.target.os.tag == .windows) return @intFromPtr(pid) != 0;
    return pid > 0;
}

/// Reads a Windows pid as the number the kernel reports for it, for a log line
/// or a file name. A POSIX caller should use the pid directly.
pub fn pidAsNumber(pid: std.posix.pid_t) u64 {
    if (comptime builtin.target.os.tag == .windows) {
        return windows_process.GetProcessId(pid);
    }
    return @intCast(pid);
}

/// How a waited-for child ended.
pub const ProcessExit = union(enum) {
    /// It ran to completion with this code.
    exited: u32,
    /// It was ended by this signal, on a platform that reports one.
    signaled: u32,
};

/// Waits for a child to end, or reports that it has not yet.
///
/// POSIX reaps with `waitpid`, decoding a status word, and `WNOHANG` asks
/// without blocking. Windows has no such call: a process handle ends by
/// signalling and `GetExitCodeProcess` reports the code after that signal.
/// Both report the same three facts.
pub fn waitProcess(pid: std.posix.pid_t, block: bool) ?ProcessExit {
    if (comptime builtin.target.os.tag == .windows) return windowsWaitProcess(pid, block);
    if (comptime builtin.target.os.tag == .wasi) return null;

    var status: c_int = 0;
    const flags: c_int = if (block) 0 else std.c.W.NOHANG;
    const reaped = std.c.waitpid(pid, &status, flags);
    if (reaped <= 0) return null;
    const word: u32 = @bitCast(status);
    if (std.c.W.IFEXITED(word)) return .{ .exited = std.c.W.EXITSTATUS(word) };
    if (std.c.W.IFSIGNALED(word)) return .{ .signaled = @truncate(@backingInt(std.c.W.TERMSIG(word))) };
    return null;
}

/// Borrows the process handle returned by `std.process.spawn`; its owner closes it.
fn windowsWaitProcess(pid: std.posix.pid_t, block: bool) ?ProcessExit {
    if (@intFromPtr(pid) == 0) return null;
    if (windows_process.WaitForSingleObject(pid, if (block) windows_infinite else 0) != 0) return null;
    var code: u32 = 0;
    if (windows_process.GetExitCodeProcess(pid, &code) == 0) return null;
    return .{ .exited = code };
}

const windows_infinite: u32 = 0xFFFFFFFF;

/// Terminates a process, with the meaning of a POSIX kill that cannot be caught.
///
/// Windows has no signals: `std.posix.SIG` there names CRT signals that carry no
/// `KILL`, and nothing a process can ignore stands in for one. The kernel's
/// `TerminateProcess` is the operation fx actually wants, so this is what every
/// "kill" in fx calls. A process that has already exited reports
/// `error.ProcessNotFound`, which callers treat as success.
pub fn killProcess(pid: std.posix.pid_t) error{ ProcessNotFound, AccessDenied, Unexpected }!void {
    if (comptime builtin.target.os.tag != .windows) {
        if (pid <= 0) return error.ProcessNotFound;
        std.posix.kill(pid, std.posix.SIG.KILL) catch |err| switch (err) {
            error.ProcessNotFound => return error.ProcessNotFound,
            error.PermissionDenied => return error.AccessDenied,
            else => return error.Unexpected,
        };
        return;
    }
    if (@intFromPtr(pid) == 0) return error.ProcessNotFound;
    if (windows_process.TerminateProcess(pid, 1) == 0) {
        if (windowsWaitProcess(pid, false) != null) return error.ProcessNotFound;
        return error.Unexpected;
    }
}

test "Windows child handles expose the process id and preserve exit code 259" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    var child = try std.process.spawn(std.testing.io, .{
        .argv = &.{ "cmd.exe", "/d", "/c", "exit 259" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .start_suspended = true,
        .create_no_window = true,
    });
    defer child.kill(std.testing.io);
    const process = child.id.?;
    try std.testing.expect(pidAsNumber(process) != 0);
    try std.testing.expect(pidAsNumber(process) != currentProcessId());
    try std.testing.expect(waitProcess(process, false) == null);
    try std.testing.expect(windows_process.ResumeThread(child.thread_handle) != std.math.maxInt(u32));
    const exited = waitProcess(process, true) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 259), exited.exited);
    _ = try child.wait(std.testing.io);
}

test "Windows killProcess terminates the spawned handle" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    var child = try std.process.spawn(std.testing.io, .{
        .argv = &.{ "cmd.exe", "/d", "/c", "exit 0" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .start_suspended = true,
        .create_no_window = true,
    });
    defer child.kill(std.testing.io);
    try killProcess(child.id.?);
    const exited = waitProcess(child.id.?, true) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 1), exited.exited);
    _ = try child.wait(std.testing.io);
}

/// Resumes a child started with `.start_suspended`. A no-op elsewhere.
///
/// A Windows command is placed in its job while it is still suspended, so no
/// process it starts can escape the job in the window between spawn and
/// assignment.
pub fn resumeThread(thread: std.posix.fd_t) void {
    if (comptime builtin.target.os.tag == .windows) {
        _ = windows_process.ResumeThread(thread);
    }
}

/// `PROCESS_TERMINATE`, the access `TerminateProcess` requires.
const windows_process_terminate: u32 = 0x0001;

/// Whether a private directory or file is actually restricted to this account.
/// Windows answers honestly with `false`, because a mode it cannot set is not
/// evidence of a restriction it did not apply.
pub fn privateStateIsRestricted(permissions: std.Io.File.Permissions) bool {
    if (comptime modeIsEnforced) return permissions.toMode() & 0o077 == 0;
    return false;
}

/// Whether the entry grants access to anyone outside its owner, which a file fx
/// keeps for one account alone must never do. Windows has no mode bits to
/// grant or withhold, so it never reports a leak this way; the ACL inherits
/// instead. Callers that must know use `privateStateIsRestricted`.
pub inline fn exposesGroupOrOther(permissions: std.Io.File.Permissions) bool {
    if (comptime modeIsEnforced) return permissions.toMode() & 0o077 != 0;
    return false;
}

/// Whether the entry is a regular file only this account can reach, which every
/// file fx keeps for one account alone must be.
///
/// POSIX proves it from the link count: a second name would let another account
/// in through a folder fx does not control. Windows keeps that count in the
/// filesystem too, but its `stat` leaves it zero for a handle it opened without
/// backup intent, so a zero there is "not reported" rather than "unlinked" and
/// must not be read as a leak. The ACL, not the mode, is what restricts the
/// file there, which `privateStateIsRestricted` covers.
pub inline fn isSingleLinkRegularFile(kind: std.Io.File.Kind, nlink: u64) bool {
    if (kind != .file) return false;
    if (comptime modeIsEnforced) return nlink == 1;
    return nlink == 1 or nlink == 0;
}

/// Whether the entry's mode differs from the one fx requires. Windows has no
/// mode, so a check that only a POSIX mode can satisfy passes there rather than
/// failing a file fx could not have marked.
pub inline fn modeMismatch(permissions: std.Io.File.Permissions, expected: u32) bool {
    if (comptime modeIsEnforced) return permissions.toMode() & 0o777 != expected;
    return false;
}

/// Whether the owner cannot write the entry. POSIX reads the owner's write bit;
/// Windows reads the READONLY attribute, which is the same question there.
pub inline fn inaccessibleToWrite(permissions: std.Io.File.Permissions) bool {
    if (comptime modeIsEnforced) return permissions.toMode() & 0o200 == 0;
    return deniesWrites(permissions);
}

/// A comparable number that changes when the entry's permissions change. It is
/// not a mode: on POSIX it is the mode bits, and on Windows it is the attribute
/// word. Use it to detect that two stat results differ, never to test access.
pub inline fn permissionFingerprint(permissions: std.Io.File.Permissions) u32 {
    if (comptime modeIsEnforced) return @intCast(permissions.toMode());
    return @intCast(@backingInt(permissions));
}

pub fn sleep(ns: u64) void {
    getIo().sleep(.{ .nanoseconds = @intCast(ns) }, .real) catch {};
}

/// Reads up to `out.len` bytes from a descriptor, returning how many arrived.
///
/// `std.posix.read` cannot serve: it is a `@compileError` on Windows, where a
/// descriptor is a handle and reading goes through `std.Io.File`. That alone is
/// not enough for a console: Zig 0.17's Windows IO is built on `NtReadFile`,
/// which refuses a console handle the same way it refuses to write one, so an
/// interactive keystroke read never completes. A console is read with `ReadConsoleA`
/// here instead. Both paths return zero at end of file.
/// Sets one socket option from a byte view of its value.
///
/// POSIX takes the option, the level, and the bytes directly. Windows
/// Winsock has the same three, but Zig 0.17 declares no `std.posix.setsockopt`
/// arm for it: `std.posix.SOL` and `std.posix.SO` describe the POSIX numbers,
/// and a Windows option is a different value at the same level. The call here
/// goes to `ws2_32` with the constants the caller passes, so a caller that
/// wants `SO_LINGER` there names `std.os.windows.ws2_32.SO.LINGER`.
pub fn setsockopt(fd: std.posix.fd_t, level: i32, name: i32, value: []const u8) error{SocketOptionFailed}!void {
    if (comptime builtin.target.os.tag == .windows) {
        if (winsock.setsockopt(fd, level, name, value.ptr, @intCast(value.len)) != 0) {
            return error.SocketOptionFailed;
        }
        return;
    }
    // POSIX names the option as an unsigned 32-bit value; the callers here
    // pass the same i32 they hand Winsock, so narrow it at this one border.
    std.posix.setsockopt(fd, level, @intCast(name), value) catch return error.SocketOptionFailed;
}

const winsock = if (builtin.target.os.tag != .windows) struct {} else struct {
    extern "ws2_32" fn setsockopt(
        socket: std.posix.fd_t,
        level: i32,
        name: i32,
        value: *const anyopaque,
        length: i32,
    ) c_int;
};

/// The value `SO_LINGER` takes, in the layout each platform expects.
///
/// Both platforms use a two-field struct, but Windows declares a 16-bit
/// `onoff` and a 16-bit timeout where POSIX uses two 32-bit fields, so the size
/// passed to `setsockopt` differs and each has to be built as its own type.
pub const Linger = if (builtin.target.os.tag == .windows) extern struct {
    onoff: u16,
    seconds: u16,
} else extern struct {
    onoff: c_int,
    seconds: c_int,
};

/// The `SO_LINGER` value that makes a close send a reset instead of a FIN, so a
/// peer that is still reading sees the connection end at once.
pub fn lingerReset() Linger {
    return .{ .onoff = 1, .seconds = 0 };
}

/// The option number `SO_LINGER` has on this platform.
pub fn soLinger() i32 {
    if (comptime builtin.target.os.tag == .windows) return std.os.windows.ws2_32.SO.LINGER;
    return std.posix.SO.LINGER;
}

/// The option number `SO_RCVBUF` has on this platform.
pub fn soRcvbuf() i32 {
    if (comptime builtin.target.os.tag == .windows) return std.os.windows.ws2_32.SO.RCVBUF;
    return std.posix.SO.RCVBUF;
}

/// The level `SOL_SOCKET` has on this platform.
pub fn solSocket() i32 {
    if (comptime builtin.target.os.tag == .windows) return std.os.windows.ws2_32.SOL.SOCKET;
    return std.posix.SOL.SOCKET;
}

pub fn readFd(fd: std.posix.fd_t, out: []u8) !usize {
    if (comptime builtin.target.os.tag == .wasi) return error.Unexpected;
    if (comptime builtin.target.os.tag == .windows) {
        if (out.len == 0) return 0;
        if (isConsoleHandle(fd)) return windowsReadSome(fd, out);
    }
    const file = fileFromHandle(fd);
    return file.readStreaming(getIo(), &.{out}) catch |err| switch (err) {
        error.EndOfStream => 0,
        else => return err,
    };
}

fn fileFromHandle(fd: std.posix.fd_t) std.Io.File {
    return .{ .handle = fd, .flags = .{ .nonblocking = handleIsAsynchronous(fd) } };
}

fn handleIsAsynchronous(fd: std.posix.fd_t) bool {
    if (comptime builtin.target.os.tag != .windows) return false;
    const windows = std.os.windows;
    var status: windows.IO_STATUS_BLOCK = undefined;
    var mode: windows.FILE.MODE.INFORMATION = undefined;
    // Inherited and child pipes can use overlapped I/O. Giving one to std.Io
    // as a synchronous file reaches unreachable when a read or write is pending.
    if (windows.ntdll.NtQueryInformationFile(fd, &status, &mode, @sizeOf(@TypeOf(mode)), .Mode) != .SUCCESS) return false;
    return mode.Mode.IO == .ASYNCHRONOUS;
}

test "Windows readFd handles an asynchronous pipe waiting for bytes and EOF" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const pipe = try threaded.windowsCreatePipe(.{
        .server = .{ .mode = .{ .IO = .ASYNCHRONOUS } },
        .client = .{ .mode = .{ .IO = .SYNCHRONOUS_NONALERT } },
        .inbound = true,
    });
    defer closeFd(pipe[0]);
    try std.testing.expect(handleIsAsynchronous(pipe[0]));
    try std.testing.expect(!handleIsAsynchronous(pipe[1]));
    const WriteLater = struct {
        fn run(fd: std.posix.fd_t) void {
            defer closeFd(fd);
            sleep(10 * std.time.ns_per_ms);
            writeFd(fd, &.{ 0xff, 0x80, 0x00 }) catch {};
        }
    };
    const thread = try std.Thread.spawn(.{}, WriteLater.run, .{pipe[1]});
    defer thread.join();
    var buffer: [3]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 3), try readFd(pipe[0], &buffer));
    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0x80, 0x00 }, &buffer);
    try std.testing.expectEqual(@as(usize, 0), try readFd(pipe[0], &buffer));
}

/// Reads once from a console, returning what the console had.
///
/// `error.NotAConsole` means the handle is not a console input buffer.
fn windowsReadSome(fd: std.posix.fd_t, out: []u8) !usize {
    const want: u32 = @intCast(@min(out.len, @as(usize, std.math.maxInt(u32))));
    var read_count: u32 = 0;
    if (windows_console_write.ReadConsoleA(fd, out.ptr, want, &read_count, null) == 0) {
        return switch (windows_console_write.GetLastError()) {
            windows_console_write.error_invalid_handle => error.NotAConsole,
            else => error.Unexpected,
        };
    }
    return read_count;
}

/// Reads until one byte arrives, for a caller that wants a single keystroke.
/// Returns zero at end of file.
pub fn readByte(fd: std.posix.fd_t, out: *[1]u8) !usize {
    return readFd(fd, out);
}

/// Writes all of `bytes` to a descriptor.
///
/// The counterpart to `readFd`. `std.posix.write` is unavailable on Windows, so
/// this goes through `std.Io.File`. That is not enough on its own for a console:
/// Zig 0.17's Windows IO is built on `NtWriteFile`, which refuses a console
/// handle with `INVALID_HANDLE` (the source notes that console device names are
/// not handled yet), and that surfaces as `NotOpenForWriting`. A console handle
/// therefore takes `WriteConsoleW`, which is the call a console accepts.
pub fn writeFd(fd: std.posix.fd_t, bytes: []const u8) !void {
    if (comptime builtin.target.os.tag == .wasi) return error.Unexpected;
    if (comptime builtin.target.os.tag == .windows) {
        if (bytes.len == 0) return;
        if (isConsoleHandle(fd)) return windowsWriteAll(fd, bytes);
    }
    const file = fileFromHandle(fd);
    return file.writeStreamingAll(getIo(), bytes);
}

/// Writes all of `bytes` to a standard stream `File`, choosing the same
/// Windows console path as `writeFd`. ACP's stdout uses this so a console
/// handle takes `WriteConsoleW` (which sends UTF-16 code units and does not
/// rewrite LF into CRLF) instead of `NtWriteFile` (which a console rejects and
/// which a text-mode handle could otherwise translate). Pipes, files and
/// every POSIX stream still go straight through `writeStreamingAll`, so their
/// bytes are unchanged.
pub fn writeStreamAll(file: std.Io.File, io: std.Io, bytes: []const u8) !void {
    if (comptime builtin.target.os.tag == .windows) {
        if (bytes.len == 0) return;
        if (isConsoleHandle(file.handle)) return windowsWriteAll(file.handle, bytes);
    }
    return file.writeStreamingAll(io, bytes);
}

/// Writes every byte with `WriteConsoleW`, in pieces as large as the call
/// accepts.
///
/// The console API has two write calls, and only the wide one is dependable for
/// fx's output. `WriteConsoleA` transcodes through the console's ANSI code page,
/// which mangles the bytes of a multi-byte UTF-8 character and can drop control
/// bytes such as the `ESC` that begins every escape sequence. The wide call takes
/// UTF-16 directly, so fx decodes its UTF-8 and hands over code units.
///
/// `error.NotAConsole` means the handle is not a console screen buffer, which is
/// the one case the caller handles differently. Everything else is a write that
/// did not happen.
fn windowsWriteAll(fd: std.posix.fd_t, bytes: []const u8) !void {
    // The console takes UTF-16, so the batch is decoded into a stack buffer and
    // handed over as one call. Sizing it at a quarter of the byte count is safe:
    // UTF-8 never uses fewer than one byte per code unit, and the API caps a
    // single call at 64 Ki code units anyway.
    var wide_buffer: [4096]u16 = undefined;
    const max_wide = @min(wide_buffer.len, 0xFFFF);

    var read_total: usize = 0;
    while (read_total < bytes.len) {
        // Decode as many whole characters as the buffer holds. A trailing
        // partial character stays for the next pass, so a split never reaches
        // the console as a broken code unit.
        var used: usize = 0;
        while (read_total < bytes.len) {
            const remaining = bytes[read_total..];
            const width = utf8Width(remaining[0]);
            if (width == 0 or width > remaining.len) {
                // A tool's output can carry a byte that is not UTF-8, and a
                // frame shows whatever fx is asked to show. The console takes
                // only UTF-16, so an undecodable byte becomes the replacement
                // character and the frame still reaches the screen. Failing
                // here would abandon a frame the console already partly has.
                if (used + 1 > max_wide) break;
                wide_buffer[used] = 0xFFFD;
                used += 1;
                read_total += 1;
                continue;
            }
            var scratch: [4]u16 = undefined;
            const units = std.unicode.utf8ToUtf16Le(&scratch, remaining[0..width]) catch {
                if (used + 1 > max_wide) break;
                wide_buffer[used] = 0xFFFD;
                used += 1;
                read_total += width;
                continue;
            };
            if (units == 0 or used + units > max_wide) break;
            @memcpy(wide_buffer[used..][0..units], scratch[0..units]);
            used += units;
            read_total += width;
        }
        // The loop above always produces at least one unit when bytes remain.
        if (used == 0) return error.Unexpected;
        var written: u32 = 0;
        if (windows_console_write.WriteConsoleW(fd, &wide_buffer, @intCast(used), &written, null) == 0) {
            const last_error = windows_console_write.GetLastError();
            return switch (last_error) {
                windows_console_write.error_invalid_handle => error.NotAConsole,
                else => error.Unexpected,
            };
        }
        if (written != used) return error.Unexpected;
    }
}

/// The byte length of the UTF-8 character that starts with `first`.
fn utf8Width(first: u8) usize {
    return switch (first) {
        0x00...0x7f => 1,
        0xc0...0xdf => 2,
        0xe0...0xef => 3,
        0xf0...0xf7 => 4,
        // A continuation byte has no width of its own, so this cannot be the
        // start of a character.
        else => 0,
    };
}

/// Whether a Windows handle names a console screen buffer rather than a file,
/// pipe, or socket.
///
/// `GetConsoleMode` succeeds only for a console handle, which is the question
/// that decides whether a console-only call is needed.
/// How many bytes are ready to read on `fd` without blocking.
///
/// A terminal that answers a query writes its reply into the input stream, and
/// a terminal that does not stays silent; without this the probe would park on
/// a read that never returns. A console reports its pending record count, a
/// pipe reports its buffered bytes, and anything else reports zero so the
/// caller falls back to its timeout.
pub fn bytesWaiting(fd: std.posix.fd_t) !usize {
    if (comptime builtin.target.os.tag == .wasi) return 0;
    if (comptime builtin.target.os.tag != .windows) {
        var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&fds, 0) catch return 0;
        if (ready == 0) return 0;
        return 1;
    }
    if (isConsoleHandle(fd)) {
        var count: u32 = 0;
        if (windows_console_input.GetNumberOfConsoleInputEvents(fd, &count) == 0) return 0;
        return @intCast(count);
    }
    var available: u32 = 0;
    if (windows_console_input.PeekNamedPipe(fd, null, 0, null, &available, null) == 0) return 0;
    return @intCast(available);
}

const windows_console_input = if (builtin.target.os.tag != .windows) struct {} else struct {
    extern "kernel32" fn GetNumberOfConsoleInputEvents(handle: std.os.windows.HANDLE, count: *u32) callconv(.winapi) i32;
    extern "kernel32" fn PeekNamedPipe(
        pipe: std.os.windows.HANDLE,
        buffer: ?*anyopaque,
        buffer_size: u32,
        bytes_read: ?*u32,
        total_available: ?*u32,
        bytes_left: ?*u32,
    ) callconv(.winapi) i32;
};

pub fn isConsoleHandle(fd: std.posix.fd_t) bool {
    if (comptime builtin.target.os.tag != .windows) return false;
    var mode: u32 = 0;
    if (windows_console_write.GetConsoleMode(fd, &mode) != 0) return true;
    // `GetConsoleMode` reads the expected error for whether the handle is a
    // console at all. Logging it separates "not a console" from "console but
    // the call failed", which look the same otherwise.
    return false;
}

const windows_console_write = if (builtin.target.os.tag != .windows) struct {} else struct {
    /// The console write call. A console screen buffer accepts this and not the
    /// file call, which is the difference that made every frame fail. The wide
    /// form is used because the ANSI form transcodes through a code page.
    extern "kernel32" fn WriteConsoleW(
        console_output: std.posix.fd_t,
        buffer: [*]const u16,
        number_of_chars_to_write: u32,
        number_of_chars_written: ?*u32,
        reserved: ?*anyopaque,
    ) callconv(.winapi) c_int;
    /// The console read call, for the same reason.
    extern "kernel32" fn ReadConsoleA(
        console_input: std.posix.fd_t,
        buffer: [*]u8,
        number_of_chars_to_read: u32,
        number_of_chars_read: ?*u32,
        input_control: ?*anyopaque,
    ) callconv(.winapi) c_int;
    extern "kernel32" fn GetConsoleMode(h_console: std.posix.fd_t, mode: *u32) callconv(.winapi) c_int;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;

    /// `ERROR_INVALID_HANDLE`, how a handle that is not a console answers.
    const error_invalid_handle: u32 = 6;
};

/// Creates a close-on-exec pipe, as tests that read from a fake stdin need.
///
/// Windows anonymous pipes carry no flags, so the Windows branch creates a
/// plain pipe.
pub fn pipe2Cloexec() ![2]std.posix.fd_t {
    if (comptime builtin.target.os.tag == .windows) return WindowsPipe.create();
    return std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
}

/// Creates a nonblocking close-on-exec pipe, as tests that drive terminal
/// wake descriptors need. Windows anonymous pipes are always blocking, so
/// callers there rely on the readiness layer rather than the flag.
pub fn pipe2NonblockCloexec() ![2]std.posix.fd_t {
    if (comptime builtin.target.os.tag == .windows) return WindowsPipe.create();
    return std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true });
}

const WindowsPipe = if (builtin.target.os.tag == .windows) struct {
    extern "kernel32" fn CreatePipe(
        read_handle: *std.posix.fd_t,
        write_handle: *std.posix.fd_t,
        attributes: ?*anyopaque,
        size: u32,
    ) callconv(.winapi) i32;

    fn create() ![2]std.posix.fd_t {
        var fds: [2]std.posix.fd_t = undefined;
        if (CreatePipe(&fds[0], &fds[1], null, 0) == 0) return error.PipeFailed;
        return fds;
    }
} else struct {};

/// Closes a descriptor.
pub fn closeFd(fd: std.posix.fd_t) void {
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    file.close(getIo());
}

/// Appends a line to `%TEMP%\fx-boot.log` when `FX_BOOT_LOG` is set.
///
/// Startup has to be diagnosable on a machine where the console cannot be
/// written, because that is exactly when the interesting failure happens. So
/// this opens the log with the raw Windows call and writes through `WriteFile`,
/// using none of the IO that the startup path is still setting up.
pub fn bootLog(text: []const u8) void {
    if (comptime builtin.target.os.tag != .windows) return;
    const enabled = getenv("FX_BOOT_LOG") orelse return;
    if (enabled.len == 0) return;
    const alloc = std.heap.page_allocator;
    const temp = tempDir(alloc) catch return;
    defer alloc.free(temp);
    const path = std.mem.concat(alloc, u8, &.{ temp, "\\fx-boot.log" }) catch return;
    defer alloc.free(path);

    var wide_path: [windows_path_max_wide]u16 = undefined;
    const wide_len = std.unicode.utf8ToUtf16Le(&wide_path, path) catch return;
    if (wide_len + 1 > wide_path.len) return;
    wide_path[wide_len] = 0;

    const handle = windows_boot.CreateFileW(
        @ptrCast(&wide_path),
        windows_boot.file_append_data,
        windows_boot.file_share_write,
        null,
        windows_boot.open_always,
        windows_boot.file_attribute_normal,
        null,
    ) orelse return;
    defer _ = windows_boot.CloseHandle(handle);
    var written: u32 = 0;
    _ = windows_boot.WriteFile(handle, text.ptr, @intCast(@min(text.len, @as(usize, std.math.maxInt(u32)))), &written, null);
}

/// Formats one boot-log line. See `bootLog`.
pub fn bootLogf(comptime fmt: []const u8, args: anytype) void {
    if (comptime builtin.target.os.tag != .windows) return;
    var buffer: [512]u8 = undefined;
    const text = std.mem.print(&buffer, fmt, args) catch return;
    bootLog(text);
}

const windows_boot = if (builtin.target.os.tag != .windows) struct {} else struct {
    const file_append_data: u32 = 0x00000004;
    const file_share_write: u32 = 0x00000002;
    const open_always: u32 = 0x00000004;
    const file_attribute_normal: u32 = 0x00000080;

    extern "kernel32" fn CreateFileW(
        name: [*:0]const u16,
        access: u32,
        share: u32,
        security_attributes: ?*anyopaque,
        disposition: u32,
        flags: u32,
        template: ?*anyopaque,
    ) callconv(.winapi) ?std.posix.fd_t;
    extern "kernel32" fn WriteFile(
        file: std.posix.fd_t,
        buffer: [*]const u8,
        bytes_to_write: u32,
        bytes_written: ?*u32,
        overlapped: ?*anyopaque,
    ) callconv(.winapi) c_int;
    extern "kernel32" fn CloseHandle(handle: std.posix.fd_t) callconv(.winapi) c_int;
};

/// Applies file permissions, on a platform that has them.
///
/// A POSIX mode is meaningful and this forwards it. Windows has no mode: its
/// `Permissions` is a `DWORD` of file attributes, and Zig 0.17 does not implement
/// the directory half of the call at all, so `Dir.setPermissions` there reaches a
/// `@panic("TODO implement dirSetPermissionsWindows")` in its own standard
/// library. Since fx cannot set an ACL through this API anyway, the right answer
/// on Windows is to leave the inherited ACL alone rather than to crash.
/// Sets permissions on a file or a directory handle, on a platform that has
/// them.
///
/// A POSIX mode is meaningful there and this forwards it. Windows has no mode:
/// its `Permissions` is a `DWORD` of file attributes, and Zig 0.17 does not
/// implement the directory half of the call at all, so `Dir.setPermissions` there
/// reaches a `@panic("TODO implement dirSetPermissionsWindows")` inside its own
/// standard library. fx cannot set an ACL through this API anyway, so the right
/// answer on Windows is to leave the inherited ACL alone rather than crash.
///
/// One function serves both handle kinds because a caller often has either: `File`
/// for an open stream, `Dir` for a folder it just made.
pub fn setPermissions(handle: anytype, permissions: std.Io.File.Permissions) error{
    PrivateStatePermissionsUnsupported,
    AccessDenied,
    Unexpected,
}!void {
    if (comptime modeIsEnforced) {
        handle.setPermissions(getIo(), permissions) catch |err| switch (err) {
            error.AccessDenied => return error.AccessDenied,
            else => return error.Unexpected,
        };
    } else {
        _ = .{ handle, permissions };
    }
}

/// Sets the permissions of the entry `sub_path` inside `dir`, on a platform that
/// has them.
///
/// The path form of `setFilePermissions`, for a caller that has a name rather
/// than an open handle. Windows reaches the same unimplemented directory call in
/// its own standard library, so it takes the same answer: leave the inherited ACL
/// alone rather than crash.
pub fn setPathPermissions(
    dir: std.Io.Dir,
    sub_path: []const u8,
    permissions: std.Io.File.Permissions,
    options: std.Io.Dir.SetFilePermissionsOptions,
) !void {
    if (comptime modeIsEnforced) {
        try dir.setFilePermissions(getIo(), sub_path, permissions, options);
    } else {
        _ = .{ dir, sub_path, permissions, options };
    }
}

/// Whether a file descriptor refers to a terminal.
///
/// `std.c.isatty` cannot serve: Windows has no `STDIN_FILENO`, so its `fd_t` is
/// a `HANDLE` and a call that passes a descriptor number fails to compile.
/// `File.isTty` asks the platform the right question on both. Errors mean "not a
/// terminal", which is what every caller's `isatty == 0` test already did.
pub fn isTty(fd: std.posix.fd_t) bool {
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    return (file.isTty(getIo()) catch false);
}

/// Sets an environment variable for the current process.
///
/// This deliberately does not promise persistence across restarts: POSIX
/// `setenv` and Win32 `SetEnvironmentVariableW` both change this process only.
/// Durable secrets belong in the platform credential store. The name still
/// matches the one settings record, so a credential-store read can fall back
/// to a variable an outer shell supplied explicitly.
///
/// On Windows `SetEnvironmentVariableW` updates the process environment block
/// but not the C runtime's copy of it, and `getenv` here reads the runtime's
/// copy first. That made a value written here invisible to the rest of the
/// process until it restarted, so the runtime copy is refreshed through
/// `_wputenv_s` right after.
pub fn setProcessEnv(name: []const u8, value: []const u8) error{ OutOfMemory, Unsupported, Failed }!void {
    if (comptime builtin.target.os.tag == .windows) {
        const alloc = std.heap.c_allocator;
        const name_wide = std.unicode.utf8ToUtf16LeAllocZ(alloc, name) catch return error.OutOfMemory;
        defer alloc.free(name_wide);
        const value_wide = std.unicode.utf8ToUtf16LeAllocZ(alloc, value) catch return error.OutOfMemory;
        defer alloc.free(value_wide);
        if (windows_env.SetEnvironmentVariableW(name_wide, value_wide.ptr) == 0) return error.Failed;
        if (windows_env._wputenv_s(name_wide.ptr, value_wide.ptr) != 0) return error.Failed;
        return;
    }
    if (comptime builtin.target.os.tag == .wasi) return error.Unsupported;
    const alloc = std.heap.c_allocator;
    const name_z = alloc.dupeSentinel(u8, name, 0) catch return error.OutOfMemory;
    defer alloc.free(name_z);
    const value_z = alloc.dupeSentinel(u8, value, 0) catch return error.OutOfMemory;
    defer alloc.free(value_z);
    if (posix_env.setenv(name_z.ptr, value_z.ptr, 1) != 0) return error.Failed;
}

/// Removes an environment variable from the current process.
pub fn unsetProcessEnv(name: []const u8) error{ OutOfMemory, Unsupported, Failed }!void {
    if (comptime builtin.target.os.tag == .windows) {
        const alloc = std.heap.c_allocator;
        const name_wide = std.unicode.utf8ToUtf16LeAllocZ(alloc, name) catch return error.OutOfMemory;
        defer alloc.free(name_wide);
        if (windows_env.SetEnvironmentVariableW(name_wide, null) == 0) return error.Failed;
        // Removing through the runtime as well, so `getenv` stops returning the
        // value this process just cleared. `_wputenv_s` removes a variable when
        // it is handed an empty value, not a null one.
        const empty: [1:0]u16 = .{0};
        if (windows_env._wputenv_s(name_wide.ptr, &empty) != 0) return error.Failed;
        return;
    }
    if (comptime builtin.target.os.tag == .wasi) return error.Unsupported;
    const alloc = std.heap.c_allocator;
    const name_z = alloc.dupeSentinel(u8, name, 0) catch return error.OutOfMemory;
    defer alloc.free(name_z);
    if (posix_env.unsetenv(name_z.ptr) != 0) return error.Failed;
}

const windows_env = if (builtin.target.os.tag != .windows) struct {} else struct {
    extern "kernel32" fn SetEnvironmentVariableW(name: [*:0]const u16, value: ?[*:0]const u16) callconv(.winapi) i32;
    extern "kernel32" fn GetEnvironmentStringsW() callconv(.winapi) ?[*:0]u16;
    extern "kernel32" fn FreeEnvironmentStringsW(block: [*:0]u16) callconv(.winapi) i32;
    /// Keeps the C runtime's private copy of the environment in step with the
    /// process block. `getenv` reads that copy, so a value set only through
    /// `SetEnvironmentVariableW` would not be visible to it.
    extern "c" fn _wputenv_s(name: [*:0]const u16, value: ?[*:0]const u16) c_int;
};

const posix_env = if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) struct {} else struct {
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
    extern "c" fn unsetenv(name: [*:0]const u8) c_int;
};

/// The path of the device that discards everything written to it.
///
/// POSIX has one file, `/dev/null`. Windows spells the same device `NUL` in
/// every folder, so a test that writes a frame somewhere harmless names this
/// instead of a path.
pub const null_device = if (builtin.target.os.tag == .windows) "\\\\.\\NUL" else "/dev/null";

/// Sets an entry's timestamps, which a caller uses to describe a file's age.
///
/// POSIX passes the request to the platform. Zig 0.17's Windows
/// `dirSetTimestamps` panics with TODO implement, so the same request is
/// carried out here with `SetFileTime`, which needs a handle rather than a
/// path: the entry is opened for writing its attributes and the two times are
/// written through it. A timestamp the caller did not ask about keeps the value
/// it already has, which is what the POSIX call does.
pub fn setTimestamps(
    dir: std.Io.Dir,
    sub_path: []const u8,
    options: std.Io.Dir.SetTimestampsOptions,
) !void {
    if (comptime builtin.target.os.tag != .windows) {
        return dir.setTimestamps(getIo(), sub_path, options);
    }
    if (comptime builtin.target.os.tag == .wasi) return error.OperationUnsupported;

    const windows = windows_file_time;
    const io = getIo();
    const file = try dir.openFile(io, sub_path, .{ .mode = .read_write });
    defer file.close(io);

    var access_time: windows.FILETIME = .{ .dwLowDateTime = 0, .dwHighDateTime = 0 };
    var write_time: windows.FILETIME = .{ .dwLowDateTime = 0, .dwHighDateTime = 0 };

    // A null pointer leaves that time alone, so only a time the caller asked
    // about is filled in. `now` reads the real clock, which is what the POSIX
    // call does for the same request.
    const set_access: ?*windows.FILETIME = switch (options.access_timestamp) {
        .unchanged => null,
        .now => blk: {
            access_time = windows.filetimeFromNanoseconds(nanoTimestamp());
            break :blk &access_time;
        },
        .new => |value| blk: {
            access_time = windows.filetimeFromNanoseconds(@as(i128, value.nanoseconds));
            break :blk &access_time;
        },
    };
    const set_modify: ?*windows.FILETIME = switch (options.modify_timestamp) {
        .unchanged => null,
        .now => blk: {
            write_time = windows.filetimeFromNanoseconds(nanoTimestamp());
            break :blk &write_time;
        },
        .new => |value| blk: {
            write_time = windows.filetimeFromNanoseconds(@as(i128, value.nanoseconds));
            break :blk &write_time;
        },
    };
    if (windows.SetFileTime(file.handle, null, set_access, set_modify) == 0) {
        return error.Unexpected;
    }
}

/// The Win32 calls setting a file's time needs.
const windows_file_time = if (builtin.target.os.tag != .windows) struct {} else struct {
    const FILETIME = extern struct {
        dwLowDateTime: u32,
        dwHighDateTime: u32,
    };

    extern "kernel32" fn SetFileTime(
        file: std.os.windows.HANDLE,
        creation_time: ?*const FILETIME,
        last_access_time: ?*const FILETIME,
        last_write_time: ?*const FILETIME,
    ) callconv(.winapi) i32;

    /// The `FILETIME` for an instant, counted in 100ns units from 1601-01-01,
    /// which is the epoch Win32 uses.
    fn filetimeFromNanoseconds(nanoseconds: i128) FILETIME {
        // 11644473600 seconds separate 1601-01-01 from 1970-01-01.
        const epoch_offset_ns: i128 = 11_644_473_600 * std.time.ns_per_s;
        const hundreds: i128 = @divFloor(nanoseconds + epoch_offset_ns, 100);
        const value: u64 = @intCast(@max(hundreds, 0));
        return .{
            .dwLowDateTime = @truncate(value),
            .dwHighDateTime = @truncate(value >> 32),
        };
    }
};

/// This process's standard input as a `std.Io.File`.
pub fn stdinFile() std.Io.File {
    return fileFromHandle(stdinHandle());
}

/// This process's standard output as a `std.Io.File`.
pub fn stdoutFile() std.Io.File {
    return fileFromHandle(stdoutHandle());
}

/// This process's standard error as a `std.Io.File`.
pub fn stderrFile() std.Io.File {
    return fileFromHandle(stderrHandle());
}

/// The handle of a standard stream, for code that needs a descriptor value
/// rather than a `std.Io.File`.
///
/// `std.posix.STDIN_FILENO` cannot be used across platforms: Windows declares
/// no such constant, because its handles are values a process asks the kernel
/// for rather than fixed small numbers. Zig also omits `GetStdHandle`, so fx
/// declares it. Every caller that used the POSIX constant takes its value here.
pub const StandardStream = enum { input, output, stderr };

pub fn standardStreamHandle(stream: StandardStream) std.posix.fd_t {
    return switch (stream) {
        .input => stdinHandle(),
        .output => stdoutHandle(),
        .stderr => stderrHandle(),
    };
}

pub fn stdinHandle() std.posix.fd_t {
    return resolveStandardHandle(.input, std.Io.File.stdin().handle);
}

pub fn stdoutHandle() std.posix.fd_t {
    return resolveStandardHandle(.output, std.Io.File.stdout().handle);
}

pub fn stderrHandle() std.posix.fd_t {
    return resolveStandardHandle(.stderr, std.Io.File.stderr().handle);
}

/// Uses the handle the process environment block carries when it is real, and
/// asks the kernel when it is not.
///
/// `std.Io.File.stdout()` and its siblings read the process environment block,
/// which holds the handles the parent passed in. A process started with a
/// console attached but a redirected stream, which is what a pseudo console and
/// a piping shell both do, can have a null handle there for a stream the kernel
/// still serves. `GetStdHandle` is the documented way to ask for the current
/// handle and answers for both cases.
fn resolveStandardHandle(stream: StandardStream, from_block: std.posix.fd_t) std.posix.fd_t {
    if (comptime builtin.target.os.tag != .windows) return from_block;
    if (isUsableHandle(from_block)) return from_block;
    const id: u32 = switch (stream) {
        .input => windows_std_input_handle,
        .output => windows_std_output_handle,
        .stderr => windows_std_error_handle,
    };
    const from_kernel = windows_stdio.GetStdHandle(id) orelse return from_block;
    if (!isUsableHandle(from_kernel)) return from_block;
    return from_kernel;
}

/// Whether a Windows handle names a real object rather than the null or invalid
/// value a missing stream reports.
fn isUsableHandle(handle: std.posix.fd_t) bool {
    if (@intFromPtr(handle) == 0) return false;
    return @intFromPtr(handle) != std.math.maxInt(usize);
}

const windows_std_input_handle: u32 = @bitCast(@as(i32, -10));
const windows_std_output_handle: u32 = @bitCast(@as(i32, -11));
const windows_std_error_handle: u32 = @bitCast(@as(i32, -12));

const windows_stdio = if (builtin.target.os.tag != .windows) struct {} else struct {
    extern "kernel32" fn GetStdHandle(std_handle: u32) callconv(.winapi) ?std.posix.fd_t;
};

/// Whether standard input is a terminal, the check that decides whether fx may
/// put the terminal into raw mode.
pub fn stdinIsTty() bool {
    return (stdinFile().isTty(getIo()) catch false);
}

/// Whether standard error is a terminal. fx treats both streams as the gate for
/// interactive mode, because a redirected stderr would lose the prompts.
pub fn stderrIsTty() bool {
    return (stderrFile().isTty(getIo()) catch false);
}

/// Whether standard output is a terminal.
pub fn stdoutIsTty() bool {
    return (stdoutFile().isTty(getIo()) catch false);
}

/// A terminal's size in character cells.
pub const TerminalSize = struct {
    rows: u16,
    columns: u16,
};

/// Reads a terminal's size.
///
/// POSIX asks the kernel with `TIOCGWINSZ`. Windows has no such ioctl, so it
/// reads the console screen buffer's window with `GetConsoleScreenBufferInfo`.
/// A handle that is not a terminal, or a console with no window, returns
/// `error.NotATerminal` for the callers that treat that as "use a default".
pub fn terminalSize(fd: std.posix.fd_t) !TerminalSize {
    if (comptime builtin.target.os.tag == .windows) {
        var info: windows_console_info.CONSOLE_SCREEN_BUFFER_INFO = undefined;
        if (windows_console_info.GetConsoleScreenBufferInfo(fd, &info) == 0) return error.NotATerminal;
        const columns = info.srWindow.Right - info.srWindow.Left + 1;
        const rows = info.srWindow.Bottom - info.srWindow.Top + 1;
        if (columns <= 0 or rows <= 0) return error.NotATerminal;
        return .{ .rows = @intCast(rows), .columns = @intCast(columns) };
    }
    if (comptime builtin.target.os.tag == .wasi) return error.NotATerminal;
    var ws: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    const request: c_int = @intCast(std.c.T.IOCGWINSZ);
    if (std.c.ioctl(fd, request, &ws) < 0) return error.NotATerminal;
    if (ws.col == 0 or ws.row == 0) return error.NotATerminal;
    return .{ .rows = ws.row, .columns = ws.col };
}

const windows_console_info = if (builtin.target.os.tag != .windows) struct {} else struct {
    const COORD = extern struct { X: i16, Y: i16 };
    const SMALL_RECT = extern struct { Left: i16, Top: i16, Right: i16, Bottom: i16 };
    const CONSOLE_SCREEN_BUFFER_INFO = extern struct {
        dwSize: COORD,
        dwCursorPosition: COORD,
        wAttributes: u16,
        srWindow: SMALL_RECT,
        dwMaximumWindowSize: COORD,
    };
    extern "kernel32" fn GetConsoleScreenBufferInfo(
        h_console_output: std.posix.fd_t,
        console_screen_buffer_info: *CONSOLE_SCREEN_BUFFER_INFO,
    ) callconv(.winapi) c_int;
};

/// Whether a failed `tcgetattr` or `tcsetattr` says the descriptor is no
/// terminal, or no terminal any more: EBADF, ENOTTY, and ENOENT, which macOS
/// answers for the terminal of a window that closed (a tmux window's kill).
fn isNoTerminal(err: std.posix.E) bool {
    return switch (err) {
        .BADF, .NOTTY, .NOENT => true,
        else => false,
    };
}

/// Reads terminal attributes.
///
/// POSIX only: a Windows console is described by one mode word per handle, not
/// by a `termios`, and Zig 0.17 makes `std.posix.termios` `void` there. Windows
/// callers use `term_mode.zig`, which captures the console mode words instead.
///
/// Linux issues the kernel ioctl directly because Zig 0.17 sizes
/// `std.posix.termios` to the kernel struct while `std.posix.tcgetattr` calls
/// into libc, which writes its larger struct and overruns the caller's stack,
/// and every errno is an error, including the EBADF that `std.posix.tcgetattr`
/// treats as unreachable.
pub fn tcgetattr(fd: std.posix.fd_t) std.posix.TermiosGetError!std.posix.termios {
    // A Windows console is described by one mode word per handle, not by a
    // `termios`, and Zig 0.17 makes `std.posix.termios` `void` there. Windows
    // callers use `term_mode.zig`, so this body is dropped from that build.
    if (comptime builtin.target.os.tag == .windows) {
        unreachable;
    } else {
        if (builtin.target.os.tag != .linux) return std.posix.tcgetattr(fd);
        var term = std.mem.zeroes(std.posix.termios);
        while (true) switch (tcgetattrErrno(fd, &term)) {
            .SUCCESS => return term,
            .INTR => continue,
            else => |err| return tcgetattrError(err),
        };
    }
}

/// The error of a failed `tcgetattr`.
fn tcgetattrError(err: std.posix.E) std.posix.TermiosGetError {
    if (isNoTerminal(err)) return error.NotATerminal;
    return std.posix.unexpectedErrno(err);
}

/// Linux issues the kernel ioctl: libc there writes a larger termios than Zig's.
fn tcgetattrErrno(fd: std.posix.fd_t, term: *std.posix.termios) std.posix.E {
    if (builtin.target.os.tag == .linux) return std.os.linux.errno(std.os.linux.tcgetattr(fd, term));
    return std.posix.errno(std.c.tcgetattr(fd, term));
}

/// Sets terminal attributes. Like `tcgetattr`, every failure is an error,
/// including the EBADF and EINVAL that `std.posix` treats as unreachable.
pub fn tcsetattr(
    fd: std.posix.fd_t,
    action: std.posix.TCSA,
    term: std.posix.termios,
) std.posix.TermiosSetError!void {
    // POSIX only, for the same reason `tcgetattr` is: Windows has no termios.
    if (comptime builtin.target.os.tag == .windows) {
        _ = .{ fd, action, term };
        unreachable;
    } else while (true) switch (tcsetattrErrno(fd, action, &term)) {
        .SUCCESS => return,
        .INTR => continue,
        else => |err| return tcsetattrError(err),
    };
}

/// The error of a failed `tcsetattr`.
fn tcsetattrError(err: std.posix.E) std.posix.TermiosSetError {
    if (isNoTerminal(err)) return error.NotATerminal;
    return switch (err) {
        .IO => error.ProcessOrphaned,
        .INVAL => error.Unexpected,
        else => std.posix.unexpectedErrno(err),
    };
}

test "a closed window's terminal is no terminal for tcgetattr and tcsetattr, so nothing prints an unexpected errno" {
    try std.testing.expectEqual(error.NotATerminal, tcsetattrError(.NOENT));
    try std.testing.expectEqual(error.NotATerminal, tcsetattrError(.NOTTY));
    try std.testing.expectEqual(error.ProcessOrphaned, tcsetattrError(.IO));
    try std.testing.expectEqual(error.NotATerminal, tcgetattrError(.NOENT));
    try std.testing.expectEqual(error.NotATerminal, tcgetattrError(.BADF));
    try std.testing.expectEqual(error.NotATerminal, tcgetattrError(.NOTTY));
}

fn tcsetattrErrno(fd: std.posix.fd_t, action: std.posix.TCSA, term: *const std.posix.termios) std.posix.E {
    if (builtin.target.os.tag == .linux) return std.os.linux.errno(std.os.linux.tcsetattr(fd, action, term));
    return std.posix.errno(std.c.tcsetattr(fd, action, term));
}

/// Sets terminal `fd` to `term` at once and drops the input it has not read
/// yet, as TCSAFLUSH does, without TCSAFLUSH's wait for the output already
/// written to reach the terminal. A terminal that reads nothing, such as a
/// stalled window or a slow link, holds that wait for as long as it reads
/// nothing on macOS, whose pty queues the output, and with it fx's exit
/// (FXC-3566). The output stays queued, in order, for when it reads again.
/// Every change of fx's own terminal mode that drops unread input goes
/// through here.
pub fn setTerminalMode(fd: std.posix.fd_t, term: std.posix.termios) std.posix.TermiosSetError!void {
    // A descriptor that cannot drop its input cannot take the mode either,
    // and `tcsetattr` reports that.
    while (dropUnreadInputErrno(fd) == .INTR) {}
    return tcsetattr(fd, .NOW, term);
}

/// The queue selector of `tcflush(3)` that drops received input not read yet.
const tciflush: c_int = if (builtin.target.os.tag == .linux) 0 else 1;
extern "c" fn tcflush(fd: c_int, queue_selector: c_int) c_int;

fn dropUnreadInputErrno(fd: std.posix.fd_t) std.posix.E {
    if (builtin.target.os.tag == .linux) return std.os.linux.errno(std.os.linux.ioctl(fd, std.os.linux.T.CFLSH, @intCast(tciflush)));
    return std.posix.errno(tcflush(fd, tciflush));
}

test "setting the terminal mode drops the input not read yet, as TCSAFLUSH did" {
    if (comptime @import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const test_pty = @import("test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;
    const pty = try test_pty.TestPty.open();
    defer pty.close();
    var raw = try tcgetattr(pty.slave);
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    try tcsetattr(pty.slave, .NOW, raw);
    try std.testing.expectEqual(@as(isize, 3), std.c.write(pty.master, "abc", 3));
    var fds = [_]std.posix.pollfd{.{ .fd = pty.slave, .events = std.posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&fds, 5000));

    try setTerminalMode(pty.slave, raw);
    fds[0].revents = 0;
    try std.testing.expectEqual(@as(usize, 0), try std.posix.poll(&fds, 0));
}

test "setting the terminal mode never waits for output the terminal has not read, and keeps it" {
    if (comptime @import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const test_pty = @import("test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;
    const pty = try test_pty.TestPty.open();
    defer pty.close();
    const original = try tcgetattr(pty.slave);
    var raw = original;
    raw.oflag.OPOST = false;
    try tcsetattr(pty.slave, .NOW, raw);
    // Nothing reads the master: write until the terminal takes no more.
    const nonblocking = @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true }));
    for ([_]std.posix.fd_t{ pty.slave, pty.master }) |fd| {
        const flags = std.c.fcntl(fd, std.c.F.GETFL, @as(c_int, 0));
        try std.testing.expect(flags >= 0);
        try std.testing.expectEqual(@as(c_int, 0), std.c.fcntl(fd, std.c.F.SETFL, flags | nonblocking));
    }
    const chunk: [512]u8 = @splat('x');
    var queued: usize = 0;
    while (true) {
        const n = std.c.write(pty.slave, &chunk, chunk.len);
        if (n <= 0) break;
        queued += @intCast(n);
    }
    try std.testing.expect(queued > 0);

    // TCSAFLUSH waited here until something read all of it.
    try setTerminalMode(pty.slave, original);

    var buf: [4096]u8 = undefined;
    var read_back: usize = 0;
    while (read_back < queued) {
        var fds = [_]std.posix.pollfd{.{ .fd = pty.master, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&fds, 5000) == 0) break;
        const n = std.c.read(pty.master, &buf, buf.len);
        if (n <= 0) break;
        read_back += @intCast(n);
    }
    try std.testing.expectEqual(queued, read_back);
}

test "terminal attributes of a regular file report not a terminal" {
    // `tcgetattr` and `tcsetattr` are POSIX: a Windows console carries one
    // mode word per handle, and `term_mode.zig` reads that instead.
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "plain", .{});
    defer file.close(std.testing.io);
    try std.testing.expectError(error.NotATerminal, tcgetattr(file.handle));
    try std.testing.expectError(
        error.NotATerminal,
        tcsetattr(file.handle, .NOW, std.mem.zeroes(std.posix.termios)),
    );
}

test "terminal attributes of a closed descriptor are an error, not a panic" {
    // `tcgetattr` and `tcsetattr` are POSIX: a Windows console carries one
    // mode word per handle, and `term_mode.zig` reads that instead.
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "plain", .{});
    defer file.close(std.testing.io);
    // Closed, near the top of the file limit where opens rarely land; dup() if F_DUPFD fails.
    const floor: c_int = @intCast(@min((try std.posix.getrlimit(.NOFILE)).cur -| 1, 900));
    var closed = std.c.fcntl(file.handle, std.posix.F.DUPFD, floor);
    if (closed < 0) closed = std.c.dup(file.handle);
    try std.testing.expect(closed >= 0);
    try std.testing.expectEqual(@as(c_int, 0), std.c.close(closed));

    try std.testing.expectError(error.NotATerminal, tcgetattr(closed));
    try std.testing.expectError(
        error.NotATerminal,
        tcsetattr(closed, .NOW, std.mem.zeroes(std.posix.termios)),
    );
}

test "terminal attributes with an invalid action are an error, not a panic" {
    // `tcgetattr` and `tcsetattr` are POSIX: a Windows console carries one
    // mode word per handle, and `term_mode.zig` reads that instead.
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;
    // macOS libc refuses the action with EINVAL before any ioctl. On Linux
    // the action selects the ioctl itself, so there is no safe invalid one.
    if (comptime !builtin.target.os.tag.isDarwin()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "plain", .{});
    defer file.close(std.testing.io);
    try std.testing.expectError(
        error.Unexpected,
        tcsetattr(file.handle, @fromBackingInt(99), std.mem.zeroes(std.posix.termios)),
    );
}

pub fn makeDirRecursive(path: []const u8) !void {
    const zio = getIo();
    if (std.Io.Dir.path.isAbsolute(path)) {
        std.Io.Dir.createDirAbsolute(zio, path, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => {
                if (std.Io.Dir.path.dirname(path)) |parent| try makeDirRecursive(parent);
                // Another thread or process may have created it since the first attempt.
                std.Io.Dir.createDirAbsolute(zio, path, .default_dir) catch |retry_err| switch (retry_err) {
                    error.PathAlreadyExists => {},
                    else => return retry_err,
                };
            },
        };
    } else {
        std.Io.Dir.cwd().createDirPath(zio, path) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
    }
}

/// Errors that resolving a path may report, so both platform branches agree on
/// one set and every caller can switch on the same names.
pub const RealpathError = error{
    FileNotFound,
    NotDir,
    SymLinkLoop,
    AccessDenied,
    PermissionDenied,
    NameTooLong,
    BadPathName,
    InputOutput,
    OutOfMemory,
    Unexpected,
};

/// The real path of the folder absolute `path` names, when this process can
/// open it now; null otherwise. Caller owns the result.
pub fn realFolderAlloc(alloc: std.mem.Allocator, path: []const u8) error{OutOfMemory}!?[]u8 {
    if (!std.Io.Dir.path.isAbsolute(path)) return null;
    var dir = std.Io.Dir.openDirAbsolute(getIo(), path, .{}) catch return null;
    dir.close(getIo());
    return realpathAlloc(alloc, path) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        // Gone or unreadable since the open: it names no folder now.
        else => null,
    };
}

test "realFolderAlloc resolves a link to the folder it names, and names no folder for a file or a relative path" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(getIo(), "real", .default_dir);
    try tmp.dir.symLink(getIo(), "real", "link", .{ .is_directory = true });
    (try tmp.dir.createFile(getIo(), "file", .{})).close(getIo());
    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const real = try std.Io.Dir.path.join(alloc, &.{ root, "real" });
    defer alloc.free(real);
    const link = try std.Io.Dir.path.join(alloc, &.{ root, "link" });
    defer alloc.free(link);
    const file = try std.Io.Dir.path.join(alloc, &.{ root, "file" });
    defer alloc.free(file);

    const through_link = (try realFolderAlloc(alloc, link)).?;
    defer alloc.free(through_link);
    try std.testing.expectEqualStrings(real, through_link);
    try std.testing.expect((try realFolderAlloc(alloc, file)) == null);
    try std.testing.expect((try realFolderAlloc(alloc, "real")) == null);
}

pub fn realpathAlloc(alloc: std.mem.Allocator, path: []const u8) RealpathError![]u8 {
    if (comptime builtin.target.os.tag == .windows) {
        return windowsRealpathAlloc(alloc, path) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.FileNotFound => error.FileNotFound,
            error.AccessDenied => error.AccessDenied,
            error.PermissionDenied => error.PermissionDenied,
            error.NotDir => error.NotDir,
            error.SymLinkLoop => error.SymLinkLoop,
            error.NameTooLong => error.NameTooLong,
            error.BadPathName => error.BadPathName,
            error.InputOutput => error.InputOutput,
            else => error.Unexpected,
        };
    }
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_z = std.mem.printSentinel(&buf, "{s}", .{path}, 0) catch return error.NameTooLong;
    var result_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const ptr = std.c.realpath(path_z, &result_buf) orelse {
        return switch (std.posix.errno(-1)) {
            .NOENT => error.FileNotFound,
            .NOTDIR => error.NotDir,
            .LOOP => error.SymLinkLoop,
            .ACCES => error.AccessDenied,
            .PERM => error.PermissionDenied,
            .NAMETOOLONG => error.NameTooLong,
            .INVAL => error.BadPathName,
            .IO => error.InputOutput,
            .NOMEM => error.OutOfMemory,
            else => |err| std.posix.unexpectedErrno(err),
        };
    };
    const resolved = std.mem.sliceTo(ptr, 0);
    return alloc.dupe(u8, resolved);
}

/// Resolves `path` to its absolute, canonical form on Windows.
///
/// Resolve the opened handle so junctions and symbolic links cannot retain
/// their lexical workspace path after redirecting to another location.
fn windowsRealpathAlloc(alloc: std.mem.Allocator, path: []const u8) anyerror![]u8 {
    if (path.len == 0) return error.BadPathName;
    var file = try std.Io.Dir.cwd().openFile(getIo(), path, .{
        .allow_directory = true,
        .follow_symlinks = true,
    });
    defer file.close(getIo());
    return windowsHandlePathAlloc(alloc, file.handle);
}

fn handlePathAlloc(alloc: std.mem.Allocator, handle: std.Io.File.Handle) ![]u8 {
    if (comptime builtin.target.os.tag == .macos or builtin.target.os.tag == .ios) {
        // F_GETPATH (macOS fcntl command 50): resolve filesystem path for an fd.
        var path_buf: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
        const rc = std.c.fcntl(handle, @as(c_int, 50), @intFromPtr(&path_buf));
        if (rc == -1) return error.HandlePathUnavailable;
        return alloc.dupe(u8, std.mem.sliceTo(&path_buf, 0));
    } else if (comptime builtin.target.os.tag == .linux) {
        var fd_path_buf: [64:0]u8 = undefined;
        _ = std.mem.printSentinel(&fd_path_buf, "/proc/self/fd/{d}", .{handle}, 0) catch return error.HandlePathUnavailable;
        var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const rc = std.c.readlink(&fd_path_buf, &link_buf, link_buf.len);
        if (rc < 0) return error.HandlePathUnavailable;
        return alloc.dupe(u8, link_buf[0..@intCast(rc)]);
    } else if (comptime builtin.target.os.tag == .windows) {
        return windowsHandlePathAlloc(alloc, handle);
    } else {
        return error.HandlePathUnavailable;
    }
}

/// Resolves the path an open Windows handle names. `FILE_NAME_NORMALIZED`
/// returns the final, fully resolved path, and `VOLUME_NAME_DOS` returns it
/// with the drive letter, which `standardizeWindowsDosPath` then turns into the
/// same form `std.Io.Dir.path.isAbsolute` accepts.
fn windowsHandlePathAlloc(alloc: std.mem.Allocator, handle: std.Io.File.Handle) ![]u8 {
    var wide_buf: [windows_path_max_wide]u16 = undefined;
    const flags: u32 = 0x0 | 0x0; // FILE_NAME_NORMALIZED | VOLUME_NAME_DOS
    const len = windows_path.GetFinalPathNameByHandleW(
        handle,
        &wide_buf,
        wide_buf.len,
        flags,
    );
    // A zero return, or one past the buffer, means the path did not fit.
    if (len == 0 or len >= wide_buf.len) return error.HandlePathUnavailable;
    return standardizeWindowsDosPath(alloc, wide_buf[0..len]);
}

/// `MAX_PATH` plus room for the `\\?\` prefix and a long component, which is
/// what `GetFinalPathNameByHandleW` documents as sufficient for a normalized
/// path. A longer path returns a length past the buffer and fails closed.
const windows_path_max_wide = 32767;

const windows_path = if (builtin.target.os.tag != .windows) struct {} else struct {
    extern "kernel32" fn GetFinalPathNameByHandleW(
        h_file: std.Io.File.Handle,
        lpsz_file_path: [*]u16,
        cch_file_path: u32,
        flags: u32,
    ) callconv(.winapi) u32;
};

/// Converts the extended-length form `GetFinalPathNameByHandleW` returns, such
/// as `\\?\C:\Users\example`, into the plain `C:\Users\example` that
/// `std.Io.Dir.path` treats as absolute. The `\\?\UNC\server\share` form
/// maps to `\\server\share`.
fn standardizeWindowsDosPath(alloc: std.mem.Allocator, wide: []const u16) ![]u8 {
    const extended_prefix = [_]u16{ '\\', '\\', '?', '\\' };
    const unc_prefix = [_]u16{ 'U', 'N', 'C', '\\' };
    var body = wide;
    if (wide.len >= extended_prefix.len and std.mem.eql(u16, wide[0..extended_prefix.len], &extended_prefix)) {
        body = wide[extended_prefix.len..];
        // `\\?\UNC\server\share` becomes `\\server\share`.
        if (body.len >= unc_prefix.len and std.mem.eql(u16, body[0..unc_prefix.len], &unc_prefix)) {
            const path = try std.unicode.utf16LeToUtf8Alloc(alloc, body[unc_prefix.len..]);
            defer alloc.free(path);
            return std.mem.concat(alloc, u8, &.{ "\\\\", path });
        }
    }
    return std.unicode.utf16LeToUtf8Alloc(alloc, body);
}

/// Returns absolute path evidence reported by an already-open regular file
/// handle. The caller owns the returned path. Deleted or otherwise
/// unresolvable handles fail closed.
pub fn openedFilePathAlloc(alloc: std.mem.Allocator, file: std.Io.File) ![]u8 {
    const stat = try file.stat(getIo());
    // Windows leaves nlink at zero for handles opened without backup intent,
    // which is the ordinary case. It is "not reported", not "deleted": let
    // handlePathAlloc decide whether the handle has usable path evidence.
    if (stat.kind != .file or (builtin.target.os.tag != .windows and stat.nlink == 0)) return error.HandlePathUnavailable;
    const path = try handlePathAlloc(alloc, file.handle);
    errdefer alloc.free(path);
    if (!std.Io.Dir.path.isAbsolute(path)) return error.HandlePathUnavailable;
    if (comptime builtin.target.os.tag == .linux) {
        if (std.mem.endsWith(u8, path, " (deleted)")) return error.HandlePathUnavailable;
    }
    return path;
}

pub fn dirRealpathAlloc(alloc: std.mem.Allocator, dir: std.Io.Dir, sub_path: []const u8) ![]u8 {
    if (comptime builtin.target.os.tag == .macos or builtin.target.os.tag == .ios) {
        const dir_path = handlePathAlloc(alloc, dir.handle) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.FileNotFound,
        };
        if (sub_path.len == 0) return dir_path;
        defer alloc.free(dir_path);
        const joined = try std.Io.Dir.path.join(alloc, &.{ dir_path, sub_path });
        defer alloc.free(joined);
        return realpathAlloc(alloc, joined);
    } else if (comptime builtin.target.os.tag == .linux) {
        const dir_path = handlePathAlloc(alloc, dir.handle) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.FileNotFound,
        };
        if (sub_path.len == 0) return dir_path;
        defer alloc.free(dir_path);
        const joined = try std.Io.Dir.path.join(alloc, &.{ dir_path, sub_path });
        defer alloc.free(joined);
        return realpathAlloc(alloc, joined);
    } else if (comptime builtin.target.os.tag == .windows) {
        const dir_path = handlePathAlloc(alloc, dir.handle) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.FileNotFound,
        };
        if (sub_path.len == 0) return dir_path;
        defer alloc.free(dir_path);
        const joined = try std.Io.Dir.path.join(alloc, &.{ dir_path, sub_path });
        defer alloc.free(joined);
        return realpathAlloc(alloc, joined);
    } else if (comptime builtin.target.os.tag == .wasi) {
        if (std.Io.Dir.path.isAbsolute(sub_path)) return alloc.dupe(u8, sub_path);
        return std.Io.Dir.path.resolveAlloc(alloc, &.{sub_path});
    } else {
        @compileError("dirRealpathAlloc not implemented for this OS");
    }
}

fn writeTempFile(dir: std.Io.Dir, name: []const u8, content: []const u8) !void {
    var file = try dir.createFile(getIo(), name, .{ .truncate = true });
    defer file.close(getIo());
    try file.writeStreamingAll(getIo(), content);
}

fn readTempFile(alloc: std.mem.Allocator, dir: std.Io.Dir, name: []const u8, max_bytes: usize) ![]u8 {
    var file = try dir.openFile(getIo(), name, .{});
    defer file.close(getIo());
    return readFileToEnd(alloc, &file, max_bytes);
}

test "getenv returns null before setEnvironMap" {
    const previous = global_environ;
    global_environ = null;
    defer global_environ = previous;

    try std.testing.expect(getenv("FX_IO_TEST") == null);
}

test "getenv returns set value after setEnvironMap" {
    const previous = global_environ;
    global_environ = null;
    defer global_environ = previous;

    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();
    try environ.put("FX_IO_TEST", "present");

    setEnvironMap(&environ);
    try std.testing.expectEqualStrings("present", getenv("FX_IO_TEST").?);
    global_environ = null;
}

test "homeDir accepts only an absolute HOME" {
    const previous = global_environ;
    defer global_environ = previous;

    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();
    setEnvironMap(&environ);
    try std.testing.expect(homeDir() == null);

    for ([_][]const u8{ "", "relative/home", "./home", "~" }) |value| {
        try environ.put("HOME", value);
        try std.testing.expect(homeDir() == null);
        // The raw value stays available to code that passes it on.
        try std.testing.expectEqualStrings(value, getenv("HOME").?);
    }

    try environ.put("HOME", "/Users/example");
    try std.testing.expectEqualStrings("/Users/example", homeDir().?);
}

test "environMap returns borrowed process environment map" {
    const previous = global_environ;
    global_environ = null;
    defer global_environ = previous;

    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();
    try environ.put("FX_CORE2_IO_TEST", "present");

    setEnvironMap(&environ);
    const borrowed = environMap().?;
    try std.testing.expectEqualStrings("present", borrowed.get("FX_CORE2_IO_TEST").?);
    global_environ = null;
}

test "cloneEnvironMap falls back to the test runner environment" {
    const previous_map = global_environ;
    const previous_block = global_environ_block;
    const previous_raw = global_raw_environ;
    global_environ = null;
    global_environ_block = null;
    global_raw_environ = null;
    defer {
        global_environ = previous_map;
        global_environ_block = previous_block;
        global_raw_environ = previous_raw;
    }

    var expected = try std.process.Environ.createMap(std.testing.environ, std.testing.allocator);
    defer expected.deinit();
    var cloned = try cloneEnvironMap(std.testing.allocator);
    defer cloned.deinit();
    try std.testing.expectEqualStrings(expected.get("PATH").?, cloned.get("PATH").?);
}

test "resetEnvironForTest gives child processes the test runner environment again" {
    const previous_map = global_environ;
    const previous_block = global_environ_block;
    const previous_raw = global_raw_environ;
    const previous_libc = global_libc_environ;
    defer {
        global_environ = previous_map;
        global_environ_block = previous_block;
        global_raw_environ = previous_raw;
        global_libc_environ = previous_libc;
    }

    var empty = std.process.Environ.Map.init(std.testing.allocator);
    defer empty.deinit();
    setEnvironMap(&empty);
    resetEnvironForTest();

    try std.testing.expect(environMap() == null);
    try std.testing.expect(getenv("PATH") == null);
    var expected = try std.process.Environ.createMap(std.testing.environ, std.testing.allocator);
    defer expected.deinit();
    var cloned = try cloneEnvironMap(std.testing.allocator);
    defer cloned.deinit();
    try std.testing.expectEqual(expected.count(), cloned.count());
    try std.testing.expectEqualStrings(expected.get("PATH").?, cloned.get("PATH").?);
}

test "cloneEnvironMap owns an independent copy of map environment state" {
    const previous_map = global_environ;
    const previous_block = global_environ_block;
    const previous_raw = global_raw_environ;
    defer {
        global_environ = previous_map;
        global_environ_block = previous_block;
        global_raw_environ = previous_raw;
    }

    var source = std.process.Environ.Map.init(std.testing.allocator);
    defer source.deinit();
    try source.put("PATH", "/map/bin");
    setEnvironMap(&source);

    var cloned = try cloneEnvironMap(std.testing.allocator);
    defer cloned.deinit();
    try source.put("PATH", "/changed");
    try std.testing.expectEqualStrings("/map/bin", cloned.get("PATH").?);
}

test "cloneEnvironMap copies installed block environment state" {
    if (comptime @import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const previous_map = global_environ;
    const previous_block = global_environ_block;
    const previous_raw = global_raw_environ;
    defer {
        global_environ = previous_map;
        global_environ_block = previous_block;
        global_raw_environ = previous_raw;
    }

    var source = std.process.Environ.Map.init(std.testing.allocator);
    defer source.deinit();
    try source.put("HOME", "/block/home");
    const block = try source.createPosixBlock(std.testing.allocator, .{});
    defer block.deinit(std.testing.allocator);
    setEnvironBlock(block);

    var cloned = try cloneEnvironMap(std.testing.allocator);
    defer cloned.deinit();
    try std.testing.expectEqualStrings("/block/home", cloned.get("HOME").?);
}

test "cloneEnvironMap copies installed raw environment state" {
    const previous_map = global_environ;
    const previous_block = global_environ_block;
    const previous_raw = global_raw_environ;
    defer {
        global_environ = previous_map;
        global_environ_block = previous_block;
        global_raw_environ = previous_raw;
    }

    const raw_entries = [_:null]?[*:0]const u8{
        "PATH=/raw/bin",
        "HOME=/raw/home",
    };
    setRawEnviron(@ptrCast(&raw_entries));

    var cloned = try cloneEnvironMap(std.testing.allocator);
    defer cloned.deinit();
    try std.testing.expectEqualStrings("/raw/bin", cloned.get("PATH").?);
    try std.testing.expectEqualStrings("/raw/home", cloned.get("HOME").?);
}

test "libc environment lookups follow a host that grows the environment" {
    // `setenv` and `unsetenv` are POSIX; the Windows C runtime has neither.
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;
    if (comptime !builtin.link_libc) return error.SkipZigTest;
    const libc = struct {
        extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
        extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    };
    const previous_map = global_environ;
    const previous_block = global_environ_block;
    const previous_raw = global_raw_environ;
    const previous_libc = global_libc_environ;
    defer {
        global_environ = previous_map;
        global_environ_block = previous_block;
        global_raw_environ = previous_raw;
        global_libc_environ = previous_libc;
    }
    setLibcEnviron();

    const count = 200;
    var names: [count][32:0]u8 = undefined;
    var set: usize = 0;
    defer for (names[0..set]) |*name| {
        _ = libc.unsetenv(name);
    };
    // Enough new names that libc moves its array, as a host's writes do.
    while (set < count) : (set += 1) {
        const written = try std.mem.print(names[set][0..31], "FX_IO_LIVE_ENV_{d}", .{set});
        names[set][written.len] = 0;
        try std.testing.expectEqual(@as(c_int, 0), libc.setenv(&names[set], "live", 1));
    }

    try std.testing.expectEqualStrings("live", getenv("FX_IO_LIVE_ENV_0").?);
    try std.testing.expectEqualStrings("live", getenv("FX_IO_LIVE_ENV_199").?);
    try std.testing.expect(getenv("FX_IO_LIVE_ENV_MISSING") == null);

    var cloned = try cloneEnvironMap(std.testing.allocator);
    defer cloned.deinit();
    try std.testing.expectEqualStrings("live", cloned.get("FX_IO_LIVE_ENV_150").?);
}

test "only an absolute path counts as a path from the environment" {
    try std.testing.expectEqualStrings("/tmp/held", absolutePath("/tmp/held").?);
    try std.testing.expect(absolutePath(null) == null);
    try std.testing.expect(absolutePath("") == null);
    try std.testing.expect(absolutePath("held") == null);
    try std.testing.expect(absolutePath("./held") == null);
    try std.testing.expect(absolutePath("../held") == null);
}

test "readFileToEnd: file under cap returns full content" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(tmp.dir, "under.txt", "0123456789");

    const data = try readTempFile(alloc, tmp.dir, "under.txt", 100);
    defer alloc.free(data);
    try std.testing.expectEqual(@as(usize, 10), data.len);
    try std.testing.expectEqualStrings("0123456789", data);
}

test "readFileToEnd: file at exact cap returns error.StreamTooLong" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(tmp.dir, "exact.txt", "0123456789");

    if (readTempFile(alloc, tmp.dir, "exact.txt", 10)) |data| {
        defer alloc.free(data);
        try std.testing.expect(false);
    } else |err| {
        try std.testing.expectEqual(error.StreamTooLong, err);
    }
}

test "readRegularFile reads a regular file under the cap and reports one at the cap as too large" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "small", .data = "hello" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "at-cap", .data = "abcd" });
    const dir = try dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(dir);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const small = try std.Io.Dir.path.join(arena.allocator(), &.{ dir, "small" });
    const at_cap = try std.Io.Dir.path.join(arena.allocator(), &.{ dir, "at-cap" });

    switch (readRegularFile(arena.allocator(), small, 16)) {
        .bytes => |bytes| try std.testing.expectEqualStrings("hello", bytes),
        else => return error.TestExpectedBytes,
    }
    try std.testing.expect(std.meta.activeTag(readRegularFile(arena.allocator(), at_cap, 4)) == .too_large);
}

test "readRegularFile reports a missing path as missing and a directory as unreadable" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "folder");
    const dir = try dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(dir);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const missing = try std.Io.Dir.path.join(arena.allocator(), &.{ dir, "absent" });
    const folder = try std.Io.Dir.path.join(arena.allocator(), &.{ dir, "folder" });

    try std.testing.expect(std.meta.activeTag(readRegularFile(arena.allocator(), missing, 16)) == .missing);
    try std.testing.expect(std.meta.activeTag(readRegularFile(arena.allocator(), folder, 16)) == .unreadable);
}

test "readRegularFile refuses a FIFO at once instead of waiting for a writer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(dir);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fifo = try std.Io.Dir.path.join(arena.allocator(), &.{ dir, "fifo" });
    const fifo_z = try arena.allocator().allocSentinel(u8, fifo.len, 0);
    @memcpy(fifo_z, fifo);
    if (posix_symbols.mkfifo(fifo_z, 0o600) != 0) return error.SkipZigTest;

    try std.testing.expect(std.meta.activeTag(readRegularFile(arena.allocator(), fifo, 1024)) == .unreadable);
}

test "readFileToEnd: file over cap returns error.StreamTooLong" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(tmp.dir, "over.txt", "0123456789");

    if (readTempFile(alloc, tmp.dir, "over.txt", 9)) |data| {
        defer alloc.free(data);
        try std.testing.expect(false);
    } else |err| {
        try std.testing.expectEqual(error.StreamTooLong, err);
    }
}

test "readFileToEndZ returns null-terminated slice" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(tmp.dir, "sentinel.txt", "hello");

    var file = try tmp.dir.openFile(getIo(), "sentinel.txt", .{});
    defer file.close(getIo());
    const data = try readFileToEndZ(alloc, &file, 100);
    defer alloc.free(data);
    try std.testing.expectEqual(@as(usize, 5), data.len);
    try std.testing.expectEqualStrings("hello", data);
    try std.testing.expectEqual(@as(u8, 0), data.ptr[data.len]);
}

test "timestamp wrappers return plausible real-clock values" {
    try std.testing.expect(milliTimestamp() > 0);
    try std.testing.expect(nanoTimestamp() > 0);
}

test "writeFileAtomic replaces file content and leaves no temp file behind" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const file_path = try std.Io.Dir.path.join(alloc, &.{ root, "state.json" });
    defer alloc.free(file_path);

    try writeFileAtomic(alloc, file_path, "first");
    try writeFileAtomic(alloc, file_path, "second");

    var file = try std.Io.Dir.openFileAbsolute(getIo(), file_path, .{});
    defer file.close(getIo());
    const content = try readFileToEnd(alloc, &file, 128);
    defer alloc.free(content);
    try std.testing.expectEqualStrings("second", content);

    var check_dir = try std.Io.Dir.openDirAbsolute(getIo(), root, .{ .iterate = true });
    defer check_dir.close(getIo());
    var iter = check_dir.iterate();
    var count: usize = 0;
    while (try iter.next(getIo())) |entry| {
        try std.testing.expect(std.mem.find(u8, entry.name, ".tmp.") == null);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), count);
}

test "writeFileAtomic preserves existing file permissions" {
    if (comptime @import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const file_path = try std.Io.Dir.path.join(alloc, &.{ root, "script.sh" });
    defer alloc.free(file_path);

    try writeFileAtomic(alloc, file_path, "first");
    try std.Io.Dir.cwd().setFilePermissions(getIo(), file_path, permissionsForMode(0o755), .{});
    try writeFileAtomic(alloc, file_path, "second");

    const stat = try std.Io.Dir.cwd().statFile(getIo(), file_path, .{});
    if (comptime modeIsEnforced) try std.testing.expectEqual(@as(std.posix.mode_t, 0o755), stat.permissions.toMode() & 0o777);
}

test "copyFileAtomic copies through temp file and cleans up" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const source_path = try std.Io.Dir.path.join(alloc, &.{ root, "source.txt" });
    defer alloc.free(source_path);
    const dest_path = try std.Io.Dir.path.join(alloc, &.{ root, "dest.txt" });
    defer alloc.free(dest_path);

    try writeFileAtomic(alloc, source_path, "source");
    try copyFileAtomic(alloc, source_path, dest_path);

    var file = try std.Io.Dir.openFileAbsolute(getIo(), dest_path, .{});
    defer file.close(getIo());
    const content = try readFileToEnd(alloc, &file, 128);
    defer alloc.free(content);
    try std.testing.expectEqualStrings("source", content);

    var check_dir = try std.Io.Dir.openDirAbsolute(getIo(), root, .{ .iterate = true });
    defer check_dir.close(getIo());
    var iter = check_dir.iterate();
    while (try iter.next(getIo())) |entry| {
        try std.testing.expect(std.mem.find(u8, entry.name, ".tmp.") == null);
    }
}

test "FXC-2533: copyFileAtomic refuses a FIFO source at once instead of waiting for a writer" {
    if (comptime @import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const fifo = try std.Io.Dir.path.joinZ(alloc, &.{ root, "source.fifo" });
    defer alloc.free(fifo);
    try testing_fifo.makeFifo(fifo.ptr);
    const dest_path = try std.Io.Dir.path.join(alloc, &.{ root, "dest.txt" });
    defer alloc.free(dest_path);

    var guard: testing_fifo.WriterGuard = .{};
    try guard.start(fifo.ptr);
    defer guard.finish();

    const result = copyFileAtomic(alloc, fifo, dest_path);
    if (guard.fired.load(.seq_cst)) return error.FifoOpenBlocked;
    try std.testing.expectError(error.NotRegularFile, result);
}

test "copyFileAtomic failed replacement leaves existing destination intact" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const source_path = try std.Io.Dir.path.join(alloc, &.{ root, "source.txt" });
    defer alloc.free(source_path);
    const dest_dir = try std.Io.Dir.path.join(alloc, &.{ root, "dest" });
    defer alloc.free(dest_dir);

    try writeFileAtomic(alloc, source_path, "source");
    try std.Io.Dir.cwd().createDirPath(getIo(), dest_dir);
    if (copyFileAtomic(alloc, source_path, dest_dir)) {
        return error.TestExpectedError;
    } else |_| {}

    var check_dir = try std.Io.Dir.openDirAbsolute(getIo(), root, .{ .iterate = true });
    defer check_dir.close(getIo());
    var iter = check_dir.iterate();
    while (try iter.next(getIo())) |entry| {
        try std.testing.expect(std.mem.find(u8, entry.name, ".tmp.") == null);
    }
}

test "dirRealpathAlloc resolves tmp file" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(tmp.dir, "resolved.txt", "content");

    const resolved = try dirRealpathAlloc(alloc, tmp.dir, "resolved.txt");
    defer alloc.free(resolved);
    try std.testing.expect(std.Io.Dir.path.isAbsolute(resolved));
    try std.testing.expect(std.mem.endsWith(u8, resolved, std.Io.Dir.path.sep_str ++ "resolved.txt"));
}

test "realpathAlloc on nonexistent path returns FileNotFound" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const missing = try std.Io.Dir.path.join(alloc, &.{ root, "missing-realpath-target" });
    defer alloc.free(missing);

    try std.testing.expectError(error.FileNotFound, realpathAlloc(alloc, missing));
}

test "Windows realpath resolves file and directory links to their targets" {
    if (comptime @import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(getIo(), "target", .default_dir);
    try tmp.dir.writeFile(getIo(), .{ .sub_path = "target/file.txt", .data = "content" });
    tmp.dir.symLink(getIo(), "target", "linked-dir", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied, error.OperationUnsupported => return error.SkipZigTest,
        else => return err,
    };
    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.Io.Dir.path.join(alloc, &.{ root, "linked-dir/file.txt" });
    defer alloc.free(path);
    const expected = try std.Io.Dir.path.join(alloc, &.{ root, "target/file.txt" });
    defer alloc.free(expected);
    const actual = try realpathAlloc(alloc, path);
    defer alloc.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
}

test "realpathAlloc distinguishes non-directory and symlink-loop paths" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(tmp.dir, "file", "content");
    try tmp.dir.symLink(getIo(), "loop", "loop", .{});
    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const not_dir = try std.Io.Dir.path.join(alloc, &.{ root, "file/child" });
    defer alloc.free(not_dir);
    const loop = try std.Io.Dir.path.join(alloc, &.{ root, "loop/child" });
    defer alloc.free(loop);

    try std.testing.expectError(error.NotDir, realpathAlloc(alloc, not_dir));
    try std.testing.expectError(error.SymLinkLoop, realpathAlloc(alloc, loop));
}

const DurableFailureState = struct {
    fail_temp_sync: bool = false,
    fail_parent_sync: bool = false,
    lock_attempts: usize = 0,
    now_ms: i64 = 0,
};

fn testDurableSyncFile(ctx: ?*anyopaque, file: std.Io.File) anyerror!void {
    const state: *DurableFailureState = @ptrCast(@alignCast(ctx.?));
    if (state.fail_temp_sync) return error.InjectedSyncFailure;
    try file.sync(getIo());
}

fn testDurableSyncDir(ctx: ?*anyopaque, dir: std.Io.Dir) anyerror!void {
    const state: *DurableFailureState = @ptrCast(@alignCast(ctx.?));
    if (state.fail_parent_sync) return error.InjectedSyncFailure;
    try syncVerifiedDir(dir);
}

fn testLockAlwaysBusy(ctx: ?*anyopaque, _: std.Io.File) anyerror!bool {
    const state: *DurableFailureState = @ptrCast(@alignCast(ctx.?));
    state.lock_attempts += 1;
    return false;
}

fn testLockUnsupported(_: ?*anyopaque, _: std.Io.File) anyerror!bool {
    return error.FileLocksUnsupported;
}

fn testLockNow(ctx: ?*anyopaque) i64 {
    const state: *DurableFailureState = @ptrCast(@alignCast(ctx.?));
    return state.now_ms;
}

fn testLockSleep(ctx: ?*anyopaque, millis: u64) void {
    const state: *DurableFailureState = @ptrCast(@alignCast(ctx.?));
    state.now_ms += @intCast(millis);
}

test "durable replace reports pre-rename failure without changing target" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir = VerifiedDir{ .dir = try tmp.dir.openDir(getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer dir.close();
    try durableReplaceVerified(alloc, &dir, "settings.json", "old");

    var state = DurableFailureState{ .fail_temp_sync = true };
    const ops = DurableOps{ .ctx = &state, .sync_file = testDurableSyncFile };
    try std.testing.expectError(
        error.DurableReplacePreRenameFailed,
        durableReplaceVerifiedWithOps(alloc, &dir, "settings.json", "new", ops),
    );

    var file = try dir.dir.openFile(getIo(), "settings.json", .{ .follow_symlinks = false });
    defer file.close(getIo());
    const bytes = try readFileToEnd(alloc, &file, 16);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("old", bytes);
}

test "durable replace can record what stopped it before the rename" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir = VerifiedDir{ .dir = try tmp.dir.openDir(getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer dir.close();
    var state = DurableFailureState{ .fail_temp_sync = true };
    var cause: ?anyerror = null;
    const ops = DurableOps{ .ctx = &state, .sync_file = testDurableSyncFile, .pre_rename_cause = &cause };
    try std.testing.expectError(
        error.DurableReplacePreRenameFailed,
        durableReplaceVerifiedWithOps(alloc, &dir, "marker", "new", ops),
    );
    try std.testing.expectEqual(@as(?anyerror, error.InjectedSyncFailure), cause);
    try std.testing.expectError(error.FileNotFound, dir.dir.statFile(getIo(), "marker", .{ .follow_symlinks = false }));

    // A replace that succeeds records nothing.
    cause = null;
    try durableReplaceVerifiedWithOps(alloc, &dir, "marker", "new", .{ .pre_rename_cause = &cause });
    try std.testing.expectEqual(@as(?anyerror, null), cause);
}

test "durable replace reports post-rename sync failure as indeterminate" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir = VerifiedDir{ .dir = try tmp.dir.openDir(getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer dir.close();
    try durableReplaceVerified(alloc, &dir, "settings.json", "old");

    var state = DurableFailureState{ .fail_parent_sync = true };
    const ops = DurableOps{ .ctx = &state, .sync_dir = testDurableSyncDir };
    try std.testing.expectError(
        error.DurableReplacePostRenameFailed,
        durableReplaceVerifiedWithOps(alloc, &dir, "settings.json", "new", ops),
    );

    var file = try dir.dir.openFile(getIo(), "settings.json", .{ .follow_symlinks = false });
    defer file.close(getIo());
    const bytes = try readFileToEnd(alloc, &file, 16);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("new", bytes);
}

test "private durable file mode is exactly 0600" {
    if (comptime @import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir = VerifiedDir{ .dir = try tmp.dir.openDir(getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer dir.close();
    try durableReplaceVerified(alloc, &dir, "settings.json", "{}\n");

    const stat = try dir.dir.statFile(getIo(), "settings.json", .{ .follow_symlinks = false });
    if (comptime modeIsEnforced) try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
}

test "private durable directory mode is exactly 0700" {
    if (comptime @import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var parent = VerifiedDir{ .dir = try tmp.dir.openDir(getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer parent.close();
    var child = try openOrCreateVerifiedPrivateDir(&parent, "state");
    defer child.close();

    const stat = try child.dir.stat(getIo());
    if (comptime modeIsEnforced) try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), stat.permissions.toMode() & 0o777);
}

test "caller-owned directory can create a verified private child" {
    if (comptime @import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var parent = try tmp.dir.openDir(getIo(), ".", .{ .iterate = true, .follow_symlinks = false });
    defer parent.close(getIo());
    var child = try openOrCreateVerifiedPrivateDirFromDir(parent, "state");
    defer child.close();

    const stat = try child.dir.stat(getIo());
    try std.testing.expectEqual(std.Io.File.Kind.directory, stat.kind);
    if (comptime modeIsEnforced) try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), stat.permissions.toMode() & 0o777);
}

test "caller-owned directory rejects unsafe private children" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(getIo(), .{ .sub_path = "file", .data = "not a directory" });
    try std.testing.expectError(
        error.DurablePathUnsafe,
        openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "file"),
    );

    try tmp.dir.createDir(getIo(), "target", .default_dir);
    tmp.dir.symLink(getIo(), "target", "link", .{ .is_directory = true }) catch |err| {
        if (err == error.AccessDenied) return error.SkipZigTest;
        return err;
    };
    try std.testing.expectError(
        error.DurablePathUnsafe,
        openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "link"),
    );
}

test "a folder that need not be private opens whatever its mode, but never through a symlink" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var parent: VerifiedDir = .{ .dir = try tmp.dir.openDir(getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer parent.close();

    try tmp.dir.createDir(getIo(), "readable", permissionsForMode(0o755));
    try setPathPermissions(tmp.dir, "readable", permissionsForMode(0o755), .{});
    var readable = (try openRealDirIfPresent(&parent, "readable")).?;
    readable.close();
    try std.testing.expect((try openRealDirIfPresent(&parent, "missing")) == null);

    try tmp.dir.writeFile(getIo(), .{ .sub_path = "file", .data = "not a directory" });
    try std.testing.expectError(error.DurablePathUnsafe, openRealDirIfPresent(&parent, "file"));
    tmp.dir.symLink(getIo(), "readable", "link", .{ .is_directory = true }) catch |err| {
        if (err == error.AccessDenied) return error.SkipZigTest;
        return err;
    };
    try std.testing.expectError(error.DurablePathUnsafe, openRealDirIfPresent(&parent, "link"));
}

test "a lock on an older release's file takes one others can read, keeps its mode, and refuses one others can write" {
    // The test writes 0o644 and 0o666 on purpose: Windows has no mode bits,
    // so a file there cannot be made readable-but-not-writable by others.
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = VerifiedDir{ .dir = try tmp.dir.openDir(getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer dir.close();

    try tmp.dir.writeFile(getIo(), .{ .sub_path = "readable.lock", .data = "" });
    var readable = try tmp.dir.openFile(getIo(), "readable.lock", .{});
    try readable.setPermissions(getIo(), .fromMode(0o644));
    readable.close(getIo());
    // The private lock refuses it, as before.
    try std.testing.expectError(error.PrivateStatePermissionsUnsupported, acquireTimedAdvisoryLock(&dir, "readable.lock", 0));
    var lock = try acquireTimedAdvisoryLockOnOlderFile(&dir, "readable.lock", 0);
    lock.release();
    const kept = try tmp.dir.statFile(getIo(), "readable.lock", .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(u32, 0o644), @as(u32, @intCast(kept.permissions.toMode() & 0o777)));

    try tmp.dir.writeFile(getIo(), .{ .sub_path = "shared.lock", .data = "" });
    var shared = try tmp.dir.openFile(getIo(), "shared.lock", .{});
    try shared.setPermissions(getIo(), .fromMode(0o666));
    shared.close(getIo());
    try std.testing.expectError(error.PrivateStatePermissionsUnsupported, acquireTimedAdvisoryLockOnOlderFile(&dir, "shared.lock", 0));

    // A missing one is made private.
    var made = try acquireTimedAdvisoryLockOnOlderFile(&dir, "new.lock", 0);
    made.release();
    const created = try tmp.dir.statFile(getIo(), "new.lock", .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(created.permissions.toMode() & 0o777)));
}

test "timed advisory lock returns busy after deadline" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir = VerifiedDir{ .dir = try tmp.dir.openDir(getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer dir.close();
    var state = DurableFailureState{};
    const ops = LockOps{
        .ctx = &state,
        .try_lock = testLockAlwaysBusy,
        .now_ms = testLockNow,
        .sleep_ms = testLockSleep,
    };

    try std.testing.expectError(
        error.LockBusy,
        acquireTimedAdvisoryLockWithOps(&dir, "settings.lock", 25, ops),
    );
    try std.testing.expect(state.lock_attempts > 1);
}

test "cancellable timed advisory lock stops between busy attempts" {
    const CancelState = struct {
        cancel: *std.atomic.Value(bool),
        now_ms: i64 = 0,

        fn tryLock(_: ?*anyopaque, _: std.Io.File) anyerror!bool {
            return false;
        }

        fn now(raw: ?*anyopaque) i64 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            return self.now_ms;
        }

        fn sleep(raw: ?*anyopaque, millis: u64) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.now_ms += @intCast(millis);
            self.cancel.store(true, .release);
        }
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = VerifiedDir{ .dir = try tmp.dir.openDir(
        getIo(),
        ".",
        .{ .iterate = true, .follow_symlinks = false },
    ) };
    defer dir.close();
    var cancel = std.atomic.Value(bool).init(false);
    var state = CancelState{ .cancel = &cancel };

    try std.testing.expectError(
        error.Cancelled,
        acquireTimedAdvisoryLockCancellableWithOps(
            &dir,
            "credentials.lock",
            2_000,
            &cancel,
            .{
                .ctx = &state,
                .try_lock = CancelState.tryLock,
                .now_ms = CancelState.now,
                .sleep_ms = CancelState.sleep,
            },
        ),
    );
    try std.testing.expectEqual(@as(i64, 10), state.now_ms);
}

test "timed advisory lock reports unsupported without unlocked fallback" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir = VerifiedDir{ .dir = try tmp.dir.openDir(getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer dir.close();
    const ops = LockOps{ .try_lock = testLockUnsupported };

    try std.testing.expectError(
        error.LockUnsupported,
        acquireTimedAdvisoryLockWithOps(&dir, "settings.lock", 25, ops),
    );
}

test "a directory sync closes what a create and rename left behind" {
    // Every durable session write pairs its create and rename with a
    // directory sync. Windows has no `fsync` for a directory, so the handle
    // goes to `NtFlushBuffersFile`; this checks that the call succeeds on a
    // real directory and can be repeated.
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = getIo();

    var created = try tmp.dir.createFile(io, "first.json", .{});
    try created.writeStreamingAll(io, "{}");
    created.close(io);

    var renamed = try tmp.dir.createFile(io, "second.tmp", .{});
    try renamed.writeStreamingAll(io, "{}");
    renamed.close(io);
    try std.Io.Dir.rename(tmp.dir, "second.tmp", tmp.dir, "second.json", io);

    try syncVerifiedDir(tmp.dir);
    // A second flush has nothing left to write and still succeeds, rather
    // than reporting the volume as unable to flush a directory.
    try syncVerifiedDir(tmp.dir);

    const bytes = try tmp.dir.readFileAlloc(io, "second.json", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("{}", bytes);
}
test "FXC-2317: readFileToEnd reads a file that grows between size check and data read without panicking" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const initial: [100]u8 = @splat('A');
    const appended: [200]u8 = @splat('B');
    try writeTempFile(tmp.dir, "growing.bin", &initial);

    const HookState = struct {
        var dir: std.Io.Dir = undefined;
        var err: ?anyerror = null;

        fn append(r: *std.Io.File.Reader) void {
            // Streaming readers intentionally report error.Streaming on getSize;
            // positional readers cache the initial stat size here and underflow.
            _ = r.getSize() catch {};
            var writer_file = dir.openFile(getIo(), "growing.bin", .{ .mode = .write_only }) catch |e| {
                err = e;
                return;
            };
            defer writer_file.close(getIo());
            const end_pos = writer_file.length(getIo()) catch |e| {
                err = e;
                return;
            };
            writer_file.writePositionalAll(getIo(), &appended, end_pos) catch |e| {
                err = e;
            };
        }
    };
    HookState.dir = tmp.dir;
    HookState.err = null;
    test_after_reader_init = HookState.append;
    defer test_after_reader_init = null;

    var reader_file = try tmp.dir.openFile(getIo(), "growing.bin", .{});
    defer reader_file.close(getIo());
    const data = try readFileToEnd(alloc, &reader_file, 4096);
    defer alloc.free(data);
    try std.testing.expectEqual(@as(?anyerror, null), HookState.err);
    try std.testing.expectEqual(@as(usize, initial.len + appended.len), data.len);
    try std.testing.expectEqualSlices(u8, &initial, data[0..initial.len]);
    try std.testing.expectEqualSlices(u8, &appended, data[initial.len..]);

    // If growth crosses max_bytes, the exact cap error is preserved without panicking.
    try writeTempFile(tmp.dir, "growing.bin", &initial);
    var capped_file = try tmp.dir.openFile(getIo(), "growing.bin", .{});
    defer capped_file.close(getIo());
    try std.testing.expectError(error.StreamTooLong, readFileToEnd(alloc, &capped_file, 250));
    try std.testing.expectEqual(@as(?anyerror, null), HookState.err);
}

/// Tests only: the file reader's own buffer is a stack array that no test can see once
/// `readFileToEnd` returns, so this hook gives the reader this one instead.
const SeenReadBuffer = struct {
    var buffer: [read_chunk_bytes]u8 = undefined;

    /// Starts each read with an empty buffer, so one read's bytes never count against the next.
    fn swap(r: *std.Io.File.Reader) void {
        @memset(&buffer, 0);
        r.interface.buffer = &buffer;
    }

    fn holds(needle: []const u8) bool {
        return std.mem.find(u8, &buffer, needle) != null;
    }
};

// A read fills the caller's slice first and the reader's buffer with the rest of what the file
// gives, so the needle lands in the buffer only when it starts past the slice.
const read_buffer_needle = "SECRET_MARK_read_buffer";
const read_buffer_filler: [read_chunk_bytes]u8 = @splat('x');

test "readFileToEnd leaves no byte past its limit in the reader's buffer when the file is too long (R4.8)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(tmp.dir, "login.json", "8 bytes " ++ read_buffer_needle ++ "\n");
    test_after_reader_init = SeenReadBuffer.swap;
    defer test_after_reader_init = null;

    // The one step asks for 8 bytes, so the needle after them goes to the reader's buffer.
    var file = try tmp.dir.openFile(getIo(), "login.json", .{});
    defer file.close(getIo());
    try std.testing.expectError(error.StreamTooLong, readFileToEnd(std.testing.allocator, &file, 8));
    try std.testing.expect(!SeenReadBuffer.holds(read_buffer_needle));
}

test "readFileToEnd leaves none of a file's bytes in the reader's buffer after a whole read (R4.8)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // The first step takes the filler, so the needle after it goes to the reader's buffer.
    const content = read_buffer_filler ++ read_buffer_needle ++ "\n";
    try writeTempFile(tmp.dir, "login.json", content);
    test_after_reader_init = SeenReadBuffer.swap;
    defer test_after_reader_init = null;

    var file = try tmp.dir.openFile(getIo(), "login.json", .{});
    defer file.close(getIo());
    const data = try readFileToEnd(std.testing.allocator, &file, 1024 * 1024);
    defer std.testing.allocator.free(data);
    try std.testing.expectEqualStrings(content, data);
    try std.testing.expect(!SeenReadBuffer.holds(read_buffer_needle));
}

test "FXC-2317: readFileToEnd reads from offset 0 after writing through the same handle" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var file = try tmp.dir.createFile(getIo(), "same.txt", .{ .read = true });
    defer file.close(getIo());
    try file.writeStreamingAll(getIo(), "hello");

    const data = try readFileToEnd(alloc, &file, 64);
    defer alloc.free(data);
    try std.testing.expectEqualStrings("hello", data);
}

test "FXC-2317: readFileToEnd preserves appendRemaining max_bytes boundary at 0, cap, and cap+1" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTempFile(tmp.dir, "empty.txt", "");
    try std.testing.expectError(error.StreamTooLong, readTempFile(alloc, tmp.dir, "empty.txt", 0));

    try writeTempFile(tmp.dir, "ten.txt", "0123456789");
    try std.testing.expectError(error.StreamTooLong, readTempFile(alloc, tmp.dir, "ten.txt", 10));
    try std.testing.expectError(error.StreamTooLong, readTempFile(alloc, tmp.dir, "ten.txt", 9));
    const ok = try readTempFile(alloc, tmp.dir, "ten.txt", 11);
    defer alloc.free(ok);
    try std.testing.expectEqualStrings("0123456789", ok);
}

test "FXC-2317: readFileToEnd reads a Linux /proc file whose reported size is 0" {
    if (comptime builtin.target.os.tag != .linux) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var file = try std.Io.Dir.openFileAbsolute(getIo(), "/proc/self/status", .{});
    defer file.close(getIo());
    try std.testing.expectEqual(@as(u64, 0), (try file.stat(getIo())).size);

    const data = try readFileToEnd(alloc, &file, 1 << 20);
    defer alloc.free(data);
    try std.testing.expect(std.mem.startsWith(u8, data, "Name:"));
}

test "FXC-2444: readFileToEnd reads files of 8191, 8192 and 8193 bytes whole" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cases = [_]struct { name: []const u8, size: usize }{
        .{ .name = "block-minus-one.bin", .size = 8191 },
        .{ .name = "block.bin", .size = 8192 },
        .{ .name = "block-plus-one.bin", .size = 8193 },
    };
    for (cases) |case| {
        const bytes = try alloc.alloc(u8, case.size);
        defer alloc.free(bytes);
        for (bytes, 0..) |*byte, i| byte.* = @intCast(i % 251);
        try writeTempFile(tmp.dir, case.name, bytes);
        const data = try readTempFile(alloc, tmp.dir, case.name, 1 << 20);
        defer alloc.free(data);
        try std.testing.expectEqualSlices(u8, bytes, data);
    }
}

test "FXC-2444: readFileToEnd reads a file of about three blocks" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = try alloc.alloc(u8, 3 * 8192 + 17);
    defer alloc.free(bytes);
    for (bytes, 0..) |*byte, i| byte.* = @intCast(i % 251);
    try writeTempFile(tmp.dir, "three-blocks.bin", bytes);
    const data = try readTempFile(alloc, tmp.dir, "three-blocks.bin", 1 << 20);
    defer alloc.free(data);
    try std.testing.expectEqualSlices(u8, bytes, data);
}

test "FXC-2444: readFileToEnd returns an empty file under a positive cap" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(tmp.dir, "empty.txt", "");
    const data = try readTempFile(alloc, tmp.dir, "empty.txt", 64);
    defer alloc.free(data);
    try std.testing.expectEqual(@as(usize, 0), data.len);
}

test "FXC-2444: readFileToEnd reads an unseekable pipe after its write end closes" {
    if (comptime @import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer _ = std.c.close(pipe[0]);
    var read_end: std.Io.File = .{ .handle = pipe[0], .flags = .{ .nonblocking = false } };
    var write_end: std.Io.File = .{ .handle = pipe[1], .flags = .{ .nonblocking = false } };
    const payload: [9000]u8 = @splat('p');
    try write_end.writeStreamingAll(getIo(), &payload);
    _ = std.c.close(pipe[1]);

    const data = try readFileToEnd(std.testing.allocator, &read_end, 1 << 20);
    defer std.testing.allocator.free(data);
    try std.testing.expectEqualSlices(u8, &payload, data);
}

test "FXC-2444: readFileToEnd makes no second reservation after a short read" {
    const testing_allocator = @import("testing_allocator.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bytes: [8000]u8 = @splat('d');
    try writeTempFile(tmp.dir, "near-chunk.bin", &bytes);
    var file = try tmp.dir.openFile(getIo(), "near-chunk.bin", .{});
    defer file.close(getIo());
    // Counts allocations on `no_resize`, so no allocation grows or shrinks in
    // place on any platform: the first step's reservation is one allocation and
    // the owned copy at the end is the other. A second reservation after the
    // short read would be a third.
    const CountAllocs = struct {
        allocs: usize = 0,

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
        }
        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.allocs += 1;
            return testing_allocator.no_resize.rawAlloc(len, alignment, ret_addr);
        }
        fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
            return false;
        }
        fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
            return null;
        }
        fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            testing_allocator.no_resize.rawFree(memory, alignment, ret_addr);
        }
    };
    var counting: CountAllocs = .{};
    const data = try readFileToEnd(counting.allocator(), &file, 64 * 1024);
    defer counting.allocator().free(data);
    try std.testing.expectEqualSlices(u8, &bytes, data);
    try std.testing.expectEqual(@as(usize, 2), counting.allocs);
}

/// Holds each standard stream the parent left closed open on /dev/null,
/// read-only, so no file fx opens later takes its number. A write meant for a
/// closed stdout then fails, instead of landing in that file, such as the
/// session store's lock, and a read of a closed stdin ends at once. Call it
/// before fx opens anything.
pub fn reserveClosedStandardStreams() void {
    if (comptime !builtin.link_libc or builtin.target.os.tag == .windows) return;
    for ([_]std.c.fd_t{ 0, 1, 2 }) |fd| {
        if (std.c.fcntl(fd, std.c.F.GETFD) != -1) continue;
        // `open` returns the lowest free number, which is `fd` once the
        // closed streams below it are held.
        const held = std.c.open("/dev/null", .{ .ACCMODE = .RDONLY });
        if (held < 0) return;
        if (held != fd) {
            _ = std.c.dup2(held, fd);
            _ = std.c.close(held);
        }
    }
}

test "an async call on a process Io runs on a worker while fx's own tasks hold every CPU" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{ .async_limit = process_async_limit });
    defer threaded.deinit();
    const io = threaded.io();

    // As many held tasks as the CPU count, past std's default limit of one
    // less, as fx's helper tasks can be while a request connects.
    var release: std.Io.Event = .unset;
    const Hold = struct {
        fn run(gate: *std.Io.Event, held_io: std.Io) void {
            gate.wait(held_io) catch {};
        }
    };
    var held: [64]std.Io.Future(void) = undefined;
    const count = @min(std.Thread.getCpuCount() catch 1, held.len);
    var started: usize = 0;
    defer {
        release.set(io);
        for (held[0..started]) |*future| future.await(io);
    }
    while (started < count) : (started += 1) {
        held[started] = try io.concurrent(Hold.run, .{ &release, io });
    }

    const Probe = struct {
        fn run() std.Thread.Id {
            return std.Thread.getCurrentId();
        }
    };
    var probe = io.async(Probe.run, .{});
    try std.testing.expect(probe.await(io) != std.Thread.getCurrentId());
}
