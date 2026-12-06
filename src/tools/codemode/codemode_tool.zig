const std = @import("std");
const sandbox_mod = @import("sandbox.zig");
const bridge = @import("bridge.zig");
const host_mod = @import("host.zig");
const sort_utils = @import("../../core/shared/sort_utils.zig");
const io_mod = @import("../../core/shared/io.zig");
const builtin_tools = @import("../../builtins/tools.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const tool_args = @import("../../core/tooling/tool_args.zig");
const tool_runtime = @import("../../core/tooling/tool_runtime.zig");
const result_store = @import("../../core/session/result_store.zig");
const session_child_store = @import("../../core/session/session_child_store.zig");
const shared_testing = @import("../../core/shared/testing_allocator.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const context_limits = @import("../../core/config/context_limits.zig");

const Allocator = std.mem.Allocator;

/// The stable read view of one recorded nested call, re-exported for the
/// surfaces that render codemode's nested activity. See
/// `tool_runtime.NestedCallSnapshot`: every slice borrows the state's fixed
/// buffers or a static name, so a consumer reads them while the tool call
/// owning the state is still alive.
pub const NestedCallSnapshot = tool_runtime.NestedCallSnapshot;

/// The fixed cap on recorded nested calls per codemode call.
pub const max_nested_call_records = tool_runtime.max_nested_call_records;

/// The label a UI card shows for one recorded outcome: the model summary's
/// words, except that a failed call reads as "error" instead of "failure".
pub const nestedOutcomeDisplayLabel = tool_runtime.nestedOutcomeDisplayLabel;

/// Fills `out` with the nested calls this codemode call has recorded, in
/// order, and returns the filled prefix. No allocation: the accessor lets a
/// UI snapshot the records while the script runs, including a call that is
/// still `.running` during its permission wait.
pub fn nestedCallSnapshots(state: *const tool_runtime.CodemodeHostState, out: []NestedCallSnapshot) []NestedCallSnapshot {
    return state.nestedCallSnapshots(out);
}

/// Typed input for the built-in codemode tool.
pub const Input = struct {
    script: []u8,
    effective_timeout_ms: usize = host_mod.default_timeout_ms,
    effective_output_buffer_bytes: usize = host_mod.default_capture_buffer_bytes,
    /// ISSUE-23a: whether the script declared timeout_ms in its @options
    /// header, so the timeout failure headline can name the budget source.
    timeout_from_options: bool = false,

    pub fn deinit(self: *Input, alloc: Allocator) void {
        alloc.free(self.script);
        self.* = .{ .script = &.{} };
    }
};

const empty_script_message = "codemode script is empty. Provide JavaScript source; the first line may be `// @options: {\"timeout_ms\": N, \"max_output_tokens\": N}`.";
const header_only_message = "codemode @options header is not followed by JavaScript. Put the script on the line after the header.";
const misplaced_options_message = "codemode @options header must be the first non-empty line; found one after the script started. Move it to the top or remove it.";

pub fn decode(ctx: tool_dispatch.DispatchContext, args_json: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var args: tool_args.ArgsDecoder = .{ .alloc = ctx.allocator, .scratch = ctx.scratch_allocator, .tool = "codemode" };
    var parsed = args.parse(args_json) catch |err| return .{ .failure = try args.takeFailure(err) };
    defer parsed.deinit();
    const object = parsed.value.object;
    const script = args.requiredString(object, "script") catch |err| {
        const base = try args.takeFailure(err);
        defer ctx.allocator.free(base);
        return .{ .failure = try scriptFieldFailure(ctx.allocator, base, object) };
    };

    var options_violation: OptionsViolation = .{};
    const script_options = parseScriptOptions(script, &options_violation) catch |err| switch (err) {
        error.Malformed => return .{ .failure = try ctx.allocator.dupe(u8, "codemode @options header is malformed. The first non-empty line must be `// @options: {\"timeout_ms\": N, \"max_output_tokens\": N}` holding valid JSON; the only supported fields are timeout_ms and max_output_tokens.") },
        error.OutOfRange => return .{ .failure = try optionsOutOfRangeMessage(ctx.allocator, &options_violation) },
        error.Misplaced => return .{ .failure = try ctx.allocator.dupe(u8, misplaced_options_message) },
        error.UnknownField => return .{ .failure = try optionsUnknownFieldMessage(ctx.allocator, &options_violation) },
    };
    // A script with no code never reaches the engine: pi rejects it, and an
    // empty eval would report a success that ran nothing.
    if (!scriptHasBody(script)) {
        const message = if (std.mem.trim(u8, script, " \t\r\n").len == 0) empty_script_message else header_only_message;
        return .{ .failure = try ctx.allocator.dupe(u8, message) };
    }
    const effective = effectiveScriptOptions(script_options);

    const owned_script = try ctx.allocator.dupe(u8, script);
    errdefer ctx.allocator.free(owned_script);

    const input = try ctx.allocator.create(Input);
    errdefer ctx.allocator.destroy(input);
    input.* = .{
        .script = owned_script,
        .effective_timeout_ms = effective.timeout_ms,
        .effective_output_buffer_bytes = effective.output_buffer_bytes,
        .timeout_from_options = script_options.timeout_ms != null,
    };

    return .{ .input = .{ .ptr = input, .deinit_fn = inputDeinit } };
}

fn inputDeinit(ptr: *anyopaque, alloc: Allocator) void {
    const input: *Input = @ptrCast(@alignCast(ptr));
    input.deinit(alloc);
    alloc.destroy(input);
}

pub fn validate(_: tool_dispatch.DispatchContext, _: tool_dispatch.ToolInput) tool_dispatch.DispatchError!?[]u8 {
    return null;
}

const unavailable_message = "codemode is not available in this session.";

/// Evaluates the script on the dedicated sandbox thread. The dispatch context
/// The display budget of captured output in a failure body. The 1MiB
/// capture cap stays the first limit; this trim is a second,
/// presentation-only bound so one failure result cannot flood the context.
const max_failure_output_head_bytes: usize = 4 * 1024;

const failure_summary_title = "Nested tool calls before failure (not undone):";
const success_summary_title = "Nested tool calls (not undone):";

/// Appends the display head and tail of captured output, joined by the
/// shared omission marker, so a timed-out or thrown script's last lines
/// stay visible.
/// Appends the shared omission marker naming the capture-cap dropped
/// byte count for one stream. Appends nothing when nothing was dropped,
/// so ordinary failure bodies stay byte-identical.
fn appendCaptureCapMarker(out: *std.ArrayList(u8), allocator: Allocator, dropped_bytes: usize) Allocator.Error!void {
    if (dropped_bytes == 0) return;
    var marker_buf: [text_utils.omitted_bytes_marker_max_len]u8 = undefined;
    const marker = text_utils.formatOmittedBytesMarker(&marker_buf, dropped_bytes);
    try out.appendSlice(allocator, marker);
}

fn appendFailureOutputHead(out: *std.ArrayList(u8), allocator: Allocator, bytes: []const u8) Allocator.Error!void {
    var trimmed: std.Io.Writer.Allocating = .init(allocator);
    defer trimmed.deinit();
    text_utils.writeHeadTailOmittedBounded(&trimmed.writer, bytes, max_failure_output_head_bytes, .down) catch return error.OutOfMemory;
    const display = trimmed.toOwnedSlice() catch return error.OutOfMemory;
    defer allocator.free(display);
    try out.appendSlice(allocator, display);
}

/// Assembles the failure body: the headline, plus the captured partial
/// output and the nested call summary when there is anything to show.
/// With neither, the body is byte-identical to the headline. Allocation
/// for the added sections degrades to the headline: a failure report
/// must not fail.
fn formatFailureBody(
    allocator: Allocator,
    headline: []const u8,
    partial: ?host_mod.PartialOutput,
    nested_calls: []const tool_runtime.NestedCallRecord,
    nested_overflow: bool,
    last_output: tool_runtime.NestedOutputExcerpt,
) Allocator.Error![]u8 {
    const has_text = partial != null and partial.?.text.len > 0;
    const has_console = partial != null and partial.?.console.len > 0;
    if (!has_text and !has_console and nested_calls.len == 0 and !nested_overflow and last_output.text.len == 0) {
        return allocator.dupe(u8, headline);
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    blk: {
        out.appendSlice(allocator, headline) catch break :blk;
        if (last_output.text.len > 0) {
            // The last nested output rides directly under the headline,
            // ahead of the 4KiB-preview-cropped streams below.
            out.appendSlice(allocator, "\n\n") catch break :blk;
            var title_buf: [128]u8 = undefined;
            const title = std.mem.print(&title_buf, "Last nested output before failure ({s}, {s}, {d}ms):", .{ last_output.name, tool_runtime.nestedOutcomeModelLabel(last_output.outcome), last_output.duration_ms }) catch break :blk;
            out.appendSlice(allocator, title) catch break :blk;
            out.appendSlice(allocator, "\n") catch break :blk;
            out.appendSlice(allocator, last_output.text) catch break :blk;
        }
        if (has_text) {
            out.appendSlice(allocator, "\n\nPartial output before failure:\n") catch break :blk;
            appendFailureOutputHead(&out, allocator, partial.?.text) catch break :blk;
            appendCaptureCapMarker(&out, allocator, partial.?.text_dropped_bytes) catch break :blk;
        }
        if (has_console) {
            out.appendSlice(allocator, "\n\nConsole output before failure:\n") catch break :blk;
            appendFailureOutputHead(&out, allocator, partial.?.console) catch break :blk;
            appendCaptureCapMarker(&out, allocator, partial.?.console_dropped_bytes) catch break :blk;
        }
        if (nested_calls.len > 0 or nested_overflow) {
            out.appendSlice(allocator, "\n\n") catch break :blk;
            appendNestedCallSummary(&out, allocator, failure_summary_title, nested_calls, nested_overflow) catch break :blk;
        }
        return out.toOwnedSlice(allocator) catch break :blk;
    }
    return allocator.dupe(u8, headline);
}

/// Formats the failure body around the already-allocated headline and
/// never fails: when the added sections cannot be allocated the body
/// degrades to the plain headline. The headline ownership transfers to
/// the returned body.
fn failureBody(
    allocator: Allocator,
    headline: []u8,
    partial: host_mod.PartialOutput,
    nested_calls: []const tool_runtime.NestedCallRecord,
    nested_overflow: bool,
    last_output: tool_runtime.NestedOutputExcerpt,
) []u8 {
    const body = formatFailureBody(allocator, headline, partial, nested_calls, nested_overflow, last_output) catch headline;
    if (body.ptr != headline.ptr) allocator.free(headline);
    return body;
}

/// Appends the success body output: console, then text, then the
/// completion value when the script called neither text() nor console.log
/// ("1 + 1" must answer "2", not an empty output the model reads as
/// silence and retries against). When the capture cap dropped bytes, one
/// shared marker line rides at the end so the model knows even the stored
/// copy is missing them.
fn appendSuccessOutput(out: *std.ArrayList(u8), allocator: Allocator, console: []const u8, text: []const u8, value: []const u8, capture_dropped_bytes: usize) Allocator.Error!void {
    try out.appendSlice(allocator, console);
    if (console.len > 0 and !std.mem.endsWith(u8, console, "\n")) try out.appendSlice(allocator, "\n");
    try out.appendSlice(allocator, text);
    if (text.len > 0 and !std.mem.endsWith(u8, text, "\n")) try out.appendSlice(allocator, "\n");
    if (out.items.len == 0 and value.len > 0 and !std.mem.eql(u8, value, "undefined")) {
        try out.appendSlice(allocator, value);
        try out.appendSlice(allocator, "\n");
    }
    if (capture_dropped_bytes > 0) {
        var marker_buf: [48]u8 = undefined;
        try out.appendSlice(allocator, text_utils.formatOmittedBytesMarker(&marker_buf, capture_dropped_bytes));
    }
}

/// Appends the nested call summary shared by the failure and success
/// bodies: the title line, one record line per call, and the overflow note
/// when flagged. The leading blank-line separator is the caller's
/// business: the failure body joins sections with "\n\n" while the success
/// body starts directly with the title. A record line renders the clamped
/// duration so the model can audit what each nested call cost.
fn appendNestedCallSummary(
    out: *std.ArrayList(u8),
    allocator: Allocator,
    title: []const u8,
    nested_calls: []const tool_runtime.NestedCallRecord,
    nested_overflow: bool,
) Allocator.Error!void {
    try out.appendSlice(allocator, title);
    try out.appendSlice(allocator, "\n");
    for (nested_calls) |record| {
        var line_buf: [128]u8 = undefined;
        const line = std.mem.print(&line_buf, "- {s}: {s} ({d}ms)\n", .{ record.name, tool_runtime.nestedOutcomeModelLabel(record.outcome), record.duration_ms }) catch return error.OutOfMemory;
        try out.appendSlice(allocator, line);
    }
    if (nested_overflow) {
        try out.appendSlice(allocator, "- ... additional calls not recorded\n");
    }
}

/// Assembles the success body: the nested call summary at the head, before
/// console/text/value, so a 4KiB externalized preview keeps it
/// model-visible (review F1). Without calls or overflow the body is byte
/// identical to the captured output alone. A summary-stage or
/// assembly-stage allocation failure returns the body without the
/// summary: a summary splice must never fail the result.
fn formatSuccessBody(
    allocator: Allocator,
    console: []const u8,
    text: []const u8,
    value: []const u8,
    nested_calls: []const tool_runtime.NestedCallRecord,
    nested_overflow: bool,
    capture_dropped_bytes: usize,
) Allocator.Error![]u8 {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);
    try appendSuccessOutput(&body, allocator, console, text, value, capture_dropped_bytes);
    if (nested_calls.len == 0 and !nested_overflow) {
        return body.toOwnedSlice(allocator);
    }
    var summary: std.ArrayList(u8) = .empty;
    defer summary.deinit(allocator);
    appendNestedCallSummary(&summary, allocator, success_summary_title, nested_calls, nested_overflow) catch {
        // Summary allocation failed: return the plain body.
        return body.toOwnedSlice(allocator);
    };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    blk: {
        out.appendSlice(allocator, summary.items) catch break :blk;
        if (body.items.len > 0) out.appendSlice(allocator, "\n") catch break :blk;
        out.appendSlice(allocator, body.items) catch break :blk;
        return out.toOwnedSlice(allocator) catch break :blk;
    }
    // Assembly allocation failed: the summary splice must never fail the
    // result, so return the plain unmodified body.
    return body.toOwnedSlice(allocator);
}

/// carries the script call's execution frame, including the runtime context
/// the nested admission path shares and the worker cancel flag the sandbox
/// interrupt handler polls.
/// One gate decision: the resolved codemode_catalog_bytes limit and where
/// it came from, so the notice names the source without re-deriving it.
const CatalogBudget = struct {
    bytes: ?usize,
    source: context_limits.Source,
};

/// Gate wiring for the tools.list() catalog budget: the resolved
/// codemode_catalog_bytes limit when the derived surface is live and the
/// limit is not off, null bytes otherwise.
fn catalogBudgetFor(derived_surface: bool, limits: context_limits.Values) CatalogBudget {
    if (!derived_surface) return .{ .bytes = null, .source = .compiled_default };
    const resolved = limits.get(.codemode_catalog_bytes);
    return .{ .bytes = resolved.value.normalBytes(), .source = resolved.source };
}

test "catalog budget gate opens only on the derived surface with a non-off limit" {
    var limits = context_limits.Values{};
    const default_gate = catalogBudgetFor(true, limits);
    try std.testing.expectEqual(
        @as(?usize, context_limits.Name.codemode_catalog_bytes.defaultBytes()),
        default_gate.bytes,
    );
    try std.testing.expectEqual(context_limits.Source.compiled_default, default_gate.source);
    try std.testing.expectEqual(@as(?usize, null), catalogBudgetFor(false, limits).bytes);
    limits.set(.codemode_catalog_bytes, .{ .value = .off, .source = .command_line });
    try std.testing.expectEqual(@as(?usize, null), catalogBudgetFor(true, limits).bytes);
    // The source travels with the gate so the notice can name it.
    limits.set(.codemode_catalog_bytes, .{ .value = .{ .bytes = 4096 }, .source = .command_line });
    const overridden = catalogBudgetFor(true, limits);
    try std.testing.expectEqual(@as(?usize, 4096), overridden.bytes);
    try std.testing.expectEqual(context_limits.Source.command_line, overridden.source);
}

pub fn call(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const state = ctx.codemode_host orelse return .{
        .failure = try ctx.allocator.dupe(u8, unavailable_message),
    };
    const input = erased.as(Input);

    // Record the script budget once per call so every nested shell run can be
    // capped at the remaining script wall clock instead of running unbounded.
    state.ambient_budget_ms = input.effective_timeout_ms;
    state.ambient_started_ms = io_mod.milliTimestamp();

    // The schema JSON strings live in this arena: they must outlive every
    // eval the sandbox runs and are freed when the call ends. The host
    // borrows the slices and never frees them.
    var schema_arena_state = std.heap.ArenaAllocator.init(ctx.allocator);
    defer schema_arena_state.deinit();
    // The gate selects between two compile-time faces; a script can only
    // name tools on the selected face, and every nested call still runs
    // the admission pipeline in bridge.call.
    const face = bridge.sandboxFace(builtin_tools.registry, state.derived_surface);
    const tool_schemas = bridge.schemas(schema_arena_state.allocator(), builtin_tools.registry, face) catch |err| {
        return .{ .failure = try ctx.allocator.print("codemode schema injection failed: {s}", .{@errorName(err)}) };
    };

    var sandbox = sandbox_mod.Sandbox.init(ctx.allocator, .{
        .timeout_ms = @intCast(input.effective_timeout_ms),
        .output_buffer_bytes = input.effective_output_buffer_bytes,
    });
    defer sandbox.deinit();
    // ISSUE-8: the sandbox has no cancel source of its own. The interrupt
    // handler polls the same atomic the worker cancel path sets.
    sandbox.cancel_flag = &state.runtime.worker.worker_cancel_requested;
    sandbox.host.setToolBackend(bridge.backend(state));
    sandbox.host.setToolFace(face);
    sandbox.host.setToolSchemas(tool_schemas);

    // T-13: the session's folded store seeds the script. Without a session
    // capability the store starts empty and its writes drop (pi :428).
    const initial_store = if (ctx.session_child_capability) |cap|
        cap.codemodeStore(ctx.allocator) catch return error.OutOfMemory
    else
        null;
    defer if (initial_store) |bytes| ctx.allocator.free(bytes);
    sandbox.host.store_initial = initial_store;

    // Gate one (structure): only the derived surface can enter the
    // budget path, so the shipped four-tool face stays byte-identical.
    // Gate three (config): an off limit disables selection. Gate two
    // (total bytes vs budget) is decided per call inside catalog.select.
    const catalog_budget = catalogBudgetFor(state.derived_surface, ctx.context_limits);
    sandbox.host.catalog_budget = catalog_budget.bytes;
    sandbox.host.catalog_source = catalog_budget.source;

    sandbox.start() catch |err| {
        return .{ .failure = try ctx.allocator.print("codemode script failed: {s}", .{@errorName(err)}) };
    };
    const outcome = sandbox.eval(input.script) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Cancelled => {
            // Wait-for-completion happened inside eval; discard the value and
            // report the cancel through the standard cancelled disposition.
            return error.Cancelled;
        },
        error.ScriptError => {
            // The engine keeps the script-visible exception text so the model
            // can correct the script instead of retrying blind.
            const partial = sandbox.host.takePartialOutput();
            defer ctx.allocator.free(partial.text);
            defer ctx.allocator.free(partial.console);
            const headline = try scriptErrorHeadline(
                ctx.allocator,
                sandbox.host.lastExceptionMessage(),
                sandbox.host.lastExceptionStage(),
            );
            return .{ .failure = failureBody(ctx.allocator, headline, partial, state.nested_calls[0..state.nested_call_count], state.nested_call_overflow, state.nested_output_excerpt) };
        },
        error.Timeout => {
            // ISSUE-23a: name the elapsed wall, the effective budget, its
            // source, and the @options fix. Non-Timeout errors keep the
            // plain error-name headline below.
            const partial = sandbox.host.takePartialOutput();
            defer ctx.allocator.free(partial.text);
            defer ctx.allocator.free(partial.console);
            const now_ms = io_mod.milliTimestamp();
            const started = state.ambient_started_ms orelse now_ms;
            const headline = try timeoutHeadline(ctx.allocator, now_ms - started, input.effective_timeout_ms, input.timeout_from_options);
            return .{ .failure = failureBody(ctx.allocator, headline, partial, state.nested_calls[0..state.nested_call_count], state.nested_call_overflow, state.nested_output_excerpt) };
        },
        else => {
            const partial = sandbox.host.takePartialOutput();
            defer ctx.allocator.free(partial.text);
            defer ctx.allocator.free(partial.console);
            const headline = try ctx.allocator.print("codemode script failed: {s}", .{@errorName(err)});
            return .{ .failure = failureBody(ctx.allocator, headline, partial, state.nested_calls[0..state.nested_call_count], state.nested_call_overflow, state.nested_output_excerpt) };
        },
    };
    var result = outcome;
    defer result.deinit();

    if (state.cancelled()) return error.Cancelled;

    // T-13: only a successful script's writes reach the session, as one
    // codemode_store line through the capability's log hook. A failed
    // append is a tool failure, so the model knows the state was not kept.
    if (ctx.session_child_capability) |cap| {
        if (try sandbox.host.storeWritesJson(ctx.allocator)) |writes| {
            defer ctx.allocator.free(writes);
            cap.appendCodemodeStore(writes) catch |err| {
                return .{ .failure = try ctx.allocator.print("codemode store append failed: {s}", .{@errorName(err)}) };
            };
        }
    }

    // ISSUE-11: the nested call summary rides at the head of the success
    // body so result-store externalization keeps it model-visible.
    const body = formatSuccessBody(
        ctx.allocator,
        result.console,
        result.text,
        result.value,
        state.nested_calls[0..state.nested_call_count],
        state.nested_call_overflow,
        result.text_dropped_bytes + result.console_dropped_bytes,
    ) catch return error.OutOfMemory;
    return .{ .success = body };
}

/// Reports that codemode is not itself a read-only observer: it runs
/// whitelisted tools through the admission pipeline and can mutate.
pub fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return false;
}

