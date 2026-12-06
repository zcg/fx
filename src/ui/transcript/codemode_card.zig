//! A pi-style card for one codemode call, drawn from data the transcript
//! already holds: the script the call ran, the nested tool calls its result
//! lists, and the output it produced.
//!
//! The card is standalone on purpose. It touches no store, allocates only what
//! the caller frees with `Card.deinit`, and reports one `.entry` line of
//! provenance per row, all on the call's own row (`entry_id`,
//! `.tool_status`, `.group_child`), so the transcript can attach the card to
//! that row without a block kind of its own. Every row is terminal-safe (the
//! script and the result are model- or file-written text) and fits `cols`
//! columns, a clipped row ending in `…`.

const std = @import("std");
const assistant_presentation = @import("../../core/agent/assistant_presentation.zig");
const display_width = @import("../../core/shared/display_width.zig");
const result_store = @import("../../core/session/result_store.zig");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const types = @import("../../core/shared/types.zig");
const render_engine = @import("../render_engine.zig");

const Allocator = std.mem.Allocator;
const transcript_blocks = render_engine.transcript_blocks;
const LineProvenance = transcript_blocks.LineProvenance;
const Styles = transcript_blocks.Styles;

/// The script lines a collapsed card shows before `... (N more lines)`.
const collapsed_script_lines: usize = 10;
/// The nested calls a collapsed card shows before `... (N earlier calls)`.
const collapsed_calls: usize = 8;
/// The output lines a collapsed card shows. Expanded shows every line.
const collapsed_output_lines: usize = 5;
/// The indent of the nested-call and output rows, and of a clipping note.
const body_indent: usize = 2;
const body_indent_text = "  ";
/// The script's language, which names the code panel and picks its highlighter.
const script_language = "javascript";
const success_summary_title = "Nested tool calls (not undone):";
const failure_summary_title = "Nested tool calls before failure (not undone):";
/// The summary's line for calls the record dropped; counted, never drawn.
const overflow_call_prefix = "- ...";

/// One codemode call's card: the rows that draw it, in order.
pub const Card = struct {
    /// The card's rows, each ending with a newline. No row is wider than the
    /// `cols` its input named, counting display width and ignoring styling.
    bytes: []u8,
    /// One provenance per row, in the same order as the rows in `bytes`.
    lines: []transcript_blocks.LineProvenance,

    pub fn deinit(self: *Card, alloc: Allocator) void {
        alloc.free(self.bytes);
        alloc.free(self.lines);
        self.* = undefined;
    }
};

/// What the transcript already knows about one codemode call.
pub const Input = struct {
    /// The entry of the call whose row draws the card. Every row's provenance
    /// names it, so the card belongs to that row and needs no block kind.
    entry_id: u32,
    /// The call's `arguments_json.script`. A missing, empty, or blank script
    /// draws no card at all, so `render` returns null.
    script: []const u8,
    /// Whether the card draws its own `● Codemode` header. The compact row
    /// replaces its status line, so it needs one; Ctrl+O already has the
    /// call's row above and passes false.
    show_header: bool = true,
    /// The saved result handle, when the full output was externalized. A
    /// collapsed card names it so the reader can open the rest.
    result_handle: ?[]const u8 = null,
    /// Whether the tool cut the result. A clean preview of a cut result still
    /// needs the handle note, because the preview is not the whole output.
    result_truncated: bool = false,
    /// The tool's result body, when the call has one. The nested-call summary
    /// it may carry is parsed unless `detail_json` supplies the calls, and the
    /// rest of it is the output.
    result: ?[]const u8 = null,
    /// The call's structured detail snapshot, when the recorded call kept one:
    /// `{"script": "...", "calls": [{"name", "args", "status",
    /// "duration_ms", "error"}]}`. Preferred over `result`'s own summary for
    /// the nested calls; the result body still supplies the output.
    detail_json: ?[]const u8 = null,
    /// The call's outcome, when known. A failure adds its word to the header.
    outcome: ?types.ToolOutcomeKind = null,
    /// Show every script line, nested call, and output line instead of the
    /// first few of each.
    expanded: bool = false,
    /// The columns the card may use. A card still draws at zero by treating
    /// the width as one column, so its rows never carry styling alone.
    cols: u16,
    styles: Styles = .{},
};

