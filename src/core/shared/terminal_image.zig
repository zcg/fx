//! Which inline image protocol the terminal understands.
//!
//! An image in a terminal is not text: the terminal has to be told to draw
//! pixels over the character grid. There is no single standard, so fx asks the
//! environment and picks the one protocol the terminal names, in the order the
//! terminals themselves are most specific about it:
//!
//! - Kitty's graphics protocol (`KITTY_WINDOW_ID`, or `TERM` naming a kitty
//!   derivative, or ELYTerminal's own `ELY_*` variables). It draws a real
//!   raster image and reflows it on resize.
//! - iTerm2's `OSC 1337 File=`. WezTerm and mintty also accept it.
//! - Sixel (`DECDMAC`-era raster), which xterm and mlterm speak.
//! - Nothing. The caller falls back to a text badge, which is what every
//!   terminal can show.
//!
//! Detection is by environment only. There is no reliable capability query for
//! graphics, and sending a probe to a terminal that does not understand it
//! prints garbage into the middle of the conversation; a terminal that ignores
//! the query would also leave fx waiting before its first frame.

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("io.zig");

pub const Protocol = enum {
    kitty,
    iterm2,
    sixel,
    none,

    /// Whether `renderInline` can draw pixels for this protocol.
    pub fn drawsImages(self: Protocol) bool {
        return self != .none;
    }
};

/// Pick the protocol from the environment. `getenv` is a parameter so a host
/// that supplies its own environment, such as the WebAssembly runtime, answers
/// for itself.
///
/// The environment is only a hint, and it is the whole answer here: tool
/// images ask the terminal separately through the non-blocking theme monitor
/// query (`image_protocol.zig`), while this environment choice covers the
/// pasted-image preview.
/// Whether a value answers `get(name)`, directly or through a pointer to the
/// struct that declares it.
fn hasGet(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |pointer| hasGet(pointer.child),
        else => std.meta.hasFn(T, "get"),
    };
}

/// Reads one variable through whatever `detect` was handed.
///
/// A caller passes either a bare `getenv(name)` function, which production does,
/// or a value that carries the variables and answers through `get`, which is
/// what a test uses to describe one terminal exactly. Zig has no bound-method
/// value to hold either one, so the choice is made here on every read.
fn readEnv(environment: anytype, name: []const u8) ?[]const u8 {
    if (comptime hasGet(@TypeOf(environment))) return environment.get(name);
    return environment(name);
}

pub fn detect(environment: anytype) Protocol {
    // Kitty sets KITTY_WINDOW_ID in every kitty window, including ones started
    // over ssh, so it is the most direct signal there is.
    if (readEnv(environment, "KITTY_WINDOW_ID")) |value| {
        if (value.len != 0) return .kitty;
    }
    // A terminal that reports itself through TERM, which is what a kitty
    // derivative or a kitty-compatible multiplexer does.
    if (readEnv(environment, "TERM")) |term| {
        if (mentions(term, "kitty") or mentions(term, "ghostty")) return .kitty;
    }
    // ELYTerminal draws Kitty graphics while calling itself an xterm, so its
    // own variables are the only signal it gives. `ELY_CMD_PROMPT` is set in
    // every one of its shells.
    if (readEnv(environment, "ELY_CMD_PROMPT") != null) return .kitty;
    if (readEnv(environment, "ELY_TERMINAL") != null) return .kitty;
    // Windows Terminal speaks Sixel rather than Kitty, and marks itself with
    // `WT_SESSION` in every tab.
    if (readEnv(environment, "WT_SESSION") != null) return .sixel;
    // WezTerm and mintty both answer to iTerm2's protocol.
    if (readEnv(environment, "TERM_PROGRAM")) |program| {
        if (std.ascii.eqlIgnoreCase(program, "iTerm.app") or
            std.ascii.eqlIgnoreCase(program, "WezTerm") or
            std.ascii.eqlIgnoreCase(program, "mintty"))
        {
            return .iterm2;
        }
    }
    if (readEnv(environment, "WEZTERM_EXECUTABLE")) |value| {
        if (value.len != 0) return .iterm2;
    }
    if (readEnv(environment, "TERM")) |term| {
        if (mentionsSixel(term)) return .sixel;
    }
    return .none;
}

fn mentions(term: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return false;
    if (term.len < needle.len) return false;
    var index: usize = 0;
    while (index + needle.len <= term.len) : (index += 1) {
        if (std.ascii.eqlIgnoreCase(term[index..][0..needle.len], needle)) return true;
    }
    return false;
}

fn mentionsSixel(term: []const u8) bool {
    return mentions(term, "sixel") or mentions(term, "mlterm") or
        mentions(term, "xterm-direct") or mentions(term, "yaft");
}

/// The protocol for this process.
pub fn current() Protocol {
    if (comptime builtin.target.os.tag == .wasi) return .none;
    return detect(envLookup);
}

fn envLookup(name: []const u8) ?[]const u8 {
    return io_mod.getenv(name);
}

/// The environment variables the terminal protocol detection reads, filled in
/// per test case so each one reads as the terminal it describes.
const Env = struct {
    kitty_window: ?[]const u8 = null,
    term: ?[]const u8 = null,
    term_program: ?[]const u8 = null,
    wezterm: ?[]const u8 = null,
    ely_cmd_prompt: ?[]const u8 = null,
    ely_terminal: ?[]const u8 = null,
    wt_session: ?[]const u8 = null,

    /// Answers one variable by name, which is the shape `detect` reads.
    pub fn get(self: *const Env, name: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, name, "KITTY_WINDOW_ID")) return self.kitty_window;
        if (std.mem.eql(u8, name, "TERM")) return self.term;
        if (std.mem.eql(u8, name, "TERM_PROGRAM")) return self.term_program;
        if (std.mem.eql(u8, name, "WEZTERM_EXECUTABLE")) return self.wezterm;
        if (std.mem.eql(u8, name, "ELY_CMD_PROMPT")) return self.ely_cmd_prompt;
        if (std.mem.eql(u8, name, "ELY_TERMINAL")) return self.ely_terminal;
        if (std.mem.eql(u8, name, "WT_SESSION")) return self.wt_session;
        return null;
    }
};

test "kitty wins when the window id or the terminal name says so" {
    // `detect` takes a bare `get(name)` callable, so this fixture keeps the
    // variables in one place and answers from whichever case filled it in,
    // so each case reads as the terminal it describes.
    var env = Env{ .kitty_window = "1" };
    try std.testing.expectEqual(Protocol.kitty, detect(env));

    env = .{ .term = "xterm-kitty" };
    try std.testing.expectEqual(Protocol.kitty, detect(env));

    env = .{ .term = "xterm-ghostty" };
    try std.testing.expectEqual(Protocol.kitty, detect(env));

    env = .{ .ely_terminal = "1" };
    try std.testing.expectEqual(Protocol.kitty, detect(env));

    env = .{ .term_program = "iTerm.app" };
    try std.testing.expectEqual(Protocol.iterm2, detect(env));

    env = .{ .term_program = "WezTerm" };
    try std.testing.expectEqual(Protocol.iterm2, detect(env));

    env = .{ .wezterm = "/usr/bin/wezterm" };
    try std.testing.expectEqual(Protocol.iterm2, detect(env));

    env = .{ .term = "xterm-sixel" };
    try std.testing.expectEqual(Protocol.sixel, detect(env));

    env = .{ .term = "xterm-256color" };
    try std.testing.expectEqual(Protocol.none, detect(env));

    env = .{};
    try std.testing.expectEqual(Protocol.none, detect(env));
}