/// Reports that a script may take irreversible actions through nested calls.
pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return true;
}

test "decode requires a script string" {
    const allocator = std.testing.allocator;
    const decoded = try decode(.{ .allocator = allocator }, "{\"script\":\"1+1\"}");
    switch (decoded) {
        .input => |input| {
            defer input.deinit(allocator);
            const script_input: *Input = input.as(Input);
            try std.testing.expectEqualStrings("1+1", script_input.script);
        },
        .failure => |body| {
            defer allocator.free(body);
            return error.TestUnexpectedResult;
        },
    }
}

test "decode reports a missing script as a failure body" {
    const allocator = std.testing.allocator;
    const decoded = try decode(.{ .allocator = allocator }, "{}");
    switch (decoded) {
        .input => |input| {
            defer input.deinit(allocator);
            return error.TestUnexpectedResult;
        },
        .failure => |body| {
            defer allocator.free(body);
            try std.testing.expect(body.len > 0);
        },
    }
}

test "decode rejects an empty or header-only script with a correction" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { args: []const u8, expected: []const u8 }{
        .{ .args = "{\"script\":\"   \\n\\t\"}", .expected = "codemode script is empty" },
        .{ .args = "{\"script\":\"// @options: {\\\"timeout_ms\\\": 60000}\"}", .expected = "not followed by JavaScript" },
    };
    for (cases) |case| {
        const decoded = try decode(.{ .allocator = allocator }, case.args);
        switch (decoded) {
            .input => |input| {
                input.deinit(allocator);
                return error.TestUnexpectedResult;
            },
            .failure => |body| {
                defer allocator.free(body);
                try std.testing.expect(std.mem.find(u8, body, case.expected) != null);
            },
        }
    }
}