/// Draws one codemode card, or null when the call ran no script.
///
/// The rows, in order: the header, the syntax-highlighted script, the nested
/// calls its result lists, then the output. The nested-call summary is drawn
/// as rows of its own, never as text, and the rest of the result is the
/// output: everything after the summary block's blank line, or the whole
/// result when it lists no calls. The caller owns the card.
pub fn render(alloc: Allocator, input: Input) !?Card {
    if (std.mem.trim(u8, input.script, " \t\r\n").len == 0) return null;
    const width: u16 = @max(input.cols, 1);
    const provenance: LineProvenance = .{ .entry = .{
        .entry_id = input.entry_id,
        .entry_class = .tool_status,
        .projection_part = .group_child,
    } };

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var rows: std.ArrayList(LineProvenance) = .empty;
    errdefer rows.deinit(alloc);

    if (input.show_header) try appendHeader(alloc, &out, &rows, input, provenance, width);

    // The script is model-written. Keep its lines and tabs, but show every
    // other control byte as its escape so it cannot move the terminal cursor,
    // change the title, or write the clipboard.
    const safe_script = try alloc.print("{f}", .{text_utils.terminalSafeText(input.script)});
    defer alloc.free(safe_script);
    // A tab counts as zero cells in width math but expands in the terminal, so
    // normalize it before the panel measures and clips its rows.
    const script = try replaceTabs(alloc, safe_script);
    defer alloc.free(script);
    const script_lines = scriptLineCount(script);
    const shown_script_lines = if (input.expanded) script_lines else @min(script_lines, collapsed_script_lines);
    if (shown_script_lines > 0) {
        var hidden_script_rows: usize = 0;
        try appendScript(
            alloc,
            &out,
            &rows,
            firstScriptLines(script, shown_script_lines),
            // A panel spends one row on each border, so the cap covers the
            // ten script rows plus that chrome before it hides content.
            if (input.expanded) null else collapsed_script_lines + 2,
            &hidden_script_rows,
            input.styles,
            provenance,
            width,
        );
        // A generated script is often one long line: the panel wraps it into
        // many rows, so the collapsed cap counts rendered rows, not source
        // lines, and the note names every row it hid.
        if (!input.expanded) hidden_script_rows += script_lines - shown_script_lines;
        if (hidden_script_rows > 0) {
            const note = try alloc.print("... ({d} more lines; Ctrl+O for all)", .{hidden_script_rows});
            defer alloc.free(note);
            try appendPlainRow(alloc, &out, &rows, note, input.styles, provenance, width);
        }
    }

    // A structured snapshot is the call's own record of its nested calls, so
    // it wins over the text summary; the result body still supplies the output.
    var calls: std.ArrayList(NestedCall) = .empty;
    defer calls.deinit(alloc);
    var summary_calls: std.ArrayList(NestedCall) = .empty;
    defer summary_calls.deinit(alloc);
    var detail_document: ?std.json.Parsed(std.json.Value) = null;
    defer if (detail_document) |*document| document.deinit();

    // A large result carries the model-facing stored-result wrapper around its
    // preview. The wrapper is plumbing, never card content.
    const body = if (input.result) |raw| result_store.storedPreview(raw) orelse raw else null;
    const externalized = body != null and body.?.ptr != input.result.?.ptr;
    const result = try parseResult(alloc, body, &summary_calls);
    var detail_overflow = false;
    const calls_from_detail = try parseDetailCalls(alloc, input.detail_json, &detail_document, &calls, &detail_overflow);
    if (!calls_from_detail) try calls.appendSlice(alloc, summary_calls.items);

    // Calls past the record's cap have no row, so the flag stands for them.
    const overflow = detail_overflow or (!calls_from_detail and result.overflow);
    const shown_calls = if (input.expanded) calls.items.len else @min(calls.items.len, collapsed_calls);
    const first_shown = calls.items.len - shown_calls;
    if (first_shown > 0) {
        const note = try alloc.print("... ({d} earlier calls; Ctrl+O for all)", .{first_shown});
        defer alloc.free(note);
        try appendPlainRow(alloc, &out, &rows, note, input.styles, provenance, width);
    }
    const script_settled = input.outcome != null and input.outcome.? != .deferred;
    for (calls.items[first_shown..]) |call| {
        try appendCallRow(alloc, &out, &rows, call, input.styles, input.expanded, script_settled, provenance, width);
    }
    if (overflow) {
        try appendPlainRow(alloc, &out, &rows, "... (more calls not recorded)", input.styles, provenance, width);
    }

    var output_budget: usize = if (input.expanded) std.math.maxInt(usize) else collapsed_output_lines;
    const before_style = if (input.outcome == .failed) input.styles.notice_error_style else input.styles.system_notice_text_style;
    const before_complete = try appendOutput(alloc, &out, &rows, result.before, &output_budget, input.styles, before_style, provenance, width);
    const after_complete = try appendOutput(alloc, &out, &rows, result.after, &output_budget, input.styles, input.styles.system_notice_text_style, provenance, width);
    if (!before_complete or !after_complete) {
        try appendPlainRow(alloc, &out, &rows, "... (more output; Ctrl+O for all)", input.styles, provenance, width);
    }

    // The body is right below in Ctrl+O, and a small inline result needs no
    // pointer; only a collapsed card with spilled output names the handle.
    if (!input.expanded and (externalized or input.result_truncated)) if (input.result_handle) |handle| {
        if (handle.len > 0) {
            const note = try alloc.print("Full output: {f}", .{text_utils.terminalSafe(handle)});
            defer alloc.free(note);
            try appendPlainRow(alloc, &out, &rows, note, input.styles, provenance, width);
        }
    };

    const bytes = try out.toOwnedSlice(alloc);
    errdefer alloc.free(bytes);
    return .{
        .bytes = bytes,
        .lines = try rows.toOwnedSlice(alloc),
    };
}

fn appendHeader(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    rows: *std.ArrayList(LineProvenance),
    input: Input,
    provenance: LineProvenance,
    width: u16,
) !void {
    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(alloc);
    try row.appendSlice(alloc, input.styles.system_notice_label_style);
    try row.appendSlice(alloc, "● ");
    try row.appendSlice(alloc, input.styles.reset_style);
    try row.appendSlice(alloc, input.styles.system_notice_text_style);
    try row.appendSlice(alloc, "Codemode");
    try row.appendSlice(alloc, input.styles.reset_style);
    if (outcomeSuffix(input.styles, input.outcome)) |suffix| {
        try row.appendSlice(alloc, input.styles.dim_style);
        try row.appendSlice(alloc, " · ");
        try row.appendSlice(alloc, input.styles.reset_style);
        try row.appendSlice(alloc, suffix.style);
        try row.appendSlice(alloc, suffix.word);
        try row.appendSlice(alloc, input.styles.reset_style);
    }
    try appendStyledRow(alloc, out, rows, row.items, input.styles.reset_style, provenance, width);
}

/// The header's word for an outcome that is worth saying, with the style it
/// reads in. A completed or deferred call says nothing: the card itself shows
/// that the call ran.
fn outcomeSuffix(styles: Styles, outcome: ?types.ToolOutcomeKind) ?struct { word: []const u8, style: []const u8 } {
    return switch (outcome orelse return .{ .word = "running", .style = styles.dim_style }) {
        .completed, .deferred => null,
        .failed => .{ .word = "failed", .style = styles.red_style },
        .denied => .{ .word = "denied", .style = styles.dim_style },
        .cancelled => .{ .word = "cancelled", .style = styles.dim_style },
    };
}

/// The script as a syntax-highlighted code panel. `code` is the whole script
/// or its visible prefix, so the panel's borders close around what is drawn.
fn appendScript(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    rows: *std.ArrayList(LineProvenance),
    code: []const u8,
    max_rows: ?usize,
    hidden_rows: *usize,
    styles: Styles,
    provenance: LineProvenance,
    width: u16,
) !void {
    const panel = try transcript_blocks.renderCodeBlockForTranscriptThemed(alloc, assistant_presentation.CodeBlockPayload{
        .language = @constCast(script_language),
        .code = @constCast(code),
    }, width, styles.code_highlight_theme);
    defer alloc.free(panel);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, panel, "\n"), '\n');
    var shown: usize = 0;
    while (lines.next()) |line| {
        if (max_rows) |limit| if (shown >= limit) {
            hidden_rows.* += 1;
            continue;
        };
        try appendStyledRow(alloc, out, rows, line, styles.reset_style, provenance, width);
        shown += 1;
    }
}

