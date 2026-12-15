const std = @import("std");
const text_utils = @import("../../core/shared/text_utils.zig");

/// In-script cap for one shell result. The model-facing path keeps its own
/// 64KiB truncation; this budget only bounds the host-allocated bridge string
/// that tools.call returns to a codemode script.
pub const default_script_shell_budget_bytes: usize = 1024 * 1024;

/// Encodes one completed shell result as the JSON string that
/// tools.call("run_command", ...) returns to the script.
///
/// Field names match CommandResult.toJson where they overlap: `exit_code`
/// and `truncated`. `output` is script-only: the model-facing command JSON
/// carries no body, since the body reaches the model as the <stdout> and
/// <stderr> envelope. The script needs the bytes inline, so it gets `output`.
///
/// Above `budget_bytes`, keeps the first half and last half of the output
/// joined by a marker that names the omitted byte count, and sets
/// `truncated`. At or below the budget the whole output passes through.
/// `upstream_truncated` merges the model-facing capture truncation flag into
/// the same field, so the script sees one truncation signal whichever layer
/// dropped bytes.
///
/// The returned slice is allocated with `allocator` and owned by the caller.
/// Its size is bounded: the payload plus its marker, then JSON escaping. A
/// control byte becomes a six-byte `\u00XX` escape, so the worst case is six
/// times the budget plus the marker and the envelope; ordinary text stays near
/// one times, and the host's 64 MiB engine cap sits above the worst case.
/// This buffer therefore needs no separate cap, but the six-times bound is the
/// one to reason about, not one times.
pub fn encodeResultJson(
    allocator: std.mem.Allocator,
    exit_code: i64,
    output: []const u8,
    budget_bytes: usize,
    upstream_truncated: bool,
) ![]u8 {
    const budget_truncated = output.len > budget_bytes;
    const truncated = upstream_truncated or budget_truncated;
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(allocator);
    const body = if (budget_truncated) blk: {
        const head_len = budget_bytes / 2;
        const tail_len = budget_bytes - head_len;
        const omitted = output.len - head_len - tail_len;
        var marker_buf: [48]u8 = undefined;
        const marker = text_utils.formatOmittedBytesMarker(&marker_buf, omitted);
        try payload.ensureTotalCapacity(allocator, head_len + marker.len + tail_len);
        payload.appendSliceAssumeCapacity(output[0..head_len]);
        payload.appendSliceAssumeCapacity(marker);
        payload.appendSliceAssumeCapacity(output[output.len - tail_len ..]);
        break :blk payload.items;
    } else output;

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try out.writer.print("{{\"exit_code\":{d},\"output\":", .{exit_code});
    try std.json.Stringify.value(body, .{}, &out.writer);
    try out.writer.writeAll(if (truncated) ",\"truncated\":true}" else ",\"truncated\":false}");
    return try out.toOwnedSlice();
}

test "json escaping stays within six times the payload budget" {
    const alloc = std.testing.allocator;
    const budget: usize = 64;
    const input = try alloc.alloc(u8, budget);
    defer alloc.free(input);
    // A control byte becomes a six-byte \u00XX escape: the worst case for
    // one budget's worth of output.
    @memset(input, 0x01);

    const encoded = try encodeResultJson(alloc, 0, input, budget, false);
    defer alloc.free(encoded);
    const envelope_and_marker: usize = 128;
    try std.testing.expect(encoded.len <= budget * 6 + envelope_and_marker);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded, .{});
    defer parsed.deinit();
    // The escape is reversible: the script still sees the budget's bytes.
    try std.testing.expectEqual(@as(usize, budget), parsed.value.object.get("output").?.string.len);
    try std.testing.expectEqual(false, parsed.value.object.get("truncated").?.bool);
}
