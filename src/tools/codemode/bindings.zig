const std = @import("std");

/// One tool the sandbox may reach through `tools.call`. The registry is the
/// whitelist: a name that is not listed here cannot be called.
pub const Tool = struct {
    name: []const u8,
};

/// The model-facing schema of one whitelisted tool, injected by the bridge.
/// `schema_json` is the tool's full function schema as produced by
/// builtinFunctionSchemaJsonAlloc; the host borrows both slices and the
/// injector owns them. The name here is the script-facing whitelist name,
/// which for run_command differs from the registered tool name (shell).
pub const ToolSchema = struct {
    name: []const u8,
    /// Sentinel-terminated: JS_ParseJSON requires buf[buf_len] == 0.
    schema_json: [:0]const u8,
    /// What tools.call(name, args) resolves to, as a static sentence from
    /// results.zig. Null means the tool resolves to its text output. The
    /// sandbox returns it beside the input schema so a model never has to
    /// learn the shape from a failed parse.
    result: ?[]const u8 = null,
};

/// Four read-only tools first, then run_command, which is not read-only:
/// its admission and permission review are wired in 3.3. The registry only
/// decides which names the sandbox may forward to the injected Backend.
pub const tools = [_]Tool{
    .{ .name = "glob_files" },
    .{ .name = "grep_files" },
    .{ .name = "read_file" },
    .{ .name = "read_tool_result" },
    .{ .name = "run_command" },
};

/// Looks a script-facing name up in the shipped surface.
pub fn find(name: []const u8) ?Tool {
    return findIn(&tools, name);
}

/// Looks a script-facing name up in the surface the host selected for this
/// eval. The bridge hands both faces in; only one is live per eval.
pub fn findIn(face: []const Tool, name: []const u8) ?Tool {
    for (face) |tool| {
        if (std.mem.eql(u8, tool.name, name)) return tool;
    }
    return null;
}

/// Runs one whitelisted tool. The host injects the implementation; direct
/// tool execution never lives in the sandbox. The returned slice is allocated
/// with `allocator` and owned by the caller.
pub const Backend = struct {
    ctx: ?*anyopaque = null,
    call: *const fn (
        ctx: ?*anyopaque,
        allocator: std.mem.Allocator,
        tool: Tool,
        args_json: []const u8,
    ) anyerror![]u8,
    /// Optional model-visible detail of the last call that returned
    /// error.InvalidToolArguments, set by the backend implementation
    /// (the codemode bridge names the rejected fields). The text stays
    /// valid until the next call; null or empty means the plain error
    /// name is all the backend can report. This carries feedback only:
    /// it never changes which calls are made or allowed.
    argument_error: ?*const fn (ctx: ?*anyopaque) ?[]const u8 = null,
};