fn appendCallRow(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    rows: *std.ArrayList(LineProvenance),
    call: NestedCall,
    styles: Styles,
    expanded: bool,
    script_settled: bool,
    provenance: LineProvenance,
    width: u16,
) !void {
    const kind = callKind(call.outcome, script_settled);
    const name = try alloc.print("{f}", .{text_utils.terminalSafe(call.name)});
    defer alloc.free(name);
    const args_limit: usize = if (expanded) std.math.maxInt(usize) else 80;
    const safe_args = try alloc.print("{f}", .{text_utils.terminalSafeTextLine(call.args)});
    defer alloc.free(safe_args);
    const no_args = safe_args.len == 0 or std.mem.eql(u8, std.mem.trim(u8, safe_args, " "), "{}");
    const args_text = if (no_args)
        try alloc.dupe(u8, "")
    else if (display_width.visibleWidthIgnoringAnsi(safe_args) > args_limit)
        try alloc.print("{s}...", .{display_width.prefixByWidthIgnoringAnsi(safe_args, args_limit - 3)})
    else
        try alloc.dupe(u8, safe_args);
    defer alloc.free(args_text);
    const outcome_label = if (kind == .stopped and std.mem.eql(u8, call.outcome, "running"))
        "interrupted"
    else
        call.outcome;
    const detail = if (call.duration_text.len > 0)
        try alloc.print("{f} ({f})", .{ text_utils.terminalSafe(outcome_label), text_utils.terminalSafe(call.duration_text) })
    else if (call.duration_ms) |millis| blk: {
        const duration = try durationLabel(alloc, millis);
        defer alloc.free(duration);
        break :blk try alloc.print("{f} ({s})", .{ text_utils.terminalSafe(outcome_label), duration });
    } else try alloc.print("{f}", .{text_utils.terminalSafe(outcome_label)});
    defer alloc.free(detail);

    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(alloc);
    try row.appendSlice(alloc, body_indent_text);
    try row.appendSlice(alloc, callMarkerStyle(styles, kind));
    try row.appendSlice(alloc, callMarker(kind));
    try row.appendSlice(alloc, styles.reset_style);
    try row.append(alloc, ' ');
    try row.appendSlice(alloc, styles.system_notice_text_style);
    try row.appendSlice(alloc, name);
    try row.appendSlice(alloc, styles.reset_style);
    if (args_text.len > 0) {
        try row.append(alloc, ' ');
        try row.appendSlice(alloc, styles.dim_style);
        try row.appendSlice(alloc, args_text);
        try row.appendSlice(alloc, styles.reset_style);
    }
    try row.append(alloc, ' ');
    try row.appendSlice(alloc, styles.dim_style);
    try row.appendSlice(alloc, detail);
    try row.appendSlice(alloc, styles.reset_style);
    try appendStyledRow(alloc, out, rows, row.items, styles.reset_style, provenance, width);

    if (call.error_text.len > 0) {
        var error_row: std.ArrayList(u8) = .empty;
        defer error_row.deinit(alloc);
        const safe_error = try alloc.print("{f}", .{text_utils.terminalSafe(call.error_text)});
        defer alloc.free(safe_error);
        try error_row.appendSlice(alloc, "    ");
        const error_style = switch (kind) {
            .failed => styles.notice_error_style,
            .stopped => styles.notice_warning_style,
            .running, .ok => styles.notice_error_style,
        };
        try error_row.appendSlice(alloc, error_style);
        try error_row.appendSlice(alloc, safe_error);
        try error_row.appendSlice(alloc, styles.reset_style);
        try appendStyledRow(alloc, out, rows, error_row.items, styles.reset_style, provenance, width);
    }
}

const CallKind = enum { running, ok, failed, stopped };

/// What a call's status word means: `ok` ran, `failure`, `error`, and `failed`
/// broke, and anything else never finished. An unknown word reads as stopped,
/// the cautious choice, since the call did not report success.
fn callKind(outcome: []const u8, script_settled: bool) CallKind {
    // A settled script cannot leave a nested call running: the bridge stops
    // publishing, so the last snapshot is the call's terminal state.
    if (std.mem.eql(u8, outcome, "running")) return if (script_settled) .stopped else .running;
    if (std.mem.eql(u8, outcome, "ok")) return .ok;
    if (std.mem.eql(u8, outcome, "failure") or
        std.mem.eql(u8, outcome, "failed") or
        std.mem.eql(u8, outcome, "error")) return .failed;
    return .stopped;
}

fn callMarker(kind: CallKind) []const u8 {
    return switch (kind) {
        .running => "…",
        .ok => "✓",
        .failed => "✗",
        .stopped => "⊘",
    };
}

fn callMarkerStyle(styles: Styles, kind: CallKind) []const u8 {
    return switch (kind) {
        .running => styles.notice_warning_style,
        .ok => styles.notice_success_style,
        .failed => styles.red_style,
        .stopped => styles.dim_style,
    };
}

/// The output's rows, wrapped to the card's width, until the budget runs out.
/// False means the budget cut the text, so the caller can say where the rest
/// is. A zero budget draws nothing.
fn appendOutput(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    rows: *std.ArrayList(LineProvenance),
    text: []const u8,
    budget: *usize,
    styles: Styles,
    line_style: []const u8,
    provenance: LineProvenance,
    width: u16,
) !bool {
    var start: usize = 0;
    while (start < text.len) {
        if (budget.* == 0) return false;
        const end = std.mem.findScalarPos(u8, text, start, '\n') orelse text.len;
        const line = std.mem.trimEnd(u8, text[start..end], "\r");
        if (!try appendOutputRow(alloc, out, rows, line, budget, styles, line_style, provenance, width)) return false;
        start = if (end < text.len) end + 1 else text.len;
    }
    return true;
}

/// Writes one logical output line as as many wrapped rows as it needs, and
/// false when the row budget ran out inside it.
fn appendOutputRow(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    rows: *std.ArrayList(LineProvenance),
    line: []const u8,
    budget: *usize,
    styles: Styles,
    line_style: []const u8,
    provenance: LineProvenance,
    width: u16,
) !bool {
    // The result is model- and file-written text: its escapes become visible
    // text here, and only the styles this card adds reach the terminal.
    const safe_line = try alloc.print("{f}", .{text_utils.terminalSafe(line)});
    defer alloc.free(safe_line);
    const safe = try replaceTabs(alloc, safe_line);
    defer alloc.free(safe);
    const limit = budgetAfterIndent(width);
    if (safe.len == 0) {
        if (budget.* == 0) return false;
        try appendOutputPiece(alloc, out, rows, "", styles, line_style, provenance, width);
        budget.* -= 1;
        return true;
    }
    var rest = safe;
    while (rest.len > 0) {
        if (budget.* == 0) return false;
        var piece = display_width.prefixByWidth(rest, limit);
        if (piece.len == 0) {
            const rune = display_width.decodeNextRune(rest, 0);
            piece = rest[0..@min(@max(rune.len, 1), rest.len)];
        }
        try appendOutputPiece(alloc, out, rows, piece, styles, line_style, provenance, width);
        budget.* -= 1;
        rest = rest[piece.len..];
    }
    return true;
}

/// `ms` below a second as milliseconds, otherwise one decimal of seconds, as
/// pi formats a nested call's duration.
fn durationLabel(alloc: Allocator, ms: u64) ![]u8 {
    if (ms < 1000) return alloc.print("{d}ms", .{ms});
    const tenths = (ms % 1000 + 50) / 100;
    if (tenths >= 10) return alloc.print("{d}.0s", .{ms / 1000 + 1});
    return alloc.print("{d}.{d}s", .{ ms / 1000, tenths });
}

fn replaceTabs(alloc: Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, text.len);
    for (text) |byte| {
        if (byte == '\t') {
            try out.appendSlice(alloc, "    ");
        } else {
            try out.append(alloc, byte);
        }
    }
    return out.toOwnedSlice(alloc);
}

