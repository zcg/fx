const std = @import("std");

/// One tool the sandbox may reach through `tools.call`. The registry is the
/// whitelist: a name that is not listed here cannot be called.
pub const Tool = struct {
    name: []const u8,
    /// The backend returns a JSON-encoded structured value for this tool,
    /// which the host parses into a script value instead of handing the
    /// script a JSON string to parse itself. Shell-backed names use this so
    /// `run_command` resolves to `{ exit_code, output, truncated }`.
    structured_result: bool = false,
    /// A live MCP tool added to the script face at call time. Its schema and
    /// binding are resolved per call through the MCP catalog.
    mcp_dynamic: bool = false,
    /// The live catalog's alias when `name` is a pi-style script identifier
    /// (`mcp__server__tool` for `mcp_server_tool`). Null for built-ins.
    mcp_alias: ?[]const u8 = null,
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
    /// The tool's namespace for `api()` and `describeNamespace()` (an MCP
    /// server, for example). Null for ungrouped built-ins.
    namespace: ?[]const u8 = null,
};

/// Four read-only tools first, then run_command, which is not read-only:
/// its admission and permission review are wired in 3.3. The registry only
/// decides which names the sandbox may forward to the injected Backend.
pub const tools = [_]Tool{
    .{ .name = "glob_files" },
    .{ .name = "grep_files" },
    .{ .name = "read_file" },
    .{ .name = "read_tool_result" },
    .{ .name = "run_command", .structured_result = true },
};

/// Looks a script-facing name up in the shipped surface.
pub fn find(name: []const u8) ?Tool {
    return findIn(&tools, name);
}

/// Looks a script-facing name up in the surface the host selected for this
/// eval. The bridge hands the selected face in; production always uses the
/// registry-derived face, and the shipped face stays as the Host default.
pub fn findIn(face: []const Tool, name: []const u8) ?Tool {
    for (face) |tool| {
        if (std.mem.eql(u8, tool.name, name)) return tool;
    }
    return null;
}

/// One call's outcome from the async backend. The backend allocates `value`
/// and `detail` with the allocator it was handed; the host copies them into
/// its own task result before freeing that arena. `value` belongs to a
/// successful call; `detail` is the model-visible error text for a rejection.
pub const CallOutcome = struct {
    ok: bool,
    value: []u8 = &.{},
    detail: []u8 = &.{},
    err: anyerror = error.Unexpected,
    /// The call ended because the script's own ambient wall-clock budget ran
    /// out (a budget-clamped shell timeout). The host treats the eval as
    /// Timeout even when the call returns a few milliseconds before its
    /// deadline check fires.
    budget_expired: bool = false,
};

/// Runs one whitelisted tool and reports success or failure with its optional
/// detail in one per-call value, so concurrent worker tasks never share a
/// mutable error buffer.
pub const CallOutcomeFn = *const fn (
    ctx: ?*anyopaque,
    allocator: std.mem.Allocator,
    tool: Tool,
    args_json: []const u8,
) anyerror!CallOutcome;

/// Whether one call may run on a worker task beside other in-flight calls.
/// The host runs a call inline when this is null or returns false.
pub const CallConcurrentFn = *const fn (ctx: ?*anyopaque, tool: Tool) bool;

/// Stops nested work still running when a script ends early (exit, timeout,
/// cancel). Called on the host thread before pending tasks are joined.
pub const CancelPendingFn = *const fn (ctx: ?*anyopaque) void;

/// Resets per-eval nested cancellation before a script starts. Called on the
/// host thread once the eval's deadline and engine state are ready.
pub const BeginEvalFn = *const fn (ctx: ?*anyopaque) void;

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
    /// Async, thread-safe call door. Production codemode sets this; when
    /// null, the host falls back to `call` and `argument_error` inline.
    call_outcome: ?CallOutcomeFn = null,
    can_run_concurrently: ?CallConcurrentFn = null,
    cancel_pending: ?CancelPendingFn = null,
    begin_eval: ?BeginEvalFn = null,
};
