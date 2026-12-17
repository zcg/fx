const std = @import("std");

/// What one script-facing tool resolves to, keyed by the name a script
/// calls through tools.call.
///
/// pi renders each tool's declaration with the type its call resolves to, so
/// a model never learns the shape from a failed parse. fx keeps that shape
/// here as one sentence on the tool's catalog entry, which tools.list() and
/// describeTool() return beside the input schema. A name with no entry
/// resolves to the tool's text output.
///
/// Keep each entry to one short sentence: the model reads it beside every
/// other tool, and it should change only with the result contract it names.
const Entry = struct {
    name: []const u8,
    text: []const u8,
};

/// Longest entry this table may carry. A model reads this beside every
/// other tool, so a sentence that grows past this is a result contract that
/// needs its own field, not a longer hint.
pub const max_hint_bytes: usize = 160;

const entries = [_]Entry{
    .{
        .name = "run_command",
        .text = "a JSON object: {exit_code, output, truncated}",
    },
    .{
        .name = "run_script",
        .text = "a JSON object: {exit_code, output, truncated}",
    },
    .{
        .name = "glob_files",
        .text = "text lines: a [glob] header, then one path per match",
    },
    .{
        .name = "grep_files",
        .text = "text: a header per match, or paths, or a count, by mode",
    },
    .{
        .name = "read_file",
        .text = "the file text with line numbers",
    },
    .{
        .name = "write_file",
        .text = "a one-line confirmation",
    },
    .{
        .name = "edit_file",
        .text = "a one-line confirmation",
    },
    .{
        .name = "web_fetch",
        .text = "a text envelope: <url>, <status>, <mime_type>, <content_kind>, <cache_hit>, then the page text inside <content>...</content>",
    },
    .{
        .name = "web_search",
        .text = "text search results, a header per result",
    },
    .{
        .name = "ask_user_question",
        .text = "a JSON array of {question, answer} objects",
    },
    .{
        .name = "vision",
        .text = "a text description of the image",
    },
    .{
        .name = "read_tool_result",
        .text = "the stored result text",
    },
    .{
        .name = "monitor",
        .text = "text: the monitor id for start, or the monitor listing",
    },
    .{
        .name = "install_skill",
        .text = "a short installation confirmation",
    },
    .{
        .name = "subagent",
        .text = "a JSON status object; subagent actions answer with agent state",
    },
    .{
        .name = "toolbox",
        .text = "search/open listings, or the run tool's own result",
    },
};

/// The result shape of one script-facing tool, or null when it resolves to
/// its text output. The returned slice is static and borrowed.
pub fn hint(name: []const u8) ?[]const u8 {
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry.text;
    }
    return null;
}

test "every hint is one bounded sentence and names its tool's shape" {
    for (entries) |entry| {
        try std.testing.expect(entry.text.len > 0);
        try std.testing.expect(entry.text.len <= max_hint_bytes);
        try std.testing.expect(std.mem.findScalar(u8, entry.text, '\n') == null);
    }
    const run_command = hint("run_command") orelse return error.TestExpectedEqual;
    try std.testing.expect(std.mem.find(u8, run_command, "exit_code") != null);
    try std.testing.expect(std.mem.find(u8, run_command, "output") != null);
    try std.testing.expect(std.mem.find(u8, run_command, "truncated") != null);
    try std.testing.expect(std.mem.find(u8, run_command, "output_delta") == null);
    try std.testing.expect(hint("not_a_tool") == null);
}

test "the table names no tool twice" {
    for (entries, 0..) |entry, index| {
        for (entries[index + 1 ..]) |later| {
            try std.testing.expect(!std.mem.eql(u8, entry.name, later.name));
        }
    }
}
