const std = @import("std");
const builtin = @import("builtin");

const io_mod = @import("../shared/io.zig");
const shell_resolver = @import("shell_resolver.zig");

/// What a POSIX shell said about a command before it ran, and where.
///
/// `did_not_run` is what makes this worth a round trip: `-c` runs the commands
/// before the syntax error, so a refusal after the fact reports side effects
/// the model cannot undo. Checking first moves that answer to before the first
/// line runs.
pub const ParseFailure = struct {
    /// The shell's own message, trimmed. It names the line and the character
    /// it was looking for, which is what the model needs to fix its quoting.
    message: []const u8,
    /// The line the shell stopped on, counted the way its message counts.
    line: ?u32 = null,
};

/// Whether a command is worth spending a syntax check on.
///
/// A check costs one process launch, and startup latency is a product budget,
/// so only a command that opens quoting at all is checked. A command with no
/// quote character cannot be missing one, and the common `git status` or `ls`
/// keeps its single launch.
fn opensQuoting(command: []const u8) bool {
    return std.mem.findAny(u8, command, "'\"`") != null;
}

/// Runs `<shell> -n` on `command` and returns what it said when the command
/// cannot parse.
///
/// The shell parses without running anything, so this is safe for any command,
/// including one that would delete files: `-n` reads the text and stops.
///
/// A shell this cannot check returns null, so an unusual host keeps exactly the
/// behavior it had. `alloc` owns the returned message.
pub fn preflight(
    alloc: std.mem.Allocator,
    shell_path: []const u8,
    command: []const u8,
) std.mem.Allocator.Error!?ParseFailure {
    if (comptime builtin.target.os.tag == .wasi) return null;
    if (!opensQuoting(command)) return null;
    const kind = shell_resolver.shellKind(shell_path) orelse return null;
    const noexec_flag = switch (kind) {
        .bash, .zsh => "-n",
        // PowerShell and cmd have no parse-only mode; their own diagnostics
        // arrive before anything runs, so nothing is gained by launching twice.
        .pwsh, .powershell, .cmd => return null,
    };

    const argv = [_][]const u8{ shell_path, noexec_flag, "-c", command };
    const child = std.process.run(alloc, io_mod.getIo(), .{
        .argv = &argv,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A check that cannot run must not block the command: the command's own
        // result is the authority on whether it works.
        else => return null,
    };
    defer alloc.free(child.stdout);
    defer alloc.free(child.stderr);
    if (child.term == .exited and child.term.exited == 0) return null;

    const text = diagnosticText(child.stderr, child.stdout);
    if (text.len == 0) return null;
    return .{
        .message = try alloc.dupe(u8, text),
        .line = lineNumber(text),
    };
}

/// The shell's explanation of the parse failure.
///
/// A shell writes the reason on stderr, but `-n` with a command that parses is
/// silent, so any output at all on a failing run is its reason. When stderr is
/// empty the reader is given stdout, which some builds use instead.
fn diagnosticText(stderr: []const u8, stdout: []const u8) []const u8 {
    const first = if (std.mem.trim(u8, stderr, " \t\r\n").len != 0) stderr else stdout;
    const trimmed = std.mem.trim(u8, first, " \t\r\n");
    // The message is one line: the shell writes the position and the reason
    // there, and everything after it is the same failure restated.
    const end = std.mem.findScalar(u8, trimmed, '\n') orelse trimmed.len;
    return std.mem.trim(u8, trimmed[0..end], " \t\r\n");
}

/// The line the shell named, as in `line 4: unexpected EOF`.
///
/// The count is 1-based and starts at the first line of the command, which is
/// how the model numbers the lines it wrote.
fn lineNumber(message: []const u8) ?u32 {
    const marker = "line ";
    const at = std.mem.find(u8, message, marker) orelse return null;
    const digits = message[at + marker.len ..];
    var end: usize = 0;
    while (end < digits.len and std.ascii.isDigit(digits[end])) : (end += 1) {}
    if (end == 0) return null;
    return std.fmt.parseInt(u32, digits[0..end], 10) catch null;
}

test "a command that opens quoting is worth checking" {
    try std.testing.expect(opensQuoting("echo 'hi'"));
    try std.testing.expect(opensQuoting("echo \"hi\""));
    try std.testing.expect(opensQuoting("cat <<'EOF'"));
    try std.testing.expect(!opensQuoting("git status"));
    try std.testing.expect(!opensQuoting("ls -la"));
}

test "the shell's line number is read from its message" {
    try std.testing.expectEqual(
        @as(?u32, 4),
        lineNumber("/usr/bin/bash: -c: line 4: unexpected EOF while looking for matching ``'"),
    );
    try std.testing.expectEqual(
        @as(?u32, 12),
        lineNumber("bash: line 12: unexpected EOF while looking for matching `\"'"),
    );
    try std.testing.expectEqual(@as(?u32, null), lineNumber("bash: syntax error"));
}

test "the diagnostic is the first line of the shell's own text" {
    try std.testing.expectEqualStrings(
        "bash: line 2: unexpected EOF",
        diagnosticText("bash: line 2: unexpected EOF\nsecond line\n", ""),
    );
    try std.testing.expectEqualStrings(
        "zsh: parse error",
        diagnosticText("", "zsh: parse error\n"),
    );
    try std.testing.expectEqualStrings("", diagnosticText("", ""));
}

test "preflight refuses a command the shell cannot parse" {
    const alloc = std.testing.allocator;
    // The login shell this host actually runs commands with, so the test covers
    // the shell a model reaches here rather than one only some hosts have.
    var buffer: [4096]u8 = undefined;
    const shell_path = shell_resolver.configuredLoginShellInto(&buffer) orelse return error.SkipZigTest;
    if (shell_resolver.shellKind(shell_path) != .bash) return error.SkipZigTest;

    // A command that opens a quote it never closes, which is the shape that
    // reached a real session: the heredoc closes, then a nested command line
    // leaves a delimiter open.
    const bad = "cat > /tmp/fx-preflight-ok.txt <<'EOF'\nok\nEOF\necho \"say `hi\" ; sleep 1";
    const found = (try preflight(alloc, shell_path, bad)) orelse return error.TestExpectedRefusal;
    defer alloc.free(found.message);
    try std.testing.expect(std.mem.find(u8, found.message, "unexpected EOF") != null);
    try std.testing.expect(found.line != null);

    // A command that parses is accepted silently, including an ordinary one and
    // a heredoc whose body is another language.
    try std.testing.expect(try preflight(alloc, shell_path, "echo hi") == null);
    try std.testing.expect(try preflight(alloc, shell_path, "cat <<'EOF'\nhi\nEOF\necho done") == null);
    try std.testing.expect(try preflight(alloc, shell_path, "python - <<'PY'\nprint('it s fine')\nPY") == null);
}