fn appendOutputPiece(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    rows: *std.ArrayList(LineProvenance),
    piece: []const u8,
    styles: Styles,
    line_style: []const u8,
    provenance: LineProvenance,
    width: u16,
) !void {
    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(alloc);
    try row.appendSlice(alloc, body_indent_text);
    try row.appendSlice(alloc, line_style);
    try row.appendSlice(alloc, piece);
    try row.appendSlice(alloc, styles.reset_style);
    try appendStyledRow(alloc, out, rows, row.items, styles.reset_style, provenance, width);
}

/// A dim note under the rows it counts, such as `... (4 earlier calls; Ctrl+O for all)`.
fn appendPlainRow(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    rows: *std.ArrayList(LineProvenance),
    text: []const u8,
    styles: Styles,
    provenance: LineProvenance,
    width: u16,
) !void {
    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(alloc);
    try row.appendSlice(alloc, body_indent_text);
    try row.appendSlice(alloc, styles.dim_style);
    try appendClippedPlain(alloc, &row, text, budgetAfterIndent(width));
    try row.appendSlice(alloc, styles.reset_style);
    try appendStyledRow(alloc, out, rows, row.items, styles.reset_style, provenance, width);
}

/// Appends one already-styled row, clipped to `width` columns, and records its
/// provenance. Clipping keeps whole escape sequences and whole characters, and
/// ends the row with `…` and the styles' reset so no style runs past it.
fn appendStyledRow(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    rows: *std.ArrayList(LineProvenance),
    row: []const u8,
    reset_style: []const u8,
    provenance: LineProvenance,
    width: u16,
) !void {
    const limit: usize = width;
    if (display_width.visibleWidthIgnoringAnsi(row) <= limit) {
        try out.appendSlice(alloc, row);
    } else {
        try out.appendSlice(alloc, display_width.prefixByWidthIgnoringAnsi(row, limit - 1));
        try out.appendSlice(alloc, "…");
        try out.appendSlice(alloc, reset_style);
    }
    try out.append(alloc, '\n');
    try rows.append(alloc, provenance);
}

fn budgetAfterIndent(width: u16) usize {
    return @as(usize, width) -| body_indent;
}

fn appendClippedPlain(alloc: Allocator, out: *std.ArrayList(u8), text: []const u8, budget: usize) !void {
    if (budget == 0) return;
    if (display_width.visibleWidthIgnoringAnsi(text) <= budget) {
        try out.appendSlice(alloc, text);
        return;
    }
    try out.appendSlice(alloc, display_width.prefixByWidthIgnoringAnsi(text, budget - 1));
    try out.appendSlice(alloc, "…");
}

/// How many lines `script` holds. A trailing newline ends the last line
/// rather than starting an empty one, so `"a\n"` is one line.
fn scriptLineCount(script: []const u8) usize {
    if (script.len == 0) return 0;
    var count: usize = 1;
    for (script) |byte| {
        if (byte == '\n') count += 1;
    }
    if (script[script.len - 1] == '\n') count -= 1;
    return count;
}

/// The first `count` lines of `script`, without the newline that ends the last
/// of them.
fn firstScriptLines(script: []const u8, count: usize) []const u8 {
    var seen: usize = 0;
    for (script, 0..) |byte, index| {
        if (byte != '\n') continue;
        seen += 1;
        if (seen == count) return script[0..index];
    }
    return script;
}

const NestedCall = struct {
    name: []const u8,
    /// The arguments the structured snapshot recorded, already summarized.
    args: []const u8 = "",
    /// The status word as the call recorded it: `ok`, `failure`, `error`,
    /// `denied`, `cancelled`, or `running`.
    outcome: []const u8,
    /// A duration the text summary already wrote, such as `123ms`.
    duration_text: []const u8 = "",
    /// A duration a structured snapshot recorded, drawn as `Nms`.
    duration_ms: ?u64 = null,
    /// The error a structured snapshot recorded, drawn under its call.
    error_text: []const u8 = "",
};

/// A result body split into the rows the card draws: the text before its
/// nested-call summary, the calls the summary lists, and the text after it.
const ParsedResult = struct {
    /// Text before the summary block, such as a failure's headline and the
    /// output it captured first. Empty when the summary is at the head.
    before: []const u8 = "",
    /// Text after the summary block's blank line: the ordinary output.
    after: []const u8 = "",
    /// Whether the summary's overflow line stood for calls the record dropped.
    overflow: bool = false,
};

/// Splits a result body around its nested-call summary, appending the calls it
/// lists in order. Never fails on malformed text: an unreadable line is left
/// to the output rather than failing a card.
fn parseResult(alloc: Allocator, result: ?[]const u8, calls: *std.ArrayList(NestedCall)) !ParsedResult {
    const body = stripRunningNotice(result orelse return .{});
    if (body.len == 0) return .{ .after = "" };

    // The summary is a title line; a failure body puts it after the headline
    // and the output captured before the failure, a success body at its head.
    var title_line_start: ?usize = null;
    var scan: usize = 0;
    while (scan < body.len) {
        const line_end = std.mem.findScalarPos(u8, body, scan, '\n') orelse body.len;
        const line = std.mem.trim(u8, body[scan..line_end], " \t\r");
        if (std.mem.eql(u8, line, success_summary_title) or std.mem.eql(u8, line, failure_summary_title)) {
            title_line_start = scan;
            break;
        }
        scan = if (line_end < body.len) line_end + 1 else body.len;
    }
    const title_start = title_line_start orelse return .{ .after = body };

    var parsed: ParsedResult = .{ .before = std.mem.trimEnd(u8, body[0..title_start], " \t\r\n") };
    var cursor = if (std.mem.findScalarPos(u8, body, title_start, '\n')) |title_end| title_end + 1 else body.len;
    var block_end = cursor;
    while (cursor < body.len) {
        const line_end = std.mem.findScalarPos(u8, body, cursor, '\n') orelse body.len;
        const line = std.mem.trim(u8, body[cursor..line_end], " \t\r");
        if (!std.mem.startsWith(u8, line, "- ")) break;
        if (std.mem.startsWith(u8, line, overflow_call_prefix)) {
            parsed.overflow = true;
        } else if (parseCall(line)) |call| {
            try calls.append(alloc, call);
        } else {
            // An unreadable `- ` line is not a call: leave it, and everything
            // after it, in the output rather than silently eating it.
            break;
        }
        cursor = if (line_end < body.len) line_end + 1 else body.len;
        block_end = cursor;
    }

    // The block ends with a blank line, and the output starts after it.
    var after_start = block_end;
    if (after_start < body.len) {
        const line_end = std.mem.findScalarPos(u8, body, after_start, '\n') orelse body.len;
        if (std.mem.trim(u8, body[after_start..line_end], " \t\r").len == 0) {
            after_start = if (line_end < body.len) line_end + 1 else body.len;
        }
    }
    parsed.after = std.mem.trimStart(u8, body[after_start..], "\r\n");
    return parsed;
}

