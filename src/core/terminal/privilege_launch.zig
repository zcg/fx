const std = @import("std");
const builtin = @import("builtin");

const command_classification = @import("../shell_command/command_classification.zig");

/// A command that would wait for a console this process does not have.
///
/// A `shell` call runs without a terminal: its stdin is closed, and nothing
/// answers a console prompt. On Windows, `sudo` is a launcher: with `--inline`
/// it hands the command to a console it starts for the elevation prompt, and a
/// process with no console to run in waits for that prompt forever. The call
/// then reports neither success nor failure until its timeout, which is worse
/// than a refusal: the turn loses the time and learns nothing.
///
/// Linux and macOS `sudo` read the password from `/dev/tty`, so with no terminal
/// it fails immediately with `a terminal is required`, which the model can read.
/// It is only Windows that waits, so only Windows refuses here.
pub const PrivilegedLaunch = struct {
    /// The command as it was written, for the refusal to name what to change.
    text: []const u8,
};

/// The Windows `sudo` flags that make it wait for a console.
///
/// `--inline` runs the command in the calling terminal, which needs one to run
/// in; `--disable-input` and `-N`/`--new-window` start their own console and wait
/// for it. All three block when there is no console to hand the command to.
const windows_sudo_waiting_flags = [_][]const u8{
    "--inline",
    "--disable-input",
    "-N",
    "--new-window",
};

/// Finds a command that would block waiting for a console this call does not
/// have, or null when the command can run unattended.
pub fn find(command: []const u8) ?PrivilegedLaunch {
    if (comptime builtin.target.os.tag != .windows) return null;
    var cursor: usize = 0;
    while (command_classification.nextCommandArgument(command, cursor, .word)) |token| {
        cursor = token.end;
        if (!std.mem.eql(u8, token.text, "sudo") and
            !std.mem.eql(u8, token.text, "sudo.exe")) continue;
        if (waitingSudoSuffix(command, token.end)) |suffix| return .{ .text = suffix };
    }
    return null;
}

/// The command text after a `sudo` whose flags wait for a console, or null when
/// this one does not.
fn waitingSudoSuffix(command: []const u8, start: usize) ?[]const u8 {
    var cursor = start;
    var saw_waiting_flag = false;
    while (command_classification.nextCommandArgument(command, cursor, .word)) |token| {
        cursor = token.end;
        if (std.mem.eql(u8, token.text, "--")) break;
        if (std.mem.startsWith(u8, token.text, "-")) {
            for (windows_sudo_waiting_flags) |flag| {
                if (std.mem.eql(u8, token.text, flag)) saw_waiting_flag = true;
            }
            // `-u alice` / `--user=alice` name the target user, not the command;
            // skip the separate value form so `alice` is not read as the command.
            if (std.mem.eql(u8, token.text, "-u") or
                std.mem.eql(u8, token.text, "--user") or
                std.mem.eql(u8, token.text, "-g") or
                std.mem.eql(u8, token.text, "--group"))
            {
                if (command_classification.nextCommandArgument(command, cursor, .word)) |value| cursor = value.end;
            }
            continue;
        }
        // The first word that is not a flag or a flag's value is the command.
        if (!saw_waiting_flag) return null;
        return command[token.start..];
    }
    return null;
}

test "a Windows sudo that waits for a console is found" {
    if (comptime builtin.target.os.tag != .windows) return error.SkipZigTest;
    for ([_][]const u8{
        "sudo --inline cmd /c ver",
        "sudo -N cmd /c ver",
        "sudo --disable-input cmd /c ver",
        "sudo -u alice --inline cmd /c ver",
        "sudo --user bob -N cmd /c ver",
        "echo hi && sudo --inline cmd /c ver",
        "cd /d/tmp; sudo --new-window cmd /c ver",
    }) |command| {
        try std.testing.expect(find(command) != null);
    }
    // A plain `sudo` has no flag that starts a console; its own failure is
    // readable, so it stays allowed.
    for ([_][]const u8{
        "sudo cmd /c ver",
        "echo hi",
    }) |command| {
        try std.testing.expect(find(command) == null);
    }
}