test "decode rejects a misplaced header and an unsupported field" {
    const allocator = std.testing.allocator;
    const misplaced = try decode(.{ .allocator = allocator }, "{\"script\":\"text(1);\\n// @options: {\\\"timeout_ms\\\": 60000}\"}");
    switch (misplaced) {
        .input => |input| {
            input.deinit(allocator);
            return error.TestUnexpectedResult;
        },
        .failure => |body| {
            defer allocator.free(body);
            try std.testing.expect(std.mem.find(u8, body, "must be the first non-empty line") != null);
        },
    }
    const unknown = try decode(.{ .allocator = allocator }, "{\"script\":\"// @options: {\\\"timeout\\\": 1}\\ntext(1);\"}");
    switch (unknown) {
        .input => |input| {
            input.deinit(allocator);
            return error.TestUnexpectedResult;
        },
        .failure => |body| {
            defer allocator.free(body);
            try std.testing.expect(std.mem.find(u8, body, "\"timeout\"") != null);
            try std.testing.expect(std.mem.find(u8, body, "timeout_ms and max_output_tokens") != null);
        },
    }
}

test "failure body without output or calls matches the plain one-liner" {
    const body = try formatFailureBody(std.testing.allocator, "codemode script failed: ScriptError: boom", null, &.{}, false, .{});
    defer std.testing.allocator.free(body);
    try std.testing.expectEqualStrings("codemode script failed: ScriptError: boom", body);
}
/// ISSUE-23a: composes the Timeout failure headline: the elapsed wall,
/// the effective budget, whether it came from the profile default or the
/// script's @options header, and the one-line fix. Pinned verbatim by the
/// tests below; the elapsed value is a single clock read at the failure
/// moment, so a Cancelled race only costs precision, never a crash.
fn timeoutHeadline(alloc: Allocator, elapsed_ms: i64, budget_ms: usize, from_options: bool) Allocator.Error![]u8 {
    return alloc.print(
        "codemode script failed: Timeout after {d}ms (budget {d}ms, from {s}); raise it with // @options: {{\"timeout_ms\": N}} on the first script line, max {d}; for a wait or a long command, end this script; in your next turn call the top-level shell tool with action=interact on the running session (interact is not available inside codemode) instead of sleeping in a loop",
        .{ @max(elapsed_ms, 0), budget_ms, if (from_options) "@options" else "default", host_mod.max_options_timeout_ms },
    );
}

// ISSUE-23a: the Timeout headline names the elapsed wall, the effective
// budget, where the budget came from, and the @options fix, so the model
// can raise the budget instead of retrying blind. Exact golden.
test "timeout headline names elapsed, budget, source, the cap, and the poll fix verbatim" {
    const headline = try timeoutHeadline(std.testing.allocator, 30123, 30_000, false);
    defer std.testing.allocator.free(headline);
    try std.testing.expectEqualStrings(
        "codemode script failed: Timeout after 30123ms (budget 30000ms, from default); " ++
            "raise it with // @options: {\"timeout_ms\": N} on the first script line, max 300000; " ++
            "for a wait or a long command, end this script; in your next turn call the top-level shell tool " ++
            "with action=interact on the running session (interact is not available inside codemode) instead of sleeping in a loop",
        headline,
    );
}

test "timeout headline pins the @options source verbatim" {
    const headline = try timeoutHeadline(std.testing.allocator, 5012, 5000, true);
    defer std.testing.allocator.free(headline);
    try std.testing.expectEqualStrings(
        "codemode script failed: Timeout after 5012ms (budget 5000ms, from @options); " ++
            "raise it with // @options: {\"timeout_ms\": N} on the first script line, max 300000; " ++
            "for a wait or a long command, end this script; in your next turn call the top-level shell tool " ++
            "with action=interact on the running session (interact is not available inside codemode) instead of sleeping in a loop",
        headline,
    );
}

test "decode records whether the script declared its timeout" {
    const allocator = std.testing.allocator;
    const plain = try decode(.{ .allocator = allocator }, "{\"script\":\"1+1\"}");
    switch (plain) {
        .input => |input| {
            defer input.deinit(allocator);
            try std.testing.expectEqual(false, input.as(Input).timeout_from_options);
        },
        .failure => return error.TestUnexpectedResult,
    }
    const declared = try decode(.{ .allocator = allocator }, "{\"script\":\"// @options: {\\\"timeout_ms\\\": 60000}\\n1+1\"}");
    switch (declared) {
        .input => |input| {
            defer input.deinit(allocator);
            try std.testing.expectEqual(true, input.as(Input).timeout_from_options);
        },
        .failure => return error.TestUnexpectedResult,
    }
}