/// One `- name: outcome (Nms)` line. Anything else returns null.
fn parseCall(line: []const u8) ?NestedCall {
    const rest = std.mem.trimStart(u8, line[2..], " ");
    const name_end = std.mem.find(u8, rest, ": ") orelse return null;
    const name = rest[0..name_end];
    if (name.len == 0) return null;
    const tail = std.mem.trim(u8, rest[name_end + 2 ..], " \t\r");
    if (tail.len == 0) return null;
    if (!std.mem.endsWith(u8, tail, ")")) return .{ .name = name, .outcome = tail };
    const open = std.mem.findLast(u8, tail, " (") orelse return .{ .name = name, .outcome = tail };
    return .{
        .name = name,
        .outcome = tail[0..open],
        .duration_text = tail[open + 2 .. tail.len - 1],
    };
}

/// The nested calls a structured detail snapshot lists, in order. False when
/// there is no snapshot, it does not parse, or it names no `calls` array, so
/// the result body's own summary is parsed instead. The parsed document stays
/// in `document`, since the calls borrow its strings until the card is drawn.
fn parseDetailCalls(
    alloc: Allocator,
    detail_json: ?[]const u8,
    document: *?std.json.Parsed(std.json.Value),
    calls: *std.ArrayList(NestedCall),
    overflow: *bool,
) !bool {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, detail_json orelse return false, .{}) catch return false;
    // `return false` is a normal path here, so the document needs a defer that
    // releases it unless the caller keeps it.
    var keep = false;
    defer if (!keep) parsed.deinit();
    const root = switch (parsed.value) {
        .object => |object| object,
        else => return false,
    };
    overflow.* = switch (root.get("overflow") orelse std.json.Value{ .bool = false }) {
        .bool => |value| value,
        else => false,
    };
    const items = switch (root.get("calls") orelse return false) {
        .array => |array| array.items,
        else => return false,
    };
    for (items) |item| {
        const object = switch (item) {
            .object => |value| value,
            else => continue,
        };
        const name = switch (object.get("name") orelse continue) {
            .string => |value| value,
            else => continue,
        };
        if (name.len == 0) continue;
        const outcome = switch (object.get("status") orelse std.json.Value{ .string = "" }) {
            .string => |value| if (value.len > 0) value else "running",
            else => "running",
        };
        const duration_ms: ?u64 = switch (object.get("duration_ms") orelse std.json.Value.null) {
            .integer => |value| if (value >= 0) @intCast(value) else null,
            else => null,
        };
        const error_value = switch (object.get("error") orelse std.json.Value{ .string = "" }) {
            .string => |value| value,
            else => "",
        };
        const args_value = switch (object.get("args") orelse std.json.Value{ .string = "" }) {
            .string => |value| value,
            else => "",
        };
        try calls.append(alloc, .{
            .name = name,
            .args = args_value,
            .outcome = outcome,
            .duration_ms = duration_ms,
            .error_text = error_value,
        });
    }
    // A snapshot whose entries all lack a name is not usable evidence, and
    // the result body's summary is a better fallback than an empty card.
    if (items.len > 0 and calls.items.len == 0 and !overflow.*) return false;
    document.* = parsed;
    keep = true;
    return true;
}

/// The result without a leading `Running script …` status notice, when one was
/// stored with it: the row's marker line, an indented command line under it,
/// and the blank line after them.
fn stripRunningNotice(body: []const u8) []const u8 {
    var rest = body;
    const line_end = std.mem.findScalarPos(u8, body, 0, '\n') orelse body.len;
    const first = std.mem.trim(u8, body[0..line_end], " \t\r");
    const notice = if (std.mem.startsWith(u8, first, "● ")) first["● ".len..] else first;
    if (std.mem.startsWith(u8, notice, "Running script") or std.mem.startsWith(u8, notice, "Ran script")) {
        rest = if (line_end < body.len) body[line_end + 1 ..] else body[body.len..];
        // A wrapped notice keeps the command it named on its own indented line.
        const detail_end = std.mem.findScalarPos(u8, rest, 0, '\n') orelse rest.len;
        if (std.mem.startsWith(u8, rest[0..detail_end], "  ")) {
            rest = if (detail_end < rest.len) rest[detail_end + 1 ..] else rest[rest.len..];
        }
    }
    return std.mem.trimStart(u8, rest, "\r\n");
}

const test_styles: Styles = .{
    .system_notice_label_style = "<label>",
    .system_notice_text_style = "<text>",
    .reset_style = "<reset>",
    .dim_style = "<dim>",
    .red_style = "<red>",
    .notice_success_style = "<ok>",
};

const test_ansi_styles: Styles = .{
    .system_notice_label_style = "\x1b[1m",
    .system_notice_text_style = "\x1b[38;5;252m",
    .reset_style = "\x1b[0m",
    .dim_style = "\x1b[2m",
    .red_style = "\x1b[31m",
    .notice_success_style = "\x1b[32m",
};

const test_entry_id: u32 = 42;

fn testInput(script: []const u8) Input {
    return .{ .entry_id = test_entry_id, .script = script, .cols = 120, .styles = test_styles };
}

fn stripAnsi(alloc: Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == 0x1b) {
            index = display_width.ansiSequenceEnd(text, index);
            continue;
        }
        try out.append(alloc, text[index]);
        index += 1;
    }
    return out.toOwnedSlice(alloc);
}

fn expectFits(cols: u16, bytes: []const u8) !void {
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, bytes, "\n"), '\n');
    while (lines.next()) |line| {
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
    }
}

fn expectCardRows(card: Card, entry_id: u32) !void {
    try std.testing.expectEqual(std.mem.count(u8, card.bytes, "\n"), card.lines.len);
    const expected: LineProvenance = .{ .entry = .{
        .entry_id = entry_id,
        .entry_class = .tool_status,
        .projection_part = .group_child,
    } };
    for (card.lines) |line| try std.testing.expectEqual(expected, line);
}

test "a card needs a script" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqual(@as(?Card, null), try render(alloc, testInput("")));
    try std.testing.expectEqual(@as(?Card, null), try render(alloc, testInput(" \n\t\r\n")));
}

test "a running codemode call shows its script and nothing else" {
    const alloc = std.testing.allocator;
    var card = (try render(alloc, .{
        .entry_id = test_entry_id,
        .script = "const files = tools.list();\nawait tools.call(\"run_command\", { command: \"git status --short\" });",
        .cols = 120,
        .styles = test_styles,
    })) orelse return error.TestExpectedCard;
    defer card.deinit(alloc);

    try expectCardRows(card, test_entry_id);
    const plain = try stripAnsi(alloc, card.bytes);
    defer alloc.free(plain);
    try std.testing.expect(std.mem.startsWith(u8, card.bytes, "<label>● <reset><text>Codemode<reset><dim> · <reset><dim>running<reset>\n"));
    try std.testing.expect(std.mem.find(u8, plain, "javascript") != null);
    try std.testing.expect(std.mem.find(u8, plain, "const files = tools.list();") != null);
    try std.testing.expect(std.mem.find(u8, plain, "run_command") != null);
    // No terminal word, no call rows, no output: the call has not come back.
    try std.testing.expect(std.mem.find(u8, plain, "failed") == null);
    try std.testing.expect(std.mem.find(u8, plain, "✓") == null);
    try std.testing.expect(std.mem.find(u8, plain, "...") == null);
}

