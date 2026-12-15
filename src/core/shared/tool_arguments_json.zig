//! The one JSON policy for tool arguments.
//!
//! Arguments are JSON text a model wrote, and `JSON.parse`, which every
//! provider and every JavaScript runtime uses, keeps the last value of a
//! repeated key. fx must read the object the model and the provider already
//! read. Rejecting a repeated key, as `std.json` does by default, turns a call
//! both of them consider well formed into "invalid JSON arguments" and gives
//! the model nothing it can correct. One repeated key therefore reads as its
//! last value, exactly as it does outside fx.
//!
//! This policy is for a *call's arguments* only. Provider envelopes, config
//! files, and persisted state keep the strict default that refuses a repeated
//! key, because there a repeat is damage rather than a model's wording.
const std = @import("std");

/// The parse options every reader of a tool call's arguments uses.
pub const parse_options: std.json.ParseOptions = .{ .duplicate_field_behavior = .use_last };

test "tool arguments keep the last value of a repeated key, as JSON.parse does" {
    const allocator = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, "{\"command\":\"first\",\"command\":\"last\"}", parse_options);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("last", parsed.value.object.get("command").?.string);
}