// Plan v2 group 2: the failure body records durations, an intentional
// format change that replaces the ISSUE-9 substring expectation. Exact
// golden, hand-computed from the assembly order (headline, partial text,
// partial console, summary lines).
test "failure body records duration and partial output" {
    const text = try std.testing.allocator.dupe(u8, "found 3 files");
    const console = try std.testing.allocator.dupe(u8, "logged line");
    const records = [_]tool_runtime.NestedCallRecord{
        .{ .name = "read_file", .outcome = .ok, .duration_ms = 123 },
        .{ .name = "run_command", .outcome = .denied, .duration_ms = 0 },
    };
    const body = try formatFailureBody(std.testing.allocator, "codemode script failed: ScriptError: boom", .{ .text = text, .console = console }, &records, false, .{});
    defer std.testing.allocator.free(text);
    defer std.testing.allocator.free(console);
    defer std.testing.allocator.free(body);
    try std.testing.expectEqualStrings(
        "codemode script failed: ScriptError: boom\n" ++
            "\n" ++
            "Partial output before failure:\n" ++
            "found 3 files\n" ++
            "\n" ++
            "Console output before failure:\n" ++
            "logged line\n" ++
            "\n" ++
            "Nested tool calls before failure (not undone):\n" ++
            "- read_file: ok (123ms)\n" ++
            "- run_command: denied (0ms)\n",
        body,
    );
}

// ISSUE-23b: the excerpt section sits right after the headline, before
// the partial output sections, so a 4KiB result-store preview keeps it
// model-visible. Golden, hand-computed from the assembly order.
test "failure body shows the last nested output right after the headline" {
    var excerpt: tool_runtime.NestedOutputExcerpt = .{};
    excerpt.text = "{\"state\":\"running\",\"session_id\":\"shell-abc\",\"output_delta\":\"probe one\\n\"}";
    excerpt.name = "run_command";
    excerpt.outcome = .ok;
    excerpt.duration_ms = 31496;
    const text = try std.testing.allocator.dupe(u8, "found 3 files");
    defer std.testing.allocator.free(text);
    const body = try formatFailureBody(std.testing.allocator, "codemode script failed: Timeout after 31496ms (budget 30000ms, from default); raise it with // @options: {\"timeout_ms\": N} on the first script line, max 300000; for a wait or a long command, end this script; in your next turn call the top-level shell tool with action=interact on the running session (interact is not available inside codemode) instead of sleeping in a loop", .{ .text = text, .console = "" }, &.{}, false, excerpt);
    defer std.testing.allocator.free(body);
    try std.testing.expectEqualStrings(
        "codemode script failed: Timeout after 31496ms (budget 30000ms, from default); " ++
            "raise it with // @options: {\"timeout_ms\": N} on the first script line, max 300000; " ++
            "for a wait or a long command, end this script; in your next turn call the top-level shell tool " ++
            "with action=interact on the running session (interact is not available inside codemode) instead of sleeping in a loop\n" ++
            "\n" ++
            "Last nested output before failure (run_command, ok, 31496ms):\n" ++
            "{\"state\":\"running\",\"session_id\":\"shell-abc\",\"output_delta\":\"probe one\\n\"}\n" ++
            "\n" ++
            "Partial output before failure:\n" ++
            "found 3 files",
        body,
    );
}

test "failure body without an excerpt stays byte-identical to today" {
    const text = try std.testing.allocator.dupe(u8, "found 3 files");
    defer std.testing.allocator.free(text);
    const console = try std.testing.allocator.dupe(u8, "logged line");
    defer std.testing.allocator.free(console);
    const records = [_]tool_runtime.NestedCallRecord{
        .{ .name = "read_file", .outcome = .ok, .duration_ms = 123 },
    };
    const body = try formatFailureBody(std.testing.allocator, "codemode script failed: ScriptError: boom", .{ .text = text, .console = console }, &records, false, .{});
    defer std.testing.allocator.free(body);
    try std.testing.expectEqualStrings(
        "codemode script failed: ScriptError: boom\n" ++
            "\n" ++
            "Partial output before failure:\n" ++
            "found 3 files\n" ++
            "\n" ++
            "Console output before failure:\n" ++
            "logged line\n" ++
            "\n" ++
            "Nested tool calls before failure (not undone):\n" ++
            "- read_file: ok (123ms)\n",
        body,
    );
}

test "failure body keeps head and tail of oversized output" {
    const big = try std.testing.allocator.alloc(u8, 10_000);
    @memset(big, 'x');
    @memcpy(big[0..9], "HEAD-SENT");
    @memcpy(big[big.len - 9 ..], "TAIL-SENT");
    defer std.testing.allocator.free(big);
    const empty = try std.testing.allocator.dupe(u8, "");
    defer std.testing.allocator.free(empty);
    const body = try formatFailureBody(std.testing.allocator, "codemode script failed: Timeout", .{ .text = big, .console = empty }, &.{}, true, .{});
    defer std.testing.allocator.free(body);
    // A timed-out script's last lines are the ones the model needs, so the
    // body keeps head and tail joined by the shared omission marker; the
    // overflow flag still surfaces as an explicit note.
    try std.testing.expect(std.mem.find(u8, body, "HEAD-SENT") != null);
    try std.testing.expect(std.mem.find(u8, body, "TAIL-SENT") != null);
    try std.testing.expect(std.mem.find(u8, body, " bytes omitted]...") != null);
    try std.testing.expect(body.len < 8192);
    try std.testing.expect(std.mem.find(u8, body, "additional calls") != null);
}

test "failure body appends capture cap markers only when bytes dropped" {
    const text = try std.testing.allocator.dupe(u8, "found 3 files");
    defer std.testing.allocator.free(text);
    const console = try std.testing.allocator.dupe(u8, "logged line");
    defer std.testing.allocator.free(console);

    // No drops: body is unchanged from the plain shape.
    const plain = try formatFailureBody(std.testing.allocator, "codemode script failed: Timeout", .{ .text = text, .console = console }, &.{}, false, .{});
    defer std.testing.allocator.free(plain);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, plain, "bytes omitted]..."));

    // Capture cap hit on both streams: each stream's body ends with the
    // shared marker naming that stream's dropped count.
    const body = try formatFailureBody(std.testing.allocator, "codemode script failed: Timeout", .{
        .text = text,
        .console = console,
        .text_dropped_bytes = 500_000,
        .console_dropped_bytes = 700,
        .capture_limit_bytes = 1024 * 1024,
    }, &.{}, false, .{});
    defer std.testing.allocator.free(body);
    try std.testing.expect(std.mem.find(u8, body, "...[500000 bytes omitted]...") != null);
    try std.testing.expect(std.mem.find(u8, body, "...[700 bytes omitted]...") != null);
}

// Plan v2 group 1: the success body puts the summary at the head, before
// console/text/value, so a 4KiB externalized preview still shows it.
// Golden hand-computed from the plan's format: title, record lines, one
// blank line, then the ordinary body.
test "success body puts the nested call summary at the head" {
    const records = [_]tool_runtime.NestedCallRecord{
        .{ .name = "read_file", .outcome = .ok, .duration_ms = 123 },
        .{ .name = "run_command", .outcome = .failed, .duration_ms = 45 },
    };
    const body = try formatSuccessBody(std.testing.allocator, "", "", "done", &records, false, 0);
    defer std.testing.allocator.free(body);
    try std.testing.expectEqualStrings(
        "Nested tool calls (not undone):\n" ++
            "- read_file: ok (123ms)\n" ++
            "- run_command: failure (45ms)\n" ++
            "\n" ++
            "done\n",
        body,
    );
}

// Plan v2 group 1: every outcome renders with its duration, and the
// overflow flag adds the explicit note after the recorded lines.
test "success body summary covers every outcome and the overflow note" {
    const records = [_]tool_runtime.NestedCallRecord{
        .{ .name = "read_file", .outcome = .ok, .duration_ms = 123 },
        .{ .name = "run_command", .outcome = .failed, .duration_ms = 45 },
        .{ .name = "glob_files", .outcome = .denied, .duration_ms = 0 },
        .{ .name = "grep_files", .outcome = .cancelled, .duration_ms = 7 },
    };
    const body = try formatSuccessBody(std.testing.allocator, "logged\n", "", "", &records, true, 0);
    defer std.testing.allocator.free(body);
    try std.testing.expectEqualStrings(
        "Nested tool calls (not undone):\n" ++
            "- read_file: ok (123ms)\n" ++
            "- run_command: failure (45ms)\n" ++
            "- glob_files: denied (0ms)\n" ++
            "- grep_files: cancelled (7ms)\n" ++
            "- ... additional calls not recorded\n" ++
            "\n" ++
            "logged\n",
        body,
    );
}

// Plan v2 group 1: without nested calls the four output forms are byte
// identical to today's success assembly. This locks the invariant the
// green change must preserve; it passes before the summary exists.
test "success body appends the capture cap marker only when bytes dropped" {
    const allocator = std.testing.allocator;

    const plain = try formatSuccessBody(allocator, "logged\n", "", "", &.{}, false, 0);
    defer allocator.free(plain);
    try std.testing.expectEqualStrings("logged\n", plain);

    const capped = try formatSuccessBody(allocator, "logged\n", "", "", &.{}, false, 268);
    defer allocator.free(capped);
    // The capture cap marker rides at the end of the body and names the
    // bytes even the stored copy is missing.
    try std.testing.expectEqualStrings("logged\n\n...[268 bytes omitted]...\n", capped);
}