test "a script's control bytes are shown as escapes, not sent to the terminal" {
    const alloc = std.testing.allocator;
    var card = (try render(alloc, .{
        .entry_id = test_entry_id,
        .script = "\x1b]0;owned\x07\n\x1b[2Jconst x = 1;",
        .cols = 120,
        .styles = test_styles,
    })) orelse return error.TestExpectedCard;
    defer card.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, card.bytes, "\x1b]0") == null);
    try std.testing.expect(std.mem.find(u8, card.bytes, "\x1b[2J") == null);
    const plain = try stripAnsi(alloc, card.bytes);
    defer alloc.free(plain);
    try std.testing.expect(std.mem.find(u8, plain, "\\x1b") != null);
    try std.testing.expect(std.mem.find(u8, plain, "const x = 1;") != null);
}

test "a finished codemode call lists its nested calls and its output" {
    // The card grows one byte list and one provenance list, so a repeatable
    // allocation sequence needs an allocator that never grows in place.
    const alloc = testing_allocator.no_resize;
    var card = (try render(alloc, .{
        .entry_id = test_entry_id,
        .script = "await tools.read_file({ path: \"a.txt\" });\nawait tools.call(\"run_command\", { command: \"git diff\" });",
        .result = "Nested tool calls (not undone):\n- read_file: ok (12ms)\n- run_command: ok (123ms)\n\ndone\n",
        .outcome = .completed,
        .cols = 120,
        .styles = test_styles,
    })) orelse return error.TestExpectedCard;
    defer card.deinit(alloc);

    try expectCardRows(card, test_entry_id);
    try std.testing.expect(std.mem.startsWith(u8, card.bytes, "<label>● <reset><text>Codemode<reset>\n"));
    try std.testing.expect(std.mem.find(u8, card.bytes, "  <ok>✓<reset> <text>read_file<reset> <dim>ok (12ms)<reset>\n") != null);
    try std.testing.expect(std.mem.find(u8, card.bytes, "  <ok>✓<reset> <text>run_command<reset> <dim>ok (123ms)<reset>\n") != null);
    // The summary's title and list are rows, never text, and the output is
    // everything after its blank line.
    try std.testing.expect(std.mem.find(u8, card.bytes, "Nested tool calls") == null);
    try std.testing.expect(std.mem.find(u8, card.bytes, "  <text>done<reset>\n") != null);
    try std.testing.expect(std.mem.find(u8, card.bytes, "failed") == null);
}

test "a failed call names its outcome in the header and keeps its body" {
    const alloc = std.testing.allocator;
    var card = (try render(alloc, .{
        .entry_id = test_entry_id,
        .script = "await tools.call(\"run_command\", { command: \"zig build\" });",
        .result = "codemode script failed: ScriptError: boom\n\nNested tool calls before failure (not undone):\n- read_file: ok (5ms)\n- run_command: failure (7ms)\n",
        .outcome = .failed,
        .cols = 120,
        .styles = test_styles,
    })) orelse return error.TestExpectedCard;
    defer card.deinit(alloc);

    try expectCardRows(card, test_entry_id);
    try std.testing.expect(std.mem.startsWith(u8, card.bytes, "<label>● <reset><text>Codemode<reset><dim> · <reset><red>failed<reset>\n"));
    try std.testing.expect(std.mem.find(u8, card.bytes, "  <ok>✓<reset> <text>read_file<reset> <dim>ok (5ms)<reset>\n") != null);
    try std.testing.expect(std.mem.find(u8, card.bytes, "  <red>✗<reset> <text>run_command<reset> <dim>failure (7ms)<reset>\n") != null);
    const plain = try stripAnsi(alloc, card.bytes);
    defer alloc.free(plain);
    // The pre-summary text is the output, so the failure it reads stays.
    try std.testing.expect(std.mem.find(u8, plain, "ScriptError: boom") != null);
    try std.testing.expect(std.mem.find(u8, plain, "Nested tool calls") == null);
}

test "a structured detail snapshot supplies the nested calls" {
    const alloc = std.testing.allocator;
    var card = (try render(alloc, .{
        .entry_id = test_entry_id,
        .script = "await tools.read_file({ path: \"a.txt\" });",
        .detail_json = "{\"script\":\"await tools.read_file({ path: \\\"a.txt\\\" });\",\"calls\":[" ++
            "{\"name\":\"read_file\",\"args\":\"a.txt\",\"status\":\"ok\",\"duration_ms\":12}," ++
            "{\"name\":\"run_command\",\"args\":\"git diff\",\"status\":\"error\",\"duration_ms\":45,\"error\":\"boom\"}]}",
        // The result body's own summary must not add rows when the snapshot
        // has the calls; its output still arrives.
        .result = "Nested tool calls (not undone):\n- stray_call: ok (1ms)\n\ndone\n",
        .outcome = .completed,
        .cols = 120,
        .styles = test_styles,
    })) orelse return error.TestExpectedCard;
    defer card.deinit(alloc);

    try expectCardRows(card, test_entry_id);
    try std.testing.expect(std.mem.find(u8, card.bytes, "  <ok>✓<reset> <text>read_file<reset> <dim>a.txt<reset> <dim>ok (12ms)<reset>\n") != null);
    try std.testing.expect(std.mem.find(u8, card.bytes, "  <red>✗<reset> <text>run_command<reset> <dim>git diff<reset> <dim>error (45ms)<reset>\n") != null);
    try std.testing.expect(std.mem.find(u8, card.bytes, "stray_call") == null);
    try std.testing.expect(std.mem.find(u8, card.bytes, "  <text>done<reset>\n") != null);

    // Without a parseable snapshot the body's summary is the fallback.
    var fallback = (try render(alloc, .{
        .entry_id = test_entry_id,
        .script = "text(\"hi\");",
        .detail_json = "{not json",
        .result = "Nested tool calls (not undone):\n- read_file: ok (12ms)\n\ndone\n",
        .cols = 120,
        .styles = test_styles,
    })) orelse return error.TestExpectedCard;
    defer fallback.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, fallback.bytes, "<text>read_file<reset>") != null);

    // Valid JSON without calls releases its document and falls back too.
    var no_calls = (try render(alloc, .{
        .entry_id = test_entry_id,
        .script = "text(\"hi\");",
        .detail_json = "{\"overflow\":false}",
        .result = "Nested tool calls (not undone):\n- read_file: ok (12ms)\n\ndone\n",
        .cols = 120,
        .styles = test_styles,
    })) orelse return error.TestExpectedCard;
    defer no_calls.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, no_calls.bytes, "<text>read_file<reset>") != null);

    // The producer's overflow flag has no call row, so it gets its own note.
    var overflow = (try render(alloc, .{
        .entry_id = test_entry_id,
        .script = "text(\"hi\");",
        .detail_json = "{\"overflow\":true,\"calls\":[{\"name\":\"read_file\",\"status\":\"ok\",\"duration_ms\":1}]}",
        .cols = 120,
        .styles = test_styles,
    })) orelse return error.TestExpectedCard;
    defer overflow.deinit(alloc);
    const overflow_plain = try stripAnsi(alloc, overflow.bytes);
    defer alloc.free(overflow_plain);
    try std.testing.expect(std.mem.find(u8, overflow_plain, "... (more calls not recorded)") != null);
}

test "a collapsed card clips the script, the calls, and the output" {
    const alloc = std.testing.allocator;
    const script = try longScript(alloc, 15);
    defer alloc.free(script);
    const body = try callBody(alloc, 12, 9);
    defer alloc.free(body);

    var card = (try render(alloc, .{
        .entry_id = test_entry_id,
        .script = script,
        .result = body,
        .outcome = .completed,
        .cols = 120,
        .styles = test_ansi_styles,
    })) orelse return error.TestExpectedCard;
    defer card.deinit(alloc);

    try expectFits(120, card.bytes);
    const plain = try stripAnsi(alloc, card.bytes);
    defer alloc.free(plain);
    try std.testing.expect(std.mem.find(u8, plain, "... (5 more lines; Ctrl+O for all)") != null);
    try std.testing.expect(std.mem.find(u8, plain, "... (4 earlier calls; Ctrl+O for all)") != null);
    // The first ten script lines, the last eight calls, and five output lines.
    try std.testing.expect(std.mem.find(u8, plain, "value10 =") != null);
    try std.testing.expect(std.mem.find(u8, plain, "value11 =") == null);
    try std.testing.expectEqual(@as(usize, 8), std.mem.count(u8, plain, "✓"));
    try std.testing.expect(std.mem.find(u8, plain, "ok (4ms)") == null);
    try std.testing.expect(std.mem.find(u8, plain, "ok (5ms)") != null);
    try std.testing.expectEqual(@as(usize, 5), std.mem.count(u8, plain, "out "));
    // The output budget is spent: name where the rest is.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, plain, "more output; Ctrl+O for all)"));
}

test "an expanded card shows the whole script, every call, and all the output" {
    const alloc = std.testing.allocator;
    const script = try longScript(alloc, 15);
    defer alloc.free(script);
    const body = try callBody(alloc, 12, 9);
    defer alloc.free(body);

    var card = (try render(alloc, .{
        .entry_id = test_entry_id,
        .script = script,
        .result = body,
        .outcome = .completed,
        .expanded = true,
        .cols = 120,
        .styles = test_ansi_styles,
    })) orelse return error.TestExpectedCard;
    defer card.deinit(alloc);

    try expectFits(120, card.bytes);
    const plain = try stripAnsi(alloc, card.bytes);
    defer alloc.free(plain);
    try std.testing.expect(std.mem.find(u8, plain, "... (") == null);
    try std.testing.expect(std.mem.find(u8, plain, "value15 =") != null);
    try std.testing.expectEqual(@as(usize, 12), std.mem.count(u8, plain, "✓"));
    try std.testing.expectEqual(@as(usize, 9), std.mem.count(u8, plain, "out "));
}

test "a result without a nested summary is all output" {
    const alloc = std.testing.allocator;
    var card = (try render(alloc, .{
        .entry_id = test_entry_id,
        .script = "text(\"hello\");",
        .result = "hello\n\nworld\n",
        .outcome = .completed,
        .cols = 80,
        .styles = test_ansi_styles,
    })) orelse return error.TestExpectedCard;
    defer card.deinit(alloc);

    const plain = try stripAnsi(alloc, card.bytes);
    defer alloc.free(plain);
    try std.testing.expect(std.mem.endsWith(u8, plain, "  hello\n  \n  world\n"));
}

test "output never carries the result's own escapes" {
    const alloc = std.testing.allocator;
    var card = (try render(alloc, .{
        .entry_id = test_entry_id,
        .script = "text(\"red\");",
        .result = "\x1b[31mred\x1b[0m\n",
        .cols = 80,
        .styles = test_ansi_styles,
    })) orelse return error.TestExpectedCard;
    defer card.deinit(alloc);

    try std.testing.expect(std.mem.find(u8, card.bytes, "\x1b[31mred") == null);
    try std.testing.expect(std.mem.find(u8, card.bytes, "\\x1b[31mred") != null);
    try expectFits(80, card.bytes);
}

test "the running notice the result carries is not drawn" {
    const alloc = std.testing.allocator;
    var card = (try render(alloc, .{
        .entry_id = test_entry_id,
        .script = "await tools.call(\"run_command\", { command: \"git status\" });",
        .result = "● Running script git status\n  git status\n\nclean\n",
        .outcome = .completed,
        .cols = 80,
        .styles = test_ansi_styles,
    })) orelse return error.TestExpectedCard;
    defer card.deinit(alloc);

    const plain = try stripAnsi(alloc, card.bytes);
    defer alloc.free(plain);
    try std.testing.expect(std.mem.find(u8, plain, "Running script") == null);
    try std.testing.expect(std.mem.find(u8, plain, "  clean\n") != null);
}

test "every row fits a narrow card" {
    const alloc = std.testing.allocator;
    const long_output = text_utils.repeat("x", 200);
    var card = (try render(alloc, .{
        .entry_id = test_entry_id,
        .script = "await tools.call(\"run_command\", { command: \"printf " ++ text_utils.repeat("y", 80) ++ "\" });",
        .result = long_output ++ "\nshort\n",
        .outcome = .completed,
        .cols = 40,
        .styles = test_ansi_styles,
    })) orelse return error.TestExpectedCard;
    defer card.deinit(alloc);

    try expectFits(40, card.bytes);
    const plain = try stripAnsi(alloc, card.bytes);
    defer alloc.free(plain);
    // The long line wraps into several rows instead of being clipped away.
    try std.testing.expect(std.mem.count(u8, plain, "x") >= 180);
    try std.testing.expect(std.mem.find(u8, plain, "(more output; Ctrl+O for all)") != null);
}