test "success body without nested calls matches today's four forms" {
    const allocator = std.testing.allocator;

    const console_only = try formatSuccessBody(allocator, "logged\n", "", "", &.{}, false, 0);
    defer allocator.free(console_only);
    try std.testing.expectEqualStrings("logged\n", console_only);

    const text_only = try formatSuccessBody(allocator, "", "result", "", &.{}, false, 0);
    defer allocator.free(text_only);
    try std.testing.expectEqualStrings("result\n", text_only);

    const value_only = try formatSuccessBody(allocator, "", "", "42", &.{}, false, 0);
    defer allocator.free(value_only);
    try std.testing.expectEqualStrings("42\n", value_only);

    const empty = try formatSuccessBody(allocator, "", "", "", &.{}, false, 0);
    defer allocator.free(empty);
    try std.testing.expectEqualStrings("", empty);
}

// Plan v2 group 3: capacity holds 32 records; past it the overflow flag
// adds the note. The failure form renders the full set with durations.
test "failure body renders 32 records plus the overflow note" {
    const records: [tool_runtime.max_nested_call_records]tool_runtime.NestedCallRecord =
        @splat(.{ .name = "glob_files", .outcome = .ok, .duration_ms = 5 });
    const overflow_line: []const u8 = "- ... additional calls not recorded\n";
    const repeated: []const u8 = text_utils.repeat("- glob_files: ok (5ms)\n", 32);
    const body = try formatFailureBody(std.testing.allocator, "codemode script failed: Timeout", null, &records, true, .{});
    defer std.testing.allocator.free(body);
    try std.testing.expectEqualStrings(
        "codemode script failed: Timeout\n" ++
            "\n" ++
            "Nested tool calls before failure (not undone):\n" ++
            repeated ++
            overflow_line,
        body,
    );
}

// Plan v2 group 3: the same 32-record overflow renders on the success path.
test "success body renders 32 records plus the overflow note" {
    const records: [tool_runtime.max_nested_call_records]tool_runtime.NestedCallRecord =
        @splat(.{ .name = "glob_files", .outcome = .ok, .duration_ms = 5 });
    const overflow_line: []const u8 = "- ... additional calls not recorded\n";
    const repeated: []const u8 = text_utils.repeat("- glob_files: ok (5ms)\n", 32);
    const body = try formatSuccessBody(std.testing.allocator, "", "", "done", &records, true, 0);
    defer std.testing.allocator.free(body);
    try std.testing.expectEqualStrings(
        "Nested tool calls (not undone):\n" ++
            repeated ++
            overflow_line ++
            "\n" ++
            "done\n",
        body,
    );
}

// Plan v2 group 4: the failure report never fails - every induced
// allocation failure degrades to the plain headline (ISSUE-9 contract the
// shared renderer must preserve), and iterations without an injected
// failure always start with the headline.
test "failure body degrades to the headline under allocation failures" {
    const backing = shared_testing.no_resize;
    const records = [_]tool_runtime.NestedCallRecord{
        .{ .name = "read_file", .outcome = .ok, .duration_ms = 123 },
    };
    const text = try backing.dupe(u8, "found 3 files");
    defer backing.free(text);
    var fail_index: usize = 0;
    while (fail_index < 32) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(backing, .{ .fail_index = fail_index });
        const body = formatFailureBody(failing.allocator(), "codemode script failed: ScriptError: boom", .{ .text = text, .console = "" }, &records, false, .{}) catch |err| switch (err) {
            error.OutOfMemory => continue,
        };
        defer backing.free(body);
        if (failing.has_induced_failure) {
            // The degrade contract: the whole headline, nothing added.
            try std.testing.expectEqualStrings("codemode script failed: ScriptError: boom", body);
        } else {
            try std.testing.expect(std.mem.startsWith(u8, body, "codemode script failed: ScriptError: boom"));
        }
    }
}

// Plan v2 group 4, review-green Medium: an allocation failure after the
// body itself was built - in the summary build or the summary splice -
// must return the plain unmodified body, never fail the result with
// error.OutOfMemory. The sweep uses the standard testing allocator so the
// degrade path can hand back the already-built body buffer in place; a
// never-resizing backing would make every allocation after the first
// failure fail, which is not the OOM shape being pinned here. The final
// assertion pins the Medium: at least one post-body failure degraded to
// the plain body.
test "success body keeps a whole body under allocation failures" {
    const records = [_]tool_runtime.NestedCallRecord{
        .{ .name = "read_file", .outcome = .ok, .duration_ms = 123 },
    };
    var saw_plain_degrade = false;
    var fail_index: usize = 0;
    while (fail_index < 64) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        const body = formatSuccessBody(failing.allocator(), "logged\n", "", "", &records, false, 0) catch |err| switch (err) {
            // The captured output itself could not be built; there is no
            // body to return, so the failure propagates.
            error.OutOfMemory => continue,
        };
        defer std.testing.allocator.free(body);
        if (!failing.has_induced_failure) continue;
        const plain = std.mem.eql(u8, body, "logged\n");
        const complete = std.mem.eql(
            u8,
            body,
            "Nested tool calls (not undone):\n- read_file: ok (123ms)\n\nlogged\n",
        );
        try std.testing.expect(plain or complete);
        if (plain) saw_plain_degrade = true;
    }
    try std.testing.expect(saw_plain_degrade);
}

// Plan v2 group 9 (review F1): with a session child capability in place,
// a success body over the 16KiB externalization threshold still shows the
// head summary in the model-visible preview. The body is built through the
// same seam the success path uses, so it is red until the summary exists.
test "externalized success result keeps the head summary visible" {
    const allocator = std.testing.allocator;
    var memory = session_child_store.MemoryBlobsForTesting.init(allocator);
    defer memory.deinit();
    var capability = try session_child_store.SessionChildCapability.initBlobs(
        allocator,
        memory.blobs(),
        "",
        .writable,
    );
    defer capability.deinit();

    const records = [_]tool_runtime.NestedCallRecord{
        .{ .name = "read_file", .outcome = .ok, .duration_ms = 123 },
    };
    const body = try formatSuccessBody(allocator, "", "", "done", &records, false, 0);
    defer allocator.free(body);
    // Pad past the externalization threshold so the store externalizes and
    // the model sees only the head preview.
    var padded: std.ArrayList(u8) = .empty;
    defer padded.deinit(allocator);
    try padded.appendSlice(allocator, body);
    try padded.appendNTimes(allocator, 'x', 20 * 1024);

    const prepared = try result_store.prepareManaged(
        allocator,
        &capability,
        "success-1",
        "codemode",
        padded.items.len,
        padded.items,
        64 * 1024,
    );
    defer allocator.free(prepared.model_output);
    defer allocator.free(@constCast(prepared.memory.output_handle.?));
    defer allocator.free(@constCast(prepared.memory.preview.?));

    try std.testing.expect(std.mem.find(u8, prepared.model_output, "Nested tool calls (not undone):") != null);
    try std.testing.expect(std.mem.find(u8, prepared.model_output, "- read_file: ok (123ms)") != null);
}

// ISSUE-10: script-level @options budget. The header is the first
// non-empty line comment; parsing and clamping are pure so the bounds are
// unit-tested. The bound constants live in host.zig.
const options_header_prefix = "// @options:";

const ScriptOptions = struct {
    timeout_ms: ?u64 = null,
    max_output_tokens: ?u64 = null,
};

/// Which @options field crossed its bound, with the value the script
/// actually declared, so the rejection text can echo it. Fixed-buffer:
/// the parsed JSON lives in a short-lived arena and the message is
/// composed after it dies.
const OptionsViolation = struct {
    bytes: [96]u8 = undefined,
    text: []const u8 = "",

    fn set(self: *OptionsViolation, message: []const u8) void {
        const take = @min(message.len, self.bytes.len);
        @memcpy(self.bytes[0..take], message[0..take]);
        self.text = self.bytes[0..take];
    }
};

const EffectiveOptions = struct {
    timeout_ms: usize,
    output_buffer_bytes: usize,
};

const OptionsParseError = error{ Malformed, OutOfRange, Misplaced, UnknownField };

/// Parses the script-level @options header from the first non-empty line.
/// A header after any content line is rejected rather than read as a
/// comment, so a budget the script declared can never be silently ignored.
/// A header line must hold a JSON object with integer timeout_ms and
/// max_output_tokens, or the script is rejected.
fn parseScriptOptions(
    script: []const u8,
    violation: ?*OptionsViolation,
) OptionsParseError!ScriptOptions {
    var options: ScriptOptions = .{};
    var header_seen = false;
    var content_seen = false;
    var rest = script;
    while (rest.len > 0) {
        const line_end = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
        const line = std.mem.trimStart(u8, rest[0..line_end], " \t\r");
        if (line.len > 0) {
            if (std.mem.startsWith(u8, line, options_header_prefix)) {
                if (content_seen or header_seen) return error.Misplaced;
                options = try parseOptionsHeader(line[options_header_prefix.len..], violation);
                header_seen = true;
            } else {
                content_seen = true;
            }
        }
        rest = rest[if (line_end < rest.len) line_end + 1 else rest.len..];
    }
    return options;
}

/// Whether the script carries any line other than leading blank lines and
/// the optional first-line @options header. An empty script, or one that is
/// only a header, never reaches the engine: it has nothing to run, and the
/// model gets the correction instead of an empty success.
fn scriptHasBody(script: []const u8) bool {
    var header_seen = false;
    var rest = script;
    while (rest.len > 0) {
        const line_end = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
        const line = std.mem.trimStart(u8, rest[0..line_end], " \t\r");
        if (line.len > 0) {
            if (!header_seen and std.mem.startsWith(u8, line, options_header_prefix)) {
                header_seen = true;
            } else {
                return true;
            }
        }
        rest = rest[if (line_end < rest.len) line_end + 1 else rest.len..];
    }
    return false;
}

/// Parses the JSON payload after the `// @options:` prefix. Malformed JSON,
/// an empty payload, or a non-integer field value rejects the script;
/// timeout_ms outside [1000, 300000] and max_output_tokens of 0 do too.
/// An unsupported field is rejected with its name, so a typo cannot leave
/// the script on a budget the model did not intend; missing fields stay null.
fn parseOptionsHeader(
    json_text_in: []const u8,
    violation: ?*OptionsViolation,
) OptionsParseError!ScriptOptions {
    const json_text = std.mem.trimStart(u8, json_text_in, " \t\r");
    if (json_text.len == 0) return error.Malformed;

    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), json_text, .{}) catch return error.Malformed;
    if (parsed != .object) return error.Malformed;

    var options: ScriptOptions = .{};
    var it = parsed.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        if (std.mem.eql(u8, key, "timeout_ms")) {
            options.timeout_ms = try optionsInteger(value, key, violation);
        } else if (std.mem.eql(u8, key, "max_output_tokens")) {
            options.max_output_tokens = try optionsInteger(value, key, violation);
        } else {
            // The field name travels in the violation buffer; the message is
            // composed after the parse arena dies.
            if (violation) |buffer| buffer.set(key);
            return error.UnknownField;
        }
    }
    if (options.timeout_ms) |timeout_ms| {
        if (timeout_ms < host_mod.min_options_timeout_ms or timeout_ms > host_mod.max_options_timeout_ms) {
            recordViolation(violation, "timeout_ms", timeout_ms);
            return error.OutOfRange;
        }
    }
    if (options.max_output_tokens) |tokens| {
        if (tokens == 0) {
            recordViolation(violation, "max_output_tokens", tokens);
            return error.OutOfRange;
        }
    }
    return options;
}

/// Accepts only JSON integers; any other value type is malformed. A
/// negative integer is out of range and records the value it rejected.
fn optionsInteger(
    value: std.json.Value,
    key: []const u8,
    violation: ?*OptionsViolation,
) OptionsParseError!u64 {
    return switch (value) {
        .integer => |i| if (i < 0) blk: {
            recordViolation(violation, key, i);
            break :blk error.OutOfRange;
        } else @intCast(i),
        else => error.Malformed,
    };
}

/// Names the field and the value the script declared, so the rejection
/// can echo what was actually sent (ISSUE-25).
fn recordViolation(violation: ?*OptionsViolation, key: []const u8, value: i128) void {
    const buffer = violation orelse return;
    var text: [96]u8 = undefined;
    if (std.mem.print(&text, "{s}: {d}", .{ key, value })) |rendered| {
        buffer.set(rendered);
    } else |_| {}
}

/// The model-visible text for an @options value outside its bound. The
/// range numbers come from the host constants so the message cannot drift
/// from the bounds the parser enforces, and a timeout_ms or
/// max_output_tokens violation appends a copyable valid header line
/// (ISSUE-33 phenomenon 2).
fn optionsOutOfRangeMessage(alloc: Allocator, violation: *const OptionsViolation) Allocator.Error![]u8 {
    const range =
        "codemode @options out of range. timeout_ms must be {d}..{d} and max_output_tokens must be greater than 0.";
    const bounds = .{ host_mod.min_options_timeout_ms, host_mod.max_options_timeout_ms };
    if (violation.text.len == 0) return alloc.print(range, bounds);
    if (std.mem.startsWith(u8, violation.text, "timeout_ms")) {
        return alloc.print(range ++ " (received {s}). A valid header line is: // @options: {{\"timeout_ms\": {d}}}", .{ bounds[0], bounds[1], violation.text, host_mod.max_options_timeout_ms });
    }
    return alloc.print(range ++ " (received {s}). A valid header line is: // @options: {{\"max_output_tokens\": {d}}}", .{ bounds[0], bounds[1], violation.text, host_mod.max_options_output_tokens });
}

/// The model-visible text for an unsupported @options field. The field name
/// comes from the violation buffer and is echoed, so a typo such as
/// "timeout" is visible next to the two fields that are accepted.
fn optionsUnknownFieldMessage(alloc: Allocator, violation: *const OptionsViolation) Allocator.Error![]u8 {
    const supported = "timeout_ms and max_output_tokens";
    if (violation.text.len == 0) {
        return alloc.print("codemode @options has an unsupported field; the supported fields are {s}.", .{supported});
    }
    return alloc.print(
        "codemode @options has an unsupported field \"{s}\"; the supported fields are {s}. Remove it or fix its spelling.",
        .{ violation.text, supported },
    );
}

/// The model-visible text for a missing or mistyped top-level "script"
/// field: the decoder's contract sentence plus the keys actually sent.
fn scriptFieldFailure(alloc: Allocator, base: []const u8, object: std.json.ObjectMap) Allocator.Error![]u8 {
    if (object.count() == 0) return alloc.print("{s}; received no top-level keys", .{base});
    var tmp_state = std.heap.ArenaAllocator.init(alloc);
    defer tmp_state.deinit();
    const tmp = tmp_state.allocator();
    var names: std.ArrayList([]const u8) = .empty;
    var it = object.iterator();
    while (it.next()) |entry| try names.append(tmp, entry.key_ptr.*);
    sort_utils.sort([]const u8, names.items, {}, lessKeyName);
    return alloc.print("{s}; received top-level keys: {s}", .{ base, try std.mem.join(tmp, ", ", names.items) });
}

fn lessKeyName(_: void, lhs: []const u8, rhs: []const u8) bool {
    return std.mem.order(u8, lhs, rhs) == .lt;
}

/// The failure headline for a ScriptError, with the engine's exception
/// text when the host has one and the eval stage when it does not.
fn scriptErrorHeadline(
    alloc: Allocator,
    message: ?[]const u8,
    stage: host_mod.ErrorStage,
) Allocator.Error![]u8 {
    if (message) |text| {
        if (text.len > 0) return alloc.print("codemode script failed: ScriptError: {s}", .{text});
    }
    return alloc.print(
        "codemode script failed: ScriptError: no engine message (stage: {s})",
        .{@tagName(stage)},
    );
}

/// Clamps declared options into the effective sandbox budget: the declared
/// timeout replaces the host default, and the declared token budget becomes
/// an output byte cap at 4 bytes per token, saturated at the host's hard
/// cap (max_options_output_tokens) and never below the 1KiB floor.
fn effectiveScriptOptions(options: ScriptOptions) EffectiveOptions {
    const timeout_ms: usize = if (options.timeout_ms) |declared|
        @intCast(declared)
    else
        host_mod.default_timeout_ms;

    const output_buffer_bytes: usize = if (options.max_output_tokens) |declared| blk: {
        const capped_tokens: u64 = @min(declared, host_mod.max_options_output_tokens);
        const bytes: usize = @intCast(capped_tokens * 4);
        break :blk @max(host_mod.options_output_floor_bytes, @min(bytes, host_mod.default_capture_buffer_bytes));
    } else host_mod.default_capture_buffer_bytes;

    return .{ .timeout_ms = timeout_ms, .output_buffer_bytes = output_buffer_bytes };
}

test "parseScriptOptions reads a first-line header" {
    const opts = try parseScriptOptions("// @options: {\"timeout_ms\": 60000, \"max_output_tokens\": 4096}\ntext(\"hi\");", null);
    try std.testing.expectEqual(@as(?u64, 60000), opts.timeout_ms);
    try std.testing.expectEqual(@as(?u64, 4096), opts.max_output_tokens);
}

test "parseScriptOptions rejects a header after the script starts" {
    // pi rejects an options line that is not the first line; otherwise the
    // declared budget silently does nothing.
    try std.testing.expectError(
        error.Misplaced,
        parseScriptOptions("console.log(1);\n// @options: {\"timeout_ms\": 60000}", null),
    );
    try std.testing.expectError(
        error.Misplaced,
        parseScriptOptions("// @options: {\"timeout_ms\": 60000}\n// @options: {\"timeout_ms\": 90000}\ntext(\"hi\");", null),
    );
    // Leading blank lines are still fine: the header is the first non-empty
    // line, which is what the message and the docs say.
    const opts = try parseScriptOptions("\n \n// @options: {\"timeout_ms\": 60000}\ntext(\"hi\");", null);
    try std.testing.expectEqual(@as(?u64, 60000), opts.timeout_ms);
}

test "parseScriptOptions rejects an unsupported field and names it" {
    var violation: OptionsViolation = .{};
    try std.testing.expectError(
        error.UnknownField,
        parseScriptOptions("// @options: {\"timeout\": 60000}\ntext(\"hi\");", &violation),
    );
    try std.testing.expectEqualStrings("timeout", violation.text);
    // A supported field next to an unsupported one is still rejected, so a
    // half-typoed header never runs with the half that parsed.
    try std.testing.expectError(
        error.UnknownField,
        parseScriptOptions("// @options: {\"timeout_ms\": 60000, \"max_tokens\": 10}\ntext(\"hi\");", null),
    );
}

test "scriptHasBody rejects empty, whitespace, and header-only scripts" {
    try std.testing.expect(!scriptHasBody(""));
    try std.testing.expect(!scriptHasBody("  \n\t\r\n"));
    try std.testing.expect(!scriptHasBody("// @options: {\"timeout_ms\": 60000}"));
    try std.testing.expect(!scriptHasBody("// @options: {\"timeout_ms\": 60000}\n  \n"));
    try std.testing.expect(scriptHasBody("// @options: {\"timeout_ms\": 60000}\ntext(\"hi\");"));
    try std.testing.expect(scriptHasBody("text(\"hi\");"));
}

test "parseScriptOptions falls back to defaults without a header" {
    const opts = try parseScriptOptions("text(\"done\");", null);
    try std.testing.expectEqual(@as(?u64, null), opts.timeout_ms);
    try std.testing.expectEqual(@as(?u64, null), opts.max_output_tokens);
}