test "a tab-indented script is measured as four spaces" {
    const alloc = std.testing.allocator;
    var card = (try render(alloc, .{
        .entry_id = test_entry_id,
        .script = "\tconst x = 1;\n\tawait tools.call(\"run_command\", { command: \"git status\" });",
        .cols = 80,
        .styles = test_styles,
    })) orelse return error.TestExpectedCard;
    defer card.deinit(alloc);
    try expectFits(80, card.bytes);
    const plain = try stripAnsi(alloc, card.bytes);
    defer alloc.free(plain);
    try std.testing.expect(std.mem.find(u8, plain, "\t") == null);
    try std.testing.expect(std.mem.find(u8, plain, "    const x = 1;") != null);
}

test "a stored result wrapper is stripped from the card" {
    const alloc = std.testing.allocator;
    const wrapper = try result_store.formatStoredResultOutput(alloc, "result-1.txt", "PREVIEW_LINE\n", 4096);
    defer alloc.free(wrapper);
    var card = (try render(alloc, .{
        .entry_id = test_entry_id,
        .script = "text(\"PREVIEW_LINE\");",
        .result = wrapper,
        .result_handle = "result-1.txt",
        .outcome = .completed,
        .cols = 80,
        .styles = test_styles,
    })) orelse return error.TestExpectedCard;
    defer card.deinit(alloc);
    const plain = try stripAnsi(alloc, card.bytes);
    defer alloc.free(plain);
    try std.testing.expect(std.mem.find(u8, plain, "<tool_result_preview") == null);
    try std.testing.expect(std.mem.find(u8, plain, "PREVIEW_LINE") != null);
    try std.testing.expect(std.mem.find(u8, plain, "Full output: result-1.txt") != null);
}

test "a one-line script collapses by rendered rows" {
    const alloc = std.testing.allocator;
    const script = try std.mem.concat(alloc, u8, &.{ "const x = \"", text_utils.repeat("x", 2000), "\";" });
    defer alloc.free(script);
    var card = (try render(alloc, .{
        .entry_id = test_entry_id,
        .script = script,
        .outcome = .completed,
        .cols = 80,
        .styles = test_styles,
    })) orelse return error.TestExpectedCard;
    defer card.deinit(alloc);
    try expectFits(80, card.bytes);
    const plain = try stripAnsi(alloc, card.bytes);
    defer alloc.free(plain);
    try std.testing.expect(std.mem.count(u8, plain, "\n") <= 20);
    try std.testing.expect(std.mem.find(u8, plain, "more lines; Ctrl+O for all") != null);
}

test "a clean preview of a cut result still names its full output" {
    const alloc = std.testing.allocator;
    var card = (try render(alloc, .{
        .entry_id = test_entry_id,
        .script = "text(\"PREVIEW\");",
        .result = "PREVIEW\n",
        .result_handle = "result-2.txt",
        .result_truncated = true,
        .outcome = .completed,
        .cols = 80,
        .styles = test_styles,
    })) orelse return error.TestExpectedCard;
    defer card.deinit(alloc);
    const plain = try stripAnsi(alloc, card.bytes);
    defer alloc.free(plain);
    try std.testing.expect(std.mem.find(u8, plain, "PREVIEW") != null);
    try std.testing.expect(std.mem.find(u8, plain, "Full output: result-2.txt") != null);
}

test "a clean small result keeps no full-output note" {
    const alloc = std.testing.allocator;
    var card = (try render(alloc, .{
        .entry_id = test_entry_id,
        .script = "text(\"SMALL\");",
        .result = "SMALL\n",
        .result_handle = "result-3.txt",
        .outcome = .completed,
        .cols = 80,
        .styles = test_styles,
    })) orelse return error.TestExpectedCard;
    defer card.deinit(alloc);
    const plain = try stripAnsi(alloc, card.bytes);
    defer alloc.free(plain);
    try std.testing.expect(std.mem.find(u8, plain, "Full output:") == null);
}

test "a settled script marks its still-running nested call stopped" {
    const alloc = std.testing.allocator;
    var card = (try render(alloc, .{
        .entry_id = test_entry_id,
        .script = "await tools.call(\"run_command\", { command: \"sleep 30\" });",
        .detail_json = "{\"calls\":[{\"name\":\"run_command\",\"status\":\"running\"}]}",
        .outcome = .cancelled,
        .cols = 80,
        .styles = test_styles,
    })) orelse return error.TestExpectedCard;
    defer card.deinit(alloc);
    const plain = try stripAnsi(alloc, card.bytes);
    defer alloc.free(plain);
    try std.testing.expect(std.mem.find(u8, plain, "⊘") != null);
    try std.testing.expect(std.mem.find(u8, plain, "run_command") != null);
    try std.testing.expect(std.mem.find(u8, plain, "interrupted") != null);
}

test "an unreadable nested-call line stays in the output" {
    const alloc = std.testing.allocator;
    var card = (try render(alloc, .{
        .entry_id = test_entry_id,
        .script = "text(\"OUT\");",
        .result = "Nested tool calls (not undone):\n- odd line\n\nOUT\n",
        .outcome = .completed,
        .cols = 80,
        .styles = test_styles,
    })) orelse return error.TestExpectedCard;
    defer card.deinit(alloc);
    const plain = try stripAnsi(alloc, card.bytes);
    defer alloc.free(plain);
    try std.testing.expect(std.mem.find(u8, plain, "- odd line") != null);
    try std.testing.expect(std.mem.find(u8, plain, "OUT") != null);
}

test "a nested call's long duration reads in seconds" {
    const alloc = std.testing.allocator;
    var card = (try render(alloc, .{
        .entry_id = test_entry_id,
        .script = "await tools.call(\"run_command\", { command: \"zig build\" });",
        .detail_json = "{\"calls\":[{\"name\":\"run_command\",\"status\":\"ok\",\"duration_ms\":31496}]}",
        .outcome = .completed,
        .cols = 80,
        .styles = test_styles,
    })) orelse return error.TestExpectedCard;
    defer card.deinit(alloc);
    const plain = try stripAnsi(alloc, card.bytes);
    defer alloc.free(plain);
    try std.testing.expect(std.mem.find(u8, plain, "ok (31.5s)") != null);
}

/// A script of `count` plain statements, for the clipping tests.
fn longScript(alloc: Allocator, count: usize) ![]u8 {
    var script: std.ArrayList(u8) = .empty;
    errdefer script.deinit(alloc);
    for (0..count) |index| {
        if (index > 0) try script.append(alloc, '\n');
        try script.print(alloc, "const value{d} = {d};", .{ index + 1, index });
    }
    return script.toOwnedSlice(alloc);
}

/// A result body with `calls` nested calls and `output` output lines.
fn callBody(alloc: Allocator, calls: usize, output: usize) ![]u8 {
    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(alloc);
    try body.appendSlice(alloc, success_summary_title ++ "\n");
    for (1..calls + 1) |index| {
        try body.print(alloc, "- read_file: ok ({d}ms)\n", .{index});
    }
    try body.append(alloc, '\n');
    for (1..output + 1) |index| {
        try body.print(alloc, "out {d}\n", .{index});
    }
    return body.toOwnedSlice(alloc);
}