test "parseScriptOptions rejects malformed json and out-of-range values" {
    try std.testing.expectError(error.Malformed, parseScriptOptions("// @options: {oops}", null));
    try std.testing.expectError(error.Malformed, parseScriptOptions("// @options:", null));
    try std.testing.expectError(error.OutOfRange, parseScriptOptions("// @options: {\"timeout_ms\": 999}\ntext(\"hi\");", null));
    try std.testing.expectError(error.OutOfRange, parseScriptOptions("// @options: {\"timeout_ms\": 300001}\ntext(\"hi\");", null));
    try std.testing.expectError(error.OutOfRange, parseScriptOptions("// @options: {\"max_output_tokens\": 0}\ntext(\"hi\");", null));
    try std.testing.expectError(error.Malformed, parseScriptOptions("// @options: {\"timeout_ms\": \"60000\"}\ntext(\"hi\");", null));
}

test "parseScriptOptions accepts the bounds" {
    const low = try parseScriptOptions("// @options: {\"timeout_ms\": 1000}\ntext(\"hi\");", null);
    try std.testing.expectEqual(@as(?u64, 1000), low.timeout_ms);
    const high = try parseScriptOptions("// @options: {\"timeout_ms\": 300000}\ntext(\"hi\");", null);
    try std.testing.expectEqual(@as(?u64, 300000), high.timeout_ms);
    // T-33c: the previous cap stays legal inside the raised range.
    const mid = try parseScriptOptions("// @options: {\"timeout_ms\": 120000}\ntext(\"hi\");", null);
    try std.testing.expectEqual(@as(?u64, 120000), mid.timeout_ms);
}

test "effectiveScriptOptions clamps timeout and saturates tokens" {
    const defaults = effectiveScriptOptions(.{});
    try std.testing.expectEqual(@as(usize, 30_000), defaults.timeout_ms);
    try std.testing.expectEqual(@as(usize, 1024 * 1024), defaults.output_buffer_bytes);

    const declared = effectiveScriptOptions(.{ .timeout_ms = 60_000, .max_output_tokens = 4_096 });
    try std.testing.expectEqual(@as(usize, 60_000), declared.timeout_ms);
    try std.testing.expectEqual(@as(usize, 16_384), declared.output_buffer_bytes);

    // A huge token value saturates at the token cap, which now matches
    // the 1MiB capture cap, and never overflows.
    const huge = effectiveScriptOptions(.{ .max_output_tokens = std.math.maxInt(u64) });
    try std.testing.expectEqual(@as(usize, 1024 * 1024), huge.output_buffer_bytes);

    // Small token values hold the floor.
    const tiny = effectiveScriptOptions(.{ .max_output_tokens = 1 });
    try std.testing.expectEqual(@as(usize, 1_024), tiny.output_buffer_bytes);
}

test "effectiveScriptOptions token ceiling reaches the capture cap" {
    // C1: the declared-token ceiling now matches the 1MiB capture cap, so
    // a script that declares a big budget gets the same buffer as one
    // that declares nothing, and the tools.zig description stays true.
    const at_cap = effectiveScriptOptions(.{ .max_output_tokens = 262_144 });
    try std.testing.expectEqual(@as(usize, 1024 * 1024), at_cap.output_buffer_bytes);

    const over_cap = effectiveScriptOptions(.{ .max_output_tokens = 262_145 });
    try std.testing.expectEqual(@as(usize, 1024 * 1024), over_cap.output_buffer_bytes);
}

// ISSUE-24: a ScriptError whose engine message was lost must still name
// the error type and the stage, so the model has something to correct.
test "scriptErrorHeadline keeps the message and falls back to the stage" {
    const alloc = std.testing.allocator;

    const kept = try scriptErrorHeadline(alloc, "boom", .runtime);
    defer alloc.free(kept);
    try std.testing.expectEqualStrings("codemode script failed: ScriptError: boom", kept);

    const empty_message = try scriptErrorHeadline(alloc, "", .runtime);
    defer alloc.free(empty_message);
    try std.testing.expectEqualStrings(
        "codemode script failed: ScriptError: no engine message (stage: runtime)",
        empty_message,
    );

    const lost_compile = try scriptErrorHeadline(alloc, null, .compile);
    defer alloc.free(lost_compile);
    try std.testing.expectEqualStrings(
        "codemode script failed: ScriptError: no engine message (stage: compile)",
        lost_compile,
    );
}

// ISSUE-25: a missing "script" field reports the keys the model actually
// sent, sorted so the message is stable.
test "scriptFieldFailure echoes the top-level keys the model sent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const alloc = std.testing.allocator;
    const base = "codemode requires string field \"script\"";

    const two = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{\"language\":\"python\",\"code\":\"1\"}", .{});
    const failure = try scriptFieldFailure(alloc, base, two.object);
    defer alloc.free(failure);
    try std.testing.expectEqualStrings(
        "codemode requires string field \"script\"; received top-level keys: code, language",
        failure,
    );

    const none = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{}", .{});
    const empty_failure = try scriptFieldFailure(alloc, base, none.object);
    defer alloc.free(empty_failure);
    try std.testing.expectEqualStrings(
        "codemode requires string field \"script\"; received no top-level keys",
        empty_failure,
    );
}

// ISSUE-25: an @options value outside its bound is echoed back next to
// the range sentence.
test "@options violations echo the value the script declared" {
    var violation: OptionsViolation = .{};
    try std.testing.expectError(
        error.OutOfRange,
        parseScriptOptions("// @options: {\"timeout_ms\": 999}\ntext(\"hi\");", &violation),
    );
    try std.testing.expectEqualStrings("timeout_ms: 999", violation.text);
    const message = try optionsOutOfRangeMessage(std.testing.allocator, &violation);
    defer std.testing.allocator.free(message);
    try std.testing.expectEqualStrings(
        "codemode @options out of range. timeout_ms must be 1000..300000 " ++
            "and max_output_tokens must be greater than 0. (received timeout_ms: 999). " ++
            "A valid header line is: // @options: {\"timeout_ms\": 300000}",
        message,
    );

    var tokens: OptionsViolation = .{};
    try std.testing.expectError(
        error.OutOfRange,
        parseScriptOptions("// @options: {\"max_output_tokens\": 0}\ntext(\"hi\");", &tokens),
    );
    try std.testing.expectEqualStrings("max_output_tokens: 0", tokens.text);
    const tokens_message = try optionsOutOfRangeMessage(std.testing.allocator, &tokens);
    defer std.testing.allocator.free(tokens_message);
    try std.testing.expectEqualStrings(
        "codemode @options out of range. timeout_ms must be 1000..300000 " ++
            "and max_output_tokens must be greater than 0. (received max_output_tokens: 0). " ++
            "A valid header line is: // @options: {\"max_output_tokens\": 262144}",
        tokens_message,
    );

    var negative: OptionsViolation = .{};
    try std.testing.expectError(
        error.OutOfRange,
        parseScriptOptions("// @options: {\"timeout_ms\": -5}\ntext(\"hi\");", &negative),
    );
    try std.testing.expectEqualStrings("timeout_ms: -5", negative.text);
}

// T-13 (ISSUE-13): the store flush. A successful script's buffered writes
// append one codemode_store entry through the session capability; failed,
// timed-out and cancelled scripts append nothing, and without a session
// capability writes drop silently (pi execute.js :428, :546-549).

const store_test_worker_runtime = @import("../../core/agent/worker_runtime.zig");
const store_test_session_runtime = @import("../../core/session/session.zig");
const store_test_context_contract = @import("../../core/workspace/context_contract.zig");
const store_test_command_contract = @import("../../core/execution/command_contract.zig");
const store_test_types = @import("../../core/shared/types.zig");

fn storeTestGatherContext(_: Allocator, _: store_test_context_contract.InitialContextInput) store_test_context_contract.ProviderError!store_test_context_contract.ProviderContext {
    return .{};
}

fn storeTestAppendStatic(_: store_test_context_contract.StaticContextInput, _: Allocator, _: *std.ArrayList(store_test_types.ChatMessage)) store_test_context_contract.ProviderError!void {}

fn storeTestAppendTransient(_: store_test_context_contract.TransientContextInput, _: Allocator, _: *std.ArrayList(store_test_types.ChatMessage)) store_test_context_contract.ProviderError!void {}

fn storeTestOutputChunk(_: *anyopaque, _: ?store_test_types.ToolLifecycleId, _: store_test_command_contract.CommandOutputStream, _: []const u8) anyerror!void {}

/// Minimal runtime fixture for the store flush tests, shaped like the
/// bridge's TestCodemodeRuntime: the scripts here call no nested tools.
const StoreTestRuntime = struct {
    worker: store_test_worker_runtime.WorkerRuntime = .{},
    session: store_test_session_runtime.SessionRuntime = .{ .max_history_turns = 8 },

    fn deinit(self: *StoreTestRuntime, alloc: Allocator) void {
        self.worker.deinit(alloc);
        self.session.deinit(alloc);
    }

    fn context(self: *StoreTestRuntime) tool_runtime.Context {
        return .{
            .workspace_root = ".",
            .ignored_list_entries = &.{},
            .max_list_entries = 100,
            .max_read_file_bytes = 64 * 1024,
            .max_read_file_lines = 400,
            .max_read_file_line_len = 2000,
            .max_command_output_bytes = 64 * 1024,
            .api_key = "",
            .model = "",
            .gateway_retry_count = 0,
            .gateway_chat_url = "",
            .agent_step_limit = 0,
            .permission_mode = .ask,
            .permission_grants = &.{},
            .permission_rules = .{},
            .worker = &self.worker,
            .session = &self.session,
            .context_registry = .{ .default_provider = .{
                .id = "test.codemode_store_context",
                .gather_project_context_fn = storeTestGatherContext,
                .select_applicable_project_context_fn = store_test_context_contract.selectNoApplicableProjectContext,
                .append_static_fn = storeTestAppendStatic,
                .append_transient_fn = storeTestAppendTransient,
            } },
            .output_chunk_ctx = undefined,
            .on_output_chunk = storeTestOutputChunk,
        };
    }
};

/// A session log probe standing in for the adapter's store hook: it records
/// every append and serves the injected map as the folded store.
const StoreLogProbe = struct {
    alloc: Allocator,
    initial: ?[]const u8 = null,
    appended: std.ArrayList([]u8) = .empty,
    fail_append: bool = false,

    fn deinit(self: *StoreLogProbe) void {
        for (self.appended.items) |data| self.alloc.free(data);
        self.appended.deinit(self.alloc);
    }

    fn hook(self: *StoreLogProbe) session_child_store.StoreLog {
        return .{ .ctx = self, .readFn = read, .appendFn = append };
    }

    fn read(ctx: *anyopaque, alloc: Allocator) anyerror!?[]u8 {
        const self: *StoreLogProbe = @ptrCast(@alignCast(ctx));
        return if (self.initial) |value| try alloc.dupe(u8, value) else null;
    }

    fn append(ctx: *anyopaque, data: []const u8) anyerror!void {
        const self: *StoreLogProbe = @ptrCast(@alignCast(ctx));
        if (self.fail_append) return error.Io;
        try self.appended.append(self.alloc, try self.alloc.dupe(u8, data));
    }
};

fn runStoreCall(
    allocator: Allocator,
    rt: *StoreTestRuntime,
    capability: ?*session_child_store.SessionChildCapability,
    script: []const u8,
) !tool_dispatch.ToolResult {
    var state = tool_runtime.CodemodeHostState{
        .runtime = rt.context(),
        .script_call = .{ .id = "codemode-store-call", .name = "codemode", .arguments_json = "{}" },
    };
    const ctx: tool_dispatch.DispatchContext = .{
        .allocator = allocator,
        .codemode_host = &state,
        .session_child_capability = capability,
    };
    var args: std.Io.Writer.Allocating = .init(allocator);
    defer args.deinit();
    try args.writer.writeAll("{\"script\":");
    try std.json.Stringify.value(script, .{}, &args.writer);
    try args.writer.writeByte('}');
    const decoded = try decode(ctx, args.written());
    const input = switch (decoded) {
        .input => |input| input,
        .failure => |body| {
            allocator.free(body);
            return error.TestUnexpectedResult;
        },
    };
    defer input.deinit(allocator);
    return call(ctx, input);
}

fn storeTestCapability(
    allocator: Allocator,
    memory: *session_child_store.MemoryBlobsForTesting,
    probe: *StoreLogProbe,
) !session_child_store.SessionChildCapability {
    var capability = try session_child_store.SessionChildCapability.initBlobs(allocator, memory.blobs(), "", .writable);
    errdefer capability.deinit();
    capability.setStoreLog(probe.hook());
    return capability;
}

test "a successful script appends its store writes as one codemode_store entry" {
    const allocator = std.testing.allocator;
    var rt = StoreTestRuntime{};
    defer rt.deinit(allocator);
    var probe = StoreLogProbe{ .alloc = allocator };
    defer probe.deinit();
    var memory = session_child_store.MemoryBlobsForTesting.init(allocator);
    defer memory.deinit();
    var capability = try storeTestCapability(allocator, &memory, &probe);
    defer capability.deinit();

    const result = try runStoreCall(allocator, &rt, &capability,
        \\store("k", {v: 1}); store("gone", undefined); text("ok");
    );
    defer result.deinit(allocator);
    try std.testing.expect(result == .success);
    try std.testing.expectEqual(@as(usize, 1), probe.appended.items.len);
    try std.testing.expectEqualStrings("{\"set\":{\"k\":{\"v\":1}},\"delete\":[\"gone\"]}", probe.appended.items[0]);
}

test "a successful script with no store writes appends nothing" {
    const allocator = std.testing.allocator;
    var rt = StoreTestRuntime{};
    defer rt.deinit(allocator);
    var probe = StoreLogProbe{ .alloc = allocator };
    defer probe.deinit();
    var memory = session_child_store.MemoryBlobsForTesting.init(allocator);
    defer memory.deinit();
    var capability = try storeTestCapability(allocator, &memory, &probe);
    defer capability.deinit();

    const result = try runStoreCall(allocator, &rt, &capability, "text(\"ok\");");
    defer result.deinit(allocator);
    try std.testing.expect(result == .success);
    try std.testing.expectEqual(@as(usize, 0), probe.appended.items.len);
}

test "a script error never appends its store writes" {
    const allocator = std.testing.allocator;
    var rt = StoreTestRuntime{};
    defer rt.deinit(allocator);
    var probe = StoreLogProbe{ .alloc = allocator };
    defer probe.deinit();
    var memory = session_child_store.MemoryBlobsForTesting.init(allocator);
    defer memory.deinit();
    var capability = try storeTestCapability(allocator, &memory, &probe);
    defer capability.deinit();

    const result = try runStoreCall(allocator, &rt, &capability,
        \\store("k", 1); throw new Error("boom");
    );
    defer result.deinit(allocator);
    try std.testing.expect(result == .failure);
    try std.testing.expectEqual(@as(usize, 0), probe.appended.items.len);
}

test "a timed-out script never appends its store writes" {
    const allocator = std.testing.allocator;
    var rt = StoreTestRuntime{};
    defer rt.deinit(allocator);
    var probe = StoreLogProbe{ .alloc = allocator };
    defer probe.deinit();
    var memory = session_child_store.MemoryBlobsForTesting.init(allocator);
    defer memory.deinit();
    var capability = try storeTestCapability(allocator, &memory, &probe);
    defer capability.deinit();

    const result = try runStoreCall(allocator, &rt, &capability,
        \\// @options: {"timeout_ms": 1000}
        \\store("k", 1); while (true) {}
    );
    defer result.deinit(allocator);
    try std.testing.expect(result == .failure);
    try std.testing.expect(std.mem.find(u8, result.failure, "Timeout") != null);
    try std.testing.expectEqual(@as(usize, 0), probe.appended.items.len);
}

test "a cancelled script never appends its store writes" {
    const allocator = std.testing.allocator;
    var rt = StoreTestRuntime{};
    defer rt.deinit(allocator);
    rt.worker.worker_cancel_requested.store(true, .seq_cst);
    var probe = StoreLogProbe{ .alloc = allocator };
    defer probe.deinit();
    var memory = session_child_store.MemoryBlobsForTesting.init(allocator);
    defer memory.deinit();
    var capability = try storeTestCapability(allocator, &memory, &probe);
    defer capability.deinit();

    const result = runStoreCall(allocator, &rt, &capability,
        \\store("k", 1); text("ok");
    );
    try std.testing.expectError(error.Cancelled, result);
    try std.testing.expectEqual(@as(usize, 0), probe.appended.items.len);
}

test "without a session capability store starts empty and writes drop" {
    const allocator = std.testing.allocator;
    var rt = StoreTestRuntime{};
    defer rt.deinit(allocator);

    const result = try runStoreCall(allocator, &rt, null,
        \\store("k", 7); text(String(load("k")));
    );
    defer result.deinit(allocator);
    try std.testing.expect(result == .success);
    try std.testing.expect(std.mem.find(u8, result.success, "7") != null);
}

test "the next call loads the previous call's persisted writes" {
    const allocator = std.testing.allocator;
    var rt = StoreTestRuntime{};
    defer rt.deinit(allocator);
    var probe = StoreLogProbe{ .alloc = allocator };
    defer probe.deinit();
    var memory = session_child_store.MemoryBlobsForTesting.init(allocator);
    defer memory.deinit();
    var capability = try storeTestCapability(allocator, &memory, &probe);
    defer capability.deinit();

    const first = try runStoreCall(allocator, &rt, &capability,
        \\store("k", {v: 42}); text("stored");
    );
    defer first.deinit(allocator);
    try std.testing.expect(first == .success);
    try std.testing.expectEqual(@as(usize, 1), probe.appended.items.len);
    // The session folds the appended entry into its map (the fold tests pin
    // the merge); the next call reads that map back.
    try std.testing.expectEqualStrings("{\"set\":{\"k\":{\"v\":42}},\"delete\":[]}", probe.appended.items[0]);
    probe.initial = "{\"k\":{\"v\":42}}";
    const second = try runStoreCall(allocator, &rt, &capability,
        \\text(JSON.stringify(load("k")));
    );
    defer second.deinit(allocator);
    try std.testing.expect(second == .success);
    try std.testing.expect(std.mem.find(u8, second.success, "{\"v\":42}") != null);
    try std.testing.expectEqual(@as(usize, 1), probe.appended.items.len);
}

test "a store append failure surfaces as a tool failure" {
    const allocator = std.testing.allocator;
    var rt = StoreTestRuntime{};
    defer rt.deinit(allocator);
    var probe = StoreLogProbe{ .alloc = allocator, .fail_append = true };
    defer probe.deinit();
    var memory = session_child_store.MemoryBlobsForTesting.init(allocator);
    defer memory.deinit();
    var capability = try storeTestCapability(allocator, &memory, &probe);
    defer capability.deinit();

    const result = try runStoreCall(allocator, &rt, &capability,
        \\store("k", 1); text("ok");
    );
    defer result.deinit(allocator);
    try std.testing.expect(result == .failure);
    try std.testing.expect(std.mem.find(u8, result.failure, "store") != null);
    try std.testing.expectEqual(@as(usize, 0), probe.appended.items.len);
}
