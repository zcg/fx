//! Work-item IDs (ISSUE-n, T-n, Fn) in this file are defined in design.md.
const std = @import("std");
const tool_arguments_json = @import("../../core/shared/tool_arguments_json.zig");
const builtin = @import("builtin");
const bindings = @import("bindings.zig");
const results = @import("results.zig");
const state_mod = @import("state.zig");
const shell = @import("shell.zig");
const sort_utils = @import("../../core/shared/sort_utils.zig");
const tool_runtime = @import("../../core/tooling/tool_runtime.zig");
const tool_admission = @import("../../core/tooling/tool_admission.zig");
const tool_mcp_runtime = @import("../../core/tooling/tool_mcp_runtime.zig");
const auto_classifier_context = @import("../../core/permissions/auto_classifier_context.zig");
const command_admission = @import("../../core/permissions/command_admission.zig");
const types = @import("../../core/shared/types.zig");
const builtin_tools = @import("../../builtins/tools.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const model_tool_schema = @import("../../core/tooling/model_tool_schema.zig");
const context_limits = @import("../../core/config/context_limits.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const io_mod = @import("../../core/shared/io.zig");
const windows_shell = @import("../../core/shared/windows_shell.zig");
const host_mod = @import("host.zig");

// Test-only fixture imports (plan v2 groups 5-8): the minimal runtime
// context the canonicalization-failure no-record test drives call() with.
const context_contract = @import("../../core/workspace/context_contract.zig");
const command_contract = @import("../../core/execution/command_contract.zig");
const worker_runtime_mod = @import("../../core/agent/worker_runtime.zig");
const session_runtime_mod = @import("../../core/session/session.zig");

/// Runs whitelisted tools for a codemode script through the same admission
/// pipeline a direct tool call takes. Every nested call builds its own
/// admission input from the script call's execution context, carries the
/// .codemode review origin, and on allow executes through the public tool
/// execution entry with the granted authority. There is no path from a
/// script to tool execution that skips admission.
///
/// Concurrent-safe calls (read-only built-ins and concurrent host tools, plus
/// shell and live MCP calls in full access) run on their own worker task with
/// a per-call arena and outcome; calls that may prompt or mutate run inline on
/// the host thread. `canRunConcurrently` decides, and `callDetails` keeps
/// every shared record through `CodemodeHostState`'s mutex.
/// The backend a CodemodeHostState hands to Host.setToolBackend. Production
/// uses the per-call outcome door so concurrent tasks never share a detail
/// buffer; `call` stays as the legacy compatibility wrapper.
pub fn backend(state: *state_mod.CodemodeHostState) bindings.Backend {
    return .{
        .ctx = state,
        .call = call,
        .argument_error = argumentError,
        .call_outcome = callOutcome,
        .can_run_concurrently = canRunConcurrently,
        .cancel_pending = cancelPending,
        .begin_eval = beginEval,
    };
}

/// The detail of the rejection the last call returned, if that rejection
/// named one. Used only by the legacy sync backend wrapper; concurrent calls
/// carry their detail inside CallOutcome.
fn argumentError(raw_ctx: ?*anyopaque) ?[]const u8 {
    const state: *state_mod.CodemodeHostState = @ptrCast(@alignCast(raw_ctx orelse return null));
    return state.argumentErrorText();
}

fn cancelPending(raw_ctx: ?*anyopaque) void {
    const state: *state_mod.CodemodeHostState = @ptrCast(@alignCast(raw_ctx orelse return));
    state.eval_cancel.store(true, .release);
}

fn beginEval(raw_ctx: ?*anyopaque) void {
    const state: *state_mod.CodemodeHostState = @ptrCast(@alignCast(raw_ctx orelse return));
    state.eval_cancel.store(false, .release);
}

/// Wall-clock milliseconds since the script's ambient budget started, for the
/// transcript progress row.
fn elapsedMs(state: *const state_mod.CodemodeHostState) i64 {
    const started = state.ambient_started_ms orelse return 0;
    return @max(io_mod.milliTimestamp() - started, 0);
}

/// Pushes the current nested-call snapshot as one progress event. `text`
/// stays on the owning row's status line until the terminal result lands.
fn pushSnapshot(state: *const state_mod.CodemodeHostState, text: []const u8) void {
    const publisher = state.runtime.nested_tool_lifecycle orelse return;
    const lifecycle_id = state.runtime.output_chunk_lifecycle_id orelse return;
    const io = io_mod.getIo();
    const mutable = @constCast(state);
    mutable.publish_mutex.lockUncancelable(io);
    defer mutable.publish_mutex.unlock(io);
    var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.Io.Writer.Allocating = .init(arena);
    mutable.writeSnapshotJson(&out.writer, elapsedMs(state)) catch return;

    publisher.push(.{ .progress = .{
        .id = lifecycle_id,
        .text = text,
        .detail = .{ .kind = .codemode, .json = out.written() },
    } }) catch |err| debug_trace.logf(
        "codemode.bridge",
        "nested progress not shown err={s}",
        .{@errorName(err)},
    );
}

fn publishNestedProgress(
    state: *const state_mod.CodemodeHostState,
    name: []const u8,
    args_summary: []const u8,
    outcome: state_mod.NestedCallOutcome,
    duration_ms: u64,
    error_text: ?[]const u8,
) void {
    _ = error_text;
    var text_buf: [256]u8 = undefined;
    const verb = switch (outcome) {
        .running => "Running",
        .ok => "Ran",
        .denied => "Denied",
        .failed => "Failed",
        .cancelled => "Cancelled",
    };
    const text = if (outcome == .running)
        std.mem.print(&text_buf, "{s} {s} {f}", .{ verb, name, text_utils.terminalSafe(args_summary) }) catch name
    else
        std.mem.print(&text_buf, "{s} {s} ({d}ms)", .{ verb, name, duration_ms }) catch name;
    pushSnapshot(state, text);
}

/// Publishes the empty snapshot as soon as the script starts, so the card
/// exists and carries a start time before any nested call reports.
pub fn publishStartedProgress(state: *const state_mod.CodemodeHostState) void {
    pushSnapshot(state, "Running script");
}

/// Publishes the final snapshot (with the script's elapsed time) before the
/// tool returns its result, so the settled card can show Took.
pub fn publishFinishedProgress(state: *const state_mod.CodemodeHostState) void {
    pushSnapshot(state, "Codemode script finished");
}

/// Clears the progress channels a nested call cannot name. The outer
/// Codemode lifecycle owns the only row this work is shown in, so these
/// callbacks would carry the nested call id into a reducer that never
/// admitted it.
fn silenceNestedLifecycleProgress(check: *tool_runtime.Context) void {
    check.tool_progress_ctx = null;
    check.on_tool_progress = null;
    check.web_search_progress_ctx = null;
    check.on_web_search_progress = null;
    check.web_fetch_progress_ctx = null;
    check.on_web_fetch_progress = null;
    check.mcp_progress_ctx = null;
    check.on_mcp_progress = null;
}

/// Caps a nested shell run at the script's remaining wall clock, sampled
/// when the nested call starts (before admission, so a permission wait does
/// not eat the command's budget). The registered shell path turns the pair
/// into min(requested, remaining); a stalled command is killed at that cap
/// instead of outliving the script deadline. No recorded budget (tests,
/// direct runs) keeps the previous never-times-out nesting behavior.
fn ambientRemainingMs(state: *const state_mod.CodemodeHostState) ?usize {
    const budget = state.ambient_budget_ms orelse return null;
    const now_ms = io_mod.milliTimestamp();
    const started = state.ambient_started_ms orelse now_ms;
    const elapsed: usize = if (now_ms <= started)
        0
    else
        std.math.cast(usize, now_ms - started) orelse std.math.maxInt(usize);
    return budget -| elapsed;
}

fn applyAmbientBudget(check: *tool_runtime.Context, state: *const state_mod.CodemodeHostState) void {
    const remaining = ambientRemainingMs(state) orelse return;
    check.command_timeout_ms = remaining;
    check.command_timeout_started_ms = state.ambient_started_ms;
}

/// The explicit timeout_ms in a canonical shell call, or null when the call
/// left it to the script's remaining budget. A clamped timeout means the
/// command's death at the timeout belongs to the script's own budget.
fn shellRequestedTimeoutMs(arena: std.mem.Allocator, args_json: []const u8) ?u64 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch return null;
    if (parsed != .object) return null;
    const value = parsed.object.get("timeout_ms") orelse return null;
    return switch (value) {
        .integer => |integer| if (integer > 0) @intCast(integer) else null,
        else => null,
    };
}

fn callDetails(
    raw_ctx: ?*anyopaque,
    allocator: std.mem.Allocator,
    tool: bindings.Tool,
    args_json: []const u8,
    detail_out: *state_mod.NestedArgumentError,
    budget_expired_out: ?*bool,
) anyerror![]u8 {
    const state: *state_mod.CodemodeHostState = @ptrCast(@alignCast(raw_ctx orelse return error.CodemodeBridgeClosed));
    const ctx = state.runtime;

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // File mutations require a result owner distinct from the call owner:
    // the prepared mutation keeps the call arena alive across execution, so
    // one arena for both would trip the contract's ownership check.
    var result_arena_state = std.heap.ArenaAllocator.init(allocator);
    defer result_arena_state.deinit();

    const sequence = state.nextCallSequence();
    // The duration starts before canonicalization and admission so every
    // exit records the same elapsed time, including any human permission
    // wait (plan v2 section 2).
    const started_ms = io_mod.milliTimestamp();
    var id_buf: [64]u8 = undefined;
    const nested_id = try std.mem.print(&id_buf, "codemode-nested-{d}", .{sequence});

    // The script-facing name `run_command` is the shell tool's
    // captured-command compatibility name; the registered tool the model
    // calls directly is `shell` with action "run". Canonicalizing here makes
    // both paths build the same admission payload and execute the same tool.
    // Without it the nested call reaches admission and dispatch under a name
    // no registered tool carries.
    // A run_script call writes fx-owned temp files (the python script
    // body, the CTX_FILE copy) before admission, so the reviewed command
    // references existing files. The per-call directory dies with the
    // call: deletion runs on every return path below and nothing
    // survives the eval.
    var script_temp_dir: ?[]const u8 = null;
    defer if (script_temp_dir) |dir_path| {
        std.Io.Dir.cwd().deleteTree(io_mod.getIo(), dir_path) catch {};
    };
    // The rejection detail describes exactly this call: a stale detail
    // from an earlier one must never annotate a later failure.
    detail_out.clear();
    const canonical = try canonicalNestedCall(arena, tool, args_json, .{
        .workspace_root = ctx.workspace_root,
        .interpreter = try resolveInterpreter(arena, ctx.codemode_python),
        .shell = try detectCommandShell(arena),
    }, &script_temp_dir, detail_out);
    const dispatch_name = if (tool.mcp_dynamic) (tool.mcp_alias orelse canonical.name) else canonical.name;
    var nested_call: types.ToolCall = .{
        .id = nested_id,
        .name = dispatch_name,
        .arguments_json = canonical.arguments_json,
    };
    var mcp_selected: ?tool_mcp_runtime.SelectedTool = null;
    if (tool.mcp_dynamic) {
        // The script face listed this MCP tool from the live catalog; resolve
        // its current schema and binding for admission and execution. A tool
        // that vanished since the script started rejects with a clear detail.
        mcp_selected = tool_runtime.resolveUnselectedMcpTool(ctx, arena, dispatch_name) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        if (mcp_selected == null) {
            var detail_buf: [192]u8 = undefined;
            const text = std.mem.print(
                &detail_buf,
                "MCP tool {s} is not available",
                .{dispatch_name},
            ) catch "MCP tool is not available";
            detail_out.set(text);
            return error.ToolFailed;
        }
        if (ctx.mcp_tool_name) |name_fn| if (ctx.mcp_ctx) |mcp_ctx| {
            nested_call.mcp_tool = name_fn(mcp_ctx, arena, dispatch_name) catch null;
        };
    }

    // The record opens as `running` before admission, so a surface reading
    // the records during a permission wait sees the call the script is
    // blocked on instead of a gap. Canonicalization failures return above,
    // so a call that never runs is never recorded.
    const args_summary = nestedArgsSummary(arena, tool.name, canonical.arguments_json);
    const nested_slot = state.startNestedCall(
        arena,
        tool.name,
        args_summary,
    );
    if (nested_slot != null) publishNestedProgress(state, tool.name, args_summary, .running, 0, null);
    errdefer {
        // A nested exit already closed by admission or execution keeps its
        // real outcome. Only a call a prompt cancellation or an allocation
        // failure left open is closed as cancelled here.
        if (state.nestedCallRunning(nested_slot)) {
            const failed_duration = nestedDurationMs(started_ms, io_mod.milliTimestamp());
            state.finishNestedCall(arena, nested_slot, .cancelled, failed_duration, "cancelled", "");
            publishNestedProgress(state, tool.name, args_summary, .cancelled, failed_duration, "cancelled");
        }
    }

    const ambient_remaining_at_start = ambientRemainingMs(state);
    var check = ctx;
    // A nested call has no lifecycle row of its own. A progress callback it
    // inherits from the outer tool would publish under the nested call id,
    // which the transcript has never seen, so the UI would reject it. The
    // codemode bridge publishes this call's state through `state` instead.
    silenceNestedLifecycleProgress(&check);
    // Cap every nested shell run at the script's remaining wall clock: a
    // stalled command is killed at the budget instead of waiting out its own
    // longer timeout. The shell timeout is min(requested, remaining); a death
    // at that limit belongs to the script budget unless the caller asked for
    // an even shorter timeout.
    const ambient_clamped = if (isShellBackedFaceName(tool.name)) blk: {
        const remaining = ambient_remaining_at_start orelse break :blk false;
        const requested = shellRequestedTimeoutMs(arena, canonical.arguments_json);
        break :blk if (requested) |value| value >= remaining else true;
    } else false;
    applyAmbientBudget(&check, state);
    // Nested calls resolve against the full built-in registry plus any
    // non-built-in host tools on the profile registry, never the
    // profile-narrowed built-in set: a codemode-only profile advertises
    // codemode to the model, while the script face stays available to the
    // script. Each nested call still passes the admission pipeline below, so
    // narrowing the model's surface never bypasses a review.
    check.tool_registry = try dispatchRegistry(arena, ctx.tool_registry);
    // In-script capture shares the shell result budget so one script cannot
    // hold more command output than one direct run_command call reports.
    check.max_command_output_bytes = shell.default_script_shell_budget_bytes;
    // An eval stop (exit, timeout, cancel) must reach in-flight tools. The
    // host sets this atomic through cancel_pending before joining tasks.
    check.cancel_flag = &state.eval_cancel;
    if (mcp_selected) |resolved| {
        // Admit the live MCP tool as though the model had selected it: its
        // name joins the advertised list for this call and its review schema
        // and binding ride on the dispatch context.
        const names = try arena.alloc([]const u8, check.advertised_dynamic_tool_names.len + 1);
        @memcpy(names[0..check.advertised_dynamic_tool_names.len], check.advertised_dynamic_tool_names);
        names[names.len - 1] = dispatch_name;
        check.advertised_dynamic_tool_names = names;
        check.mcp_review_schema_json = try bridgeReviewSchema(arena, resolved);
        check.expected_mcp_binding = resolved.mcp_binding;
    }
    if (state.stopRequested()) return error.Cancelled;
    check.permission_review_turn = .{
        .observer = ctx.observer,
        .model = ctx.model,
        .pending_assistant = .{
            .role = .assistant,
            .tool_calls = try arena.dupe(types.ToolCall, &.{nested_call}),
        },
        .target_call_id = nested_id,
        .origin = .codemode,
        .trusted_root_context = auto_classifier_context.rootUserRequestContext(ctx.root_user_intent_context) orelse "",
        .current_turn_untrusted_messages = ctx.current_turn_messages,
    };

    const outcome = try tool_admission.requestPermissionOutcome(
        check.admissionInput(),
        arena,
        nested_call,
        check.permission_mode,
        check.session_grants,
    );
    if (outcome.decision.isDenied() or outcome.tool_failure != null) {
        const reason = try deniedReason(arena, tool.name, outcome);
        const denied_outcome: state_mod.NestedCallOutcome = if (outcome.tool_failure != null) .failed else .denied;
        const denied_duration = nestedDurationMs(started_ms, io_mod.milliTimestamp());
        state.finishNestedCall(
            arena,
            nested_slot,
            denied_outcome,
            denied_duration,
            reason,
            reason,
        );
        publishNestedProgress(state, tool.name, args_summary, denied_outcome, denied_duration, reason);
        detail_out.set(reason);
        return error.ToolDenied;
    }

    const result = tool_runtime.executeToolCallAuthorized(check, .{
        .call_allocator = arena,
        .result_allocator = result_arena_state.allocator(),
        .call = nested_call,
        .authority = outcome.execution_authority orelse .ordinary,
        .current_turn_messages = ctx.current_turn_messages,
        .session_grants = ctx.session_grants,
        .advertised_dynamic_tool_names = check.advertised_dynamic_tool_names,
        .expected_mcp_binding = check.expected_mcp_binding,
        .agent_settings = ctx.agent_settings,
        .classification_complete = true,
    }) catch |err| {
        const failure_outcome = mapNestedOutcome(null, err);
        const failure_duration = nestedDurationMs(started_ms, io_mod.milliTimestamp());
        state.finishNestedCall(
            arena,
            nested_slot,
            failure_outcome,
            failure_duration,
            @errorName(err),
            null,
        );
        publishNestedProgress(state, tool.name, args_summary, failure_outcome, failure_duration, @errorName(err));
        return err;
    };
    // Ownership (ISSUE-29 item 2): result.command_replay_capture is always
    // null on this path. Its only producer, toolRunCommand, runs behind the
    // run_command backend, which no builtin registry tool invokes; the
    // production shell path's capture belongs to the managed execution
    // runtime, which retains and releases it itself. Should a nested path
    // ever hand a capture to this result, the bridge must abort it here:
    // the script receives text only and nothing else consumes the field.
    // The bridge consumes the output itself and never hands the delivery
    // reservation to a later interact. Commit it so a terminal entry
    // tombstones and frees its execution slot. Without this every nested
    // call leaks one live entry until ExecutionCapacityExceeded.
    if (result.result_commit) |commit| {
        commit.commit() catch |err|
            debug_trace.logf("codemode.bridge", "nested result commit failed: {s}", .{@errorName(err)});
    }

    // Wait-for-completion, then discard: a cancel that arrived during the
    // nested call must not hand the script a usable value.
    if (state.stopRequested()) {
        const cancel_duration = nestedDurationMs(started_ms, io_mod.milliTimestamp());
        state.finishNestedCall(
            arena,
            nested_slot,
            .cancelled,
            cancel_duration,
            null,
            null,
        );
        publishNestedProgress(state, tool.name, args_summary, .cancelled, cancel_duration, null);
        return error.Cancelled;
    }

    // F2: a normal return can carry status .failure (missing file, non-zero
    // exit) or observe cancellation; record the real outcome, not .ok.
    const nested_outcome = mapNestedOutcome(result, null);
    if (ambient_clamped and shellResultTimedOut(arena.allocator(), result)) {
        if (budget_expired_out) |expired| expired.* = true;
    }
    const nested_duration = nestedDurationMs(started_ms, io_mod.milliTimestamp());
    const nested_error: ?[]const u8 = if (nested_outcome == .failed) result.status_detail else null;
    state.finishNestedCall(
        arena,
        nested_slot,
        nested_outcome,
        nested_duration,
        nested_error,
        result.model_output,
    );
    publishNestedProgress(state, tool.name, args_summary, nested_outcome, nested_duration, nested_error);
    if (isShellBackedFaceName(tool.name) and
        (result.command_result_json != null or nested_outcome != .failed))
    {
        // A shell command resolves with its structured result, including a
        // non-zero exit code; only a shell failure without a command result
        // rejects like any other failed tool.
        return shellResult(allocator, arena, result);
    }
    if (nested_outcome == .failed) {
        // The model needs the tool's actionable message; status_detail is
        // often only a short code while model_output carries the full error.
        const failure_text = nestedFailureText(result);
        detail_out.set(if (failure_text.len > 0) failure_text else "tool failed");
        return error.ToolFailed;
    }
    return allocator.dupe(u8, result.model_output);
}

fn shellResultTimedOut(alloc: std.mem.Allocator, result: tool_runtime.ToolExecutionResult) bool {
    // The structured command result is fx's own JSON, so its `timed_out`
    // boolean is the trustworthy signal. `model_output` is the command's
    // stdout/stderr and may quote the word "TimeoutExpired" without having
    // timed out, so it must never decide this.
    if (result.command_result_json) |json| {
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, alloc, json, .{}) catch return false;
        if (parsed == .object) {
            if (parsed.object.get("timed_out")) |value| {
                if (value == .bool) return value.bool;
            }
        }
    }
    return false;
}

/// Per-call outcome door used by the Host: the outcome carries its own
/// detail copied into the caller's allocator, so concurrent tasks never race
/// on a shared error buffer.
fn callOutcome(
    raw_ctx: ?*anyopaque,
    allocator: std.mem.Allocator,
    tool: bindings.Tool,
    args_json: []const u8,
) anyerror!bindings.CallOutcome {
    var detail: state_mod.NestedArgumentError = .{};
    var budget_expired = false;
    const result = callDetails(raw_ctx, allocator, tool, args_json, &detail, &budget_expired) catch |err| {
        if (detail.text.len > 0) {
            const copied = try allocator.dupe(u8, detail.text);
            return .{ .ok = false, .err = err, .detail = copied, .budget_expired = budget_expired };
        }
        return .{ .ok = false, .err = err, .budget_expired = budget_expired };
    };
    return .{ .ok = true, .value = result, .budget_expired = budget_expired };
}

/// Legacy synchronous entry kept for direct bridge tests and the `argument_error`
/// callback shape. Production reaches the bridge through `callOutcome`.
fn call(
    raw_ctx: ?*anyopaque,
    allocator: std.mem.Allocator,
    tool: bindings.Tool,
    args_json: []const u8,
) anyerror![]u8 {
    const state: *state_mod.CodemodeHostState = @ptrCast(@alignCast(raw_ctx orelse return error.CodemodeBridgeClosed));
    var detail: state_mod.NestedArgumentError = .{};
    const result = callDetails(raw_ctx, allocator, tool, args_json, &detail, null) catch |err| {
        if (detail.text.len > 0) state.setArgumentError(detail.text);
        return err;
    };
    return result;
}

/// Whether one script-facing tool may run on a worker task beside other
/// in-flight calls. Read-only built-ins and concurrent host tools always can;
/// the shell and live MCP tools can when full access removes any chance of
/// concurrent permission prompts; everything else runs inline (serialized).
fn canRunConcurrently(raw_ctx: ?*anyopaque, tool: bindings.Tool) bool {
    const state: *state_mod.CodemodeHostState = @ptrCast(@alignCast(raw_ctx orelse return false));
    const ctx = state.runtime;
    if (tool.mcp_dynamic or isShellBackedFaceName(tool.name)) return ctx.permission_mode == .yolo;
    const registered = builtin_tools.registry.lookup(registeredName(tool.name)) orelse
        ctx.tool_registry.lookup(tool.name) orelse return false;
    if (registered.executor_kind == .host and registered.host_concurrent) return true;
    return switch (registered.executor_kind) {
        .glob_files => registered.activity_kind == .list,
        .read_file,
        .read_tool_result,
        .grep_files,
        .web_fetch,
        .web_search,
        => registered.activity_kind == .read,
        else => false,
    };
}

/// The dispatch registry for nested calls: every built-in tool, plus any
/// non-built-in tools (host tools) from the profile's effective registry.
fn dispatchRegistry(arena: std.mem.Allocator, profile: tool_dispatch.Registry) !tool_dispatch.Registry {
    var extras: usize = 0;
    for (profile.tools) |tool| {
        if (builtin_tools.registry.lookup(tool.name) == null) extras += 1;
    }
    if (extras == 0) return builtin_tools.registry;
    const tools = try arena.alloc(tool_dispatch.Tool, builtin_tools.registry.tools.len + extras);
    @memcpy(tools[0..builtin_tools.registry.tools.len], builtin_tools.registry.tools);
    var index = builtin_tools.registry.tools.len;
    for (profile.tools) |tool| {
        if (builtin_tools.registry.lookup(tool.name) != null) continue;
        tools[index] = tool;
        index += 1;
    }
    return .{ .tools = tools };
}

/// The review schema an MCP tool carries for automatic permission review:
/// its name, description, and input schema as a dynamic function schema.
fn bridgeReviewSchema(arena: std.mem.Allocator, resolved: tool_mcp_runtime.SelectedTool) ![]const u8 {
    const schema = try std.json.parseFromSliceLeaky(std.json.Value, arena, resolved.schema_json, .{});
    if (schema != .object) return error.InvalidToolSchema;
    const description = schema.object.get("description") orelse return error.InvalidToolSchema;
    const input_schema = schema.object.get("inputSchema") orelse return error.InvalidToolSchema;
    if (description != .string or input_schema != .object) return error.InvalidToolSchema;
    var input: std.Io.Writer.Allocating = .init(arena);
    try text_utils.writeJsonCompact(input_schema, &input.writer);
    return model_tool_schema.dynamicFunctionSchemaJsonAlloc(arena, resolved.name, description.string, input.written());
}

/// Picks the model-visible failure text for a nested tool failure, preferring
/// the tool's full output over a short status code when both are present.
fn nestedFailureText(result: tool_runtime.ToolExecutionResult) []const u8 {
    if (result.model_output.len > 0) return result.model_output;
    return result.status_detail orelse "";
}

/// The one-line fragment a nested call's record shows for its arguments:
/// the command a run_command face runs, the path a file face opens, and a
/// compact argument preview for every other face. The record flattens the
/// text, makes it terminal-safe, and shortens it, so this only picks the
/// most useful part of the call's JSON.
fn nestedArgsSummary(arena: std.mem.Allocator, script_name: []const u8, arguments_json: []const u8) []const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, tool_arguments_json.parse_options) catch return arguments_json;
    if (parsed != .object) return arguments_json;
    const field: ?[]const u8 = if (std.mem.eql(u8, script_name, "run_command"))
        "command"
    else if (std.mem.eql(u8, script_name, "read_file") or
        std.mem.eql(u8, script_name, "write_file") or
        std.mem.eql(u8, script_name, "edit_file"))
        "path"
    else
        null;
    const name = field orelse return arguments_json;
    const value = parsed.object.get(name) orelse return arguments_json;
    if (value != .string) return arguments_json;
    return value.string;
}

const CanonicalCall = struct {
    name: []const u8,
    arguments_json: []const u8,
};

/// Writes the model-visible field detail for one argument rejection into
/// the caller's buffer (when it wants one) and hands back the unchanged
/// error.InvalidToolArguments. Feedback only: the error, the admission
/// decision, and everything that runs afterwards stay exactly as they
/// were.
fn rejectArgument(
    arena: std.mem.Allocator,
    error_out: ?*state_mod.NestedArgumentError,
    comptime fmt: []const u8,
    args: anytype,
) error{InvalidToolArguments} {
    if (error_out) |buffer| {
        if (arena.print(fmt, args)) |text| {
            buffer.set(text);
        } else |_| {}
    }
    return error.InvalidToolArguments;
}

/// Rejection for one absent required field: names the field wanted and
/// lists the fields the script actually sent, so a cmd-instead-of-command
/// mistake is self-explaining (ISSUE-24).
fn rejectMissingField(
    arena: std.mem.Allocator,
    error_out: ?*state_mod.NestedArgumentError,
    comptime tool_name: []const u8,
    comptime field: []const u8,
    object: std.json.ObjectMap,
) error{InvalidToolArguments} {
    if (object.count() == 0) {
        return rejectArgument(arena, error_out, tool_name ++ " requires field \"" ++ field ++ "\"; received no fields", .{});
    }
    return rejectArgument(
        arena,
        error_out,
        tool_name ++ " requires field \"" ++ field ++ "\"; received fields: {s}",
        .{fieldList(arena, object) catch ""},
    );
}

/// The object's field names, sorted so the message never depends on map
/// iteration order.
fn fieldList(arena: std.mem.Allocator, object: std.json.ObjectMap) ![]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var it = object.iterator();
    while (it.next()) |entry| try names.append(arena, entry.key_ptr.*);
    sort_utils.sort([]const u8, names.items, {}, lessName);
    return std.mem.join(arena, ", ", names.items);
}

fn lessName(_: void, lhs: []const u8, rhs: []const u8) bool {
    return std.mem.order(u8, lhs, rhs) == .lt;
}

/// Maps the script-facing "run_command" and "run_script" names onto the
/// registered "shell" tool's "action: run" form. run_script normalization
/// lives in canonicalRunScript below; run_command and every other face name
/// keep the behavior they had before T-20.
fn canonicalNestedCall(
    arena: std.mem.Allocator,
    tool: bindings.Tool,
    args_json: []const u8,
    env: RunScriptEnv,
    temp_dir_out: ?*?[]const u8,
    /// Where a rejection writes the model-visible field detail, described
    /// on state_mod.NestedArgumentError. Null keeps the bare error.
    error_out: ?*state_mod.NestedArgumentError,
) !CanonicalCall {
    if (std.mem.eql(u8, tool.name, "run_command")) {
        if (bareStringArgument(arena, args_json)) |command| {
            // Wrap the string onto the command field, then take the same
            // run-form path an object call takes so the action is added
            // and admission sees the identical payload.
            const wrapped = try wrapPrimaryParameter(arena, "run_command", "command", command);
            return canonicalRunCommand(arena, wrapped.arguments_json, error_out);
        }
        return canonicalRunCommand(arena, args_json, error_out);
    }
    if (std.mem.eql(u8, tool.name, "run_script")) {
        return canonicalRunScript(arena, args_json, env, temp_dir_out, error_out);
    }
    // ISSUE-32: a bare string argument coerces onto the tool's single
    // required string parameter, named by that tool's own schema, so the
    // model's "one value" call shape executes instead of failing. A tool
    // whose schema requires anything else (no or several required fields,
    // a non-string primary) is not coercible and passes through untouched
    // for its own field-level rejection.
    if (bareStringArgument(arena, args_json)) |value| {
        if (primaryStringParameter(tool.name)) |field| {
            return wrapPrimaryParameter(arena, tool.name, field, value);
        }
    }
    return .{ .name = tool.name, .arguments_json = args_json };
}

/// The single required string parameter of one script-facing tool, read
/// from that tool's model schema, not from a second hardcoded mapping. A tool whose schema requires anything but exactly
/// one string field has no primary parameter and returns null.
fn primaryStringParameter(script_name: []const u8) ?[]const u8 {
    const registered = builtin_tools.registry.lookup(registeredName(script_name)) orelse return null;
    const schema = registered.model_schema.input_schema;
    var found: ?[]const u8 = null;
    var required_count: usize = 0;
    for (0..schema.propertyCount()) |index| {
        const name = schema.propertyName(index);
        if (!schema.isRequired(name)) continue;
        required_count += 1;
        if (schema.propertyType(index) != .string) return null;
        found = name;
    }
    return if (required_count == 1) found else null;
}

/// The bare string argument a coercion applies to. The sandbox hands a
/// script string through raw (host.zig quotes only objects), so both a
/// JSON-quoted string and text that is not valid JSON count; any other
/// JSON value keeps the existing behavior.
fn bareStringArgument(arena: std.mem.Allocator, args_json: []const u8) ?[]const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch return args_json;
    if (parsed != .string) return null;
    return parsed.string;
}

/// Builds the one-field object {"field": value} for a coerced argument.
fn wrapPrimaryParameter(arena: std.mem.Allocator, name: []const u8, field: []const u8, value: []const u8) !CanonicalCall {
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll("{");
    try std.json.Stringify.value(field, .{}, &out.writer);
    try out.writer.writeAll(":");
    try std.json.Stringify.value(value, .{}, &out.writer);
    try out.writer.writeByte('}');
    return .{ .name = name, .arguments_json = try out.toOwnedSlice() };
}

/// The shell family a run_script command line is written for. A POSIX
/// `CTX_FILE=... cmd` prefix fails in cmd and PowerShell, and their own
/// assignment forms are wrong in a POSIX shell, so the bridge writes the
/// prefix and the quoting per family.
pub const CommandShell = enum { posix, cmd, powershell };

/// Inputs canonicalNestedCall needs only for run_script: the workspace
/// root the `file` argument resolves against, the base directory for the
/// fx-written temp files, and the shell family the command line targets.
/// Tests inject temp_base and keep the POSIX shell; production leaves
/// temp_base empty and detects the shell it will run under.
pub const RunScriptEnv = struct {
    workspace_root: []const u8 = "",
    temp_base: []const u8 = "",
    shell: CommandShell = .posix,
    /// The python interpreter command, from the profile setting
    /// codemode_python. One program path (spaces allowed) or
    /// several words such as `py -3`; each word is quoted for the shell
    /// command line, so a path with spaces keeps the argv shape. Production
    /// resolves the platform default through resolveInterpreter.
    interpreter: []const u8 = "python3",
};

/// The v1 language enum. The interpreter token below is the only source of
/// that argv token: model text never names it, and a language outside this
/// enum is rejected before anything executes.
const RunScriptLanguage = enum { shell, python };

fn parseRunScriptLanguage(value: []const u8) ?RunScriptLanguage {
    if (std.mem.eql(u8, value, "shell")) return .shell;
    if (std.mem.eql(u8, value, "python")) return .python;
    return null;
}

/// Cap for the CTX_FILE source read. The copy never enters the model
/// context, but the bridge still bounds its own memory: 1MiB matches the
/// script shell budget in shell.zig.
pub const run_script_max_ctx_file_bytes: usize = 1024 * 1024;

/// The whole inline `-c` command must fit the shell that runs it. cmd.exe
/// stops at 8191 bytes, so Windows keeps a conservative 6000; POSIX shells
/// allow far more. A python body over the cap is rejected rather than handed
/// to the reviewer as an opaque file path.
const max_inline_python_command_bytes: usize = if (builtin.target.os.tag == .windows) 6000 else 32 * 1024;

const run_script_temp_prefix = "fx-run-script-";

/// Quotes one fx-generated path for the shell command line. Fx-controlled
/// bytes stay bare; anything else is single-quoted with the standard
/// escape, so an odd TMPDIR value cannot break the argv shape.
fn quoteShellPath(alloc: std.mem.Allocator, path: []const u8) ![]const u8 {
    const safe = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_./-";
    for (path) |byte| {
        if (std.mem.findScalar(u8, safe, byte) == null) {
            var out: std.Io.Writer.Allocating = .init(alloc);
            try out.writer.writeByte('\'');
            for (path) |c| {
                if (c == '\'') {
                    try out.writer.writeAll("'\\''");
                } else {
                    try out.writer.writeByte(c);
                }
            }
            try out.writer.writeByte('\'');
            return out.toOwnedSlice();
        }
    }
    return alloc.dupe(u8, path);
}

/// Creates the per-call temp directory that holds the fx-written script
/// file and the CTX_FILE copy. The caller owns cleanup: call() records the
/// path through temp_dir_out and deleteTree's it on every return path.
fn makeRunScriptTempDir(arena: std.mem.Allocator, temp_base: []const u8) ![]const u8 {
    var suffix: [8]u8 = undefined;
    io_mod.getIo().random(&suffix);
    const hex = std.fmt.bytesToHex(suffix, .lower);
    const base = if (temp_base.len > 0) temp_base else try io_mod.tempDir(arena);
    const dir_path = try std.Io.Dir.path.join(arena, &.{ base, try arena.print("{s}{s}", .{ run_script_temp_prefix, &hex }) });
    std.Io.Dir.cwd().createDir(io_mod.getIo(), dir_path, io_mod.permissionsForMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => return error.RunScriptTempUnavailable,
        else => return err,
    };
    return dir_path;
}

/// Writes one fx-owned file into the per-call temp directory. The host
/// writes files directly; no process is started here.
fn writeRunScriptFile(
    arena: std.mem.Allocator,
    dir_path: []const u8,
    name: []const u8,
    content: []const u8,
) !void {
    const path = try std.Io.Dir.path.join(arena, &.{ dir_path, name });
    var file = try std.Io.Dir.cwd().createFile(io_mod.getIo(), path, .{ .truncate = true });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), content);
}

/// Whether `candidate` is `root` or sits below it. Windows compares case
/// insensitively and accepts either separator, because a real path there can
/// come back with a different case or a forward-slash spelling than the root
/// realpath returned.
fn pathInside(root_in: []const u8, candidate: []const u8) bool {
    const root = std.mem.trimEnd(u8, root_in, "/\\");
    if (candidate.len < root.len) return false;
    const fold = comptime builtin.target.os.tag == .windows;
    for (root, candidate[0..root.len]) |a, b| {
        const left = if (fold) std.ascii.toLower(a) else a;
        const right = if (fold) std.ascii.toLower(b) else b;
        if (left != right) return false;
    }
    if (candidate.len == root.len) return true;
    const next = candidate[root.len];
    return next == '/' or next == '\\';
}

/// Resolves the run_script `file` argument against the workspace root and
/// refuses anything that resolves outside it, so a script cannot be pointed
/// at an arbitrary host path through a traversal escape. The script reads
/// the fx-written copy through CTX_FILE, never the model context.
fn resolveRunScriptFile(
    arena: std.mem.Allocator,
    env: RunScriptEnv,
    file_param: []const u8,
    error_out: ?*state_mod.NestedArgumentError,
) ![]const u8 {
    if (env.workspace_root.len == 0) {
        return rejectArgument(arena, error_out, "run_script field \"file\" has no workspace to resolve against", .{});
    }
    const root_real = io_mod.realpathAlloc(arena, env.workspace_root) catch
        return rejectArgument(arena, error_out, "run_script field \"file\" has no readable workspace root", .{});
    const candidate = std.Io.Dir.path.resolveAlloc(arena, &.{ root_real, file_param }) catch
        return rejectArgument(arena, error_out, "run_script field \"file\" does not name a readable workspace file", .{});
    // The containment check comes before readability: an outside path is
    // refused as an escape even when it does not exist, and never reveals
    // whether a host path exists.
    if (!pathInside(root_real, candidate)) {
        return rejectArgument(arena, error_out, "run_script field \"file\" must stay inside the workspace", .{});
    }
    const real = io_mod.realpathAlloc(arena, candidate) catch
        return rejectArgument(arena, error_out, "run_script field \"file\" does not name a readable workspace file", .{});
    if (!pathInside(root_real, real)) return rejectArgument(arena, error_out, "run_script field \"file\" must stay inside the workspace", .{});
    return real;
}

/// Reads the resolved workspace file, bounded by run_script_max_ctx_file_bytes.
fn readRunScriptFile(
    arena: std.mem.Allocator,
    real_path: []const u8,
    error_out: ?*state_mod.NestedArgumentError,
) ![]const u8 {
    var file = std.Io.Dir.cwd().openFile(io_mod.getIo(), real_path, .{}) catch
        return rejectArgument(arena, error_out, "run_script field \"file\" does not name a readable workspace file", .{});
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(arena, &file, run_script_max_ctx_file_bytes) catch |err| switch (err) {
        error.StreamTooLong => rejectArgument(
            arena,
            error_out,
            "run_script field \"file\" is larger than the {d}-byte CTX_FILE limit",
            .{run_script_max_ctx_file_bytes},
        ),
        else => err,
    };
}

/// Clamps a run_script timeout_ms into the host options range
/// (host.min_options_timeout_ms .. host.max_options_timeout_ms). A nested
/// run is additionally capped by the script's own ambient budget.
fn clampRunScriptTimeout(requested: i64) u64 {
    const min: i64 = @intCast(host_mod.min_options_timeout_ms);
    const max: i64 = @intCast(host_mod.max_options_timeout_ms);
    return @intCast(std.math.clamp(requested, min, max));
}

/// The shell family the command will run under. POSIX hosts, and Windows
/// hosts whose preferred shell is Git Bash, write the POSIX form; cmd.exe and
/// PowerShell each need their own assignment form and quoting.
fn detectCommandShell(alloc: std.mem.Allocator) !CommandShell {
    if (comptime builtin.target.os.tag == .windows) {
        const detected = (try windows_shell.detectPreferred(alloc, null)) orelse return .powershell;
        defer alloc.free(detected.path);
        return switch (detected.kind) {
            .git_bash => .posix,
            .cmd => .cmd,
            .pwsh => .powershell,
        };
    }
    return .posix;
}

/// Quotes one path for the shell family: a POSIX shell keeps the single-quote
/// form, cmd.exe doubles quotes inside double quotes, and PowerShell doubles
/// single quotes inside single quotes.
fn quoteForShell(alloc: std.mem.Allocator, family: CommandShell, path: []const u8) ![]const u8 {
    return switch (family) {
        .posix => quoteShellPath(alloc, path),
        .cmd => quoteCmdPath(alloc, path),
        .powershell => quotePowerShellPath(alloc, path),
    };
}

fn quoteCmdPath(alloc: std.mem.Allocator, path: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    try out.writer.writeByte('"');
    for (path) |c| {
        if (c == '"') try out.writer.writeByte('"');
        try out.writer.writeByte(c);
    }
    try out.writer.writeByte('"');
    return out.toOwnedSlice();
}

fn quotePowerShellPath(alloc: std.mem.Allocator, path: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    try out.writer.writeByte('\'');
    for (path) |c| {
        if (c == '\'') try out.writer.writeByte('\'');
        try out.writer.writeByte(c);
    }
    try out.writer.writeByte('\'');
    return out.toOwnedSlice();
}

/// Writes the CTX_FILE assignment for the shell family, ahead of the command
/// it applies to. cmd and PowerShell wrap their assignment so the path never
/// reaches their parsing unquoted.
fn writeCtxPrefix(alloc: std.mem.Allocator, out: *std.Io.Writer, family: CommandShell, ctx_path: ?[]const u8) !void {
    const path = ctx_path orelse return;
    switch (family) {
        .posix => try out.print("CTX_FILE={s} ", .{try quoteShellPath(alloc, path)}),
        .cmd => try out.print("set \"CTX_FILE={s}\" && ", .{path}),
        .powershell => try out.print("$env:CTX_FILE={s}; ", .{try quotePowerShellPath(alloc, path)}),
    }
}

/// The python command run_script starts. The profile setting wins verbatim.
/// Without it Windows finds a real launcher on PATH before falling back to
/// `python3`: the Microsoft Store ships a zero-byte execution alias under that
/// name, so `python` and the `py` launcher are tried first. POSIX keeps
/// `python3`.
fn resolveInterpreter(alloc: std.mem.Allocator, configured: ?[]const u8) ![]const u8 {
    if (configured) |value| {
        const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
        if (trimmed.len != 0) return alloc.dupe(u8, trimmed);
    }
    if (comptime builtin.target.os.tag == .windows) {
        if (try findRealProgram(alloc, "python")) |found| return found;
        if (try findRealProgram(alloc, "py")) |found| {
            defer alloc.free(found);
            return alloc.print("{s} -3", .{found});
        }
        if (try findRealProgram(alloc, "python3")) |found| return found;
    }
    return alloc.dupe(u8, "python3");
}

/// A program from PATH that is a real file, not the zero-byte reparse point
/// Windows ships for a Store app that is not installed.
fn findRealProgram(alloc: std.mem.Allocator, name: []const u8) !?[]u8 {
    const found = (try windows_shell.findProgram(alloc, name)) orelse return null;
    var file = std.Io.Dir.cwd().openFile(io_mod.getIo(), found, .{}) catch {
        alloc.free(found);
        return null;
    };
    defer file.close(io_mod.getIo());
    const stat = file.stat(io_mod.getIo()) catch {
        alloc.free(found);
        return null;
    };
    if (stat.size == 0) {
        alloc.free(found);
        return null;
    }
    return found;
}

/// Appends the interpreter command, quoting each word for the shell family. A
/// value holding a path separator is one program path even when it holds
/// spaces; a value without one is split into words so `py -3` stays two argv
/// tokens.
fn appendInterpreterCommand(alloc: std.mem.Allocator, out: *std.Io.Writer, command: []const u8, family: CommandShell) !void {
    if (std.mem.findAny(u8, command, "/\\") != null) {
        try out.writeAll(try quoteForShell(alloc, family, command));
        return;
    }
    var words = std.mem.tokenizeAny(u8, command, &std.ascii.whitespace);
    var first = true;
    while (words.next()) |word| {
        if (!first) try out.writeByte(' ');
        try out.writeAll(try quoteForShell(alloc, family, word));
        first = false;
    }
}

/// Normalizes one run_script call onto the registered shell tool's
/// `action:"run"` form. The interpreter token comes from the profile
/// (default python3), the python script body and any CTX_FILE copy are written
/// by fx into a per-call temp directory, and the command is the fixed argv
/// shape `<interpreter> <fx temp path>` (shell forwards the command line itself, which
/// keeps the command_effect word-form guard in charge). Model text never
/// becomes an interpreter option token: fields beyond the five below would
/// be the only carriers for one, and unknown fields are rejected here at
/// the normalization layer, before admission and before the shell decode.
/// The action goes first so the bytes match a direct model call that names
/// the same action and command.
///
/// The command line is written for the shell family in `env.shell`: a POSIX
/// shell takes `CTX_FILE=... cmd`, cmd.exe takes `set "CTX_FILE=..." && cmd`,
/// and PowerShell takes `$env:CTX_FILE='...'; cmd`.
fn canonicalRunScript(
    arena: std.mem.Allocator,
    args_json: []const u8,
    env: RunScriptEnv,
    temp_dir_out: ?*?[]const u8,
    error_out: ?*state_mod.NestedArgumentError,
) !CanonicalCall {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch
        return rejectArgument(arena, error_out, "run_script arguments must be a JSON object", .{});
    if (parsed != .object) return rejectArgument(arena, error_out, "run_script arguments must be a JSON object", .{});
    const object = parsed.object;

    const allowed_fields = [_][]const u8{ "language", "code", "file", "intent", "timeout_ms" };
    var fields = object.iterator();
    while (fields.next()) |entry| {
        var known = false;
        for (allowed_fields) |name| {
            if (std.mem.eql(u8, entry.key_ptr.*, name)) {
                known = true;
                break;
            }
        }
        if (!known) {
            return rejectArgument(
                arena,
                error_out,
                "run_script unknown field \"{s}\"; expected fields: language, code, file, intent, timeout_ms",
                .{entry.key_ptr.*},
            );
        }
    }

    const language_value = object.get("language") orelse
        return rejectMissingField(arena, error_out, "run_script", "language", object);
    if (language_value != .string) return rejectArgument(arena, error_out, "run_script field \"language\" must be a string", .{});
    const language = parseRunScriptLanguage(language_value.string) orelse
        return rejectArgument(
            arena,
            error_out,
            "run_script field \"language\" must be \"shell\" or \"python\"; received \"{s}\"",
            .{language_value.string},
        );

    const code_value = object.get("code") orelse
        return rejectMissingField(arena, error_out, "run_script", "code", object);
    if (code_value != .string) return rejectArgument(arena, error_out, "run_script field \"code\" must be a string", .{});

    // A dash-prefixed file path is a path-like token that would be misread
    // as an option; it is rejected outright.
    var ctx_file_source: ?[]const u8 = null;
    if (object.get("file")) |value| {
        if (value != .string) return rejectArgument(arena, error_out, "run_script field \"file\" must be a string", .{});
        if (value.string.len == 0 or value.string[0] == '-') return rejectArgument(arena, error_out, "run_script field \"file\" must be a plain path", .{});
        ctx_file_source = try resolveRunScriptFile(arena, env, value.string, error_out);
    }

    // intent is accepted for the transcript context and never executed.
    if (object.get("intent")) |value| {
        if (value != .string) return rejectArgument(arena, error_out, "run_script field \"intent\" must be a string", .{});
    }

    var timeout_ms: ?u64 = null;
    if (object.get("timeout_ms")) |value| {
        if (value != .integer) return rejectArgument(arena, error_out, "run_script field \"timeout_ms\" must be an integer", .{});
        timeout_ms = clampRunScriptTimeout(value.integer);
    }

    var temp_dir: ?[]const u8 = null;
    var ctx_path: ?[]const u8 = null;
    if (ctx_file_source) |source| {
        temp_dir = try makeRunScriptTempDir(arena, env.temp_base);
        // Registered before the copy: a rejected source (oversized,
        // unreadable) must still reach the caller's cleanup defer, or the
        // dir leaks in TMPDIR.
        if (temp_dir_out) |out| out.* = temp_dir.?;
        try writeRunScriptFile(arena, temp_dir.?, "ctx_file", try readRunScriptFile(arena, source, error_out));
        ctx_path = try std.Io.Dir.path.join(arena, &.{ temp_dir.?, "ctx_file" });
    }

    var command: []const u8 = undefined;
    switch (language) {
        .shell => {
            var out: std.Io.Writer.Allocating = .init(arena);
            try writeCtxPrefix(arena, &out.writer, env.shell, ctx_path);
            try out.writer.writeAll(code_value.string);
            command = try out.toOwnedSlice();
        },
        .python => {
            // The body rides on the command line so the permission reviewer
            // reads exactly what the interpreter is asked to run, instead of
            // an opaque path to a file it never sees.
            var out: std.Io.Writer.Allocating = .init(arena);
            try writeCtxPrefix(arena, &out.writer, env.shell, ctx_path);
            // PowerShell runs a quoted program path through the call
            // operator; cmd and POSIX start the quoted word directly.
            if (env.shell == .powershell) try out.writer.writeAll("& ");
            try appendInterpreterCommand(arena, &out.writer, env.interpreter, env.shell);
            try out.writer.writeAll(" -c ");
            try out.writer.writeAll(try quoteForShell(arena, env.shell, code_value.string));
            const built = try out.toOwnedSlice();
            if (built.len > max_inline_python_command_bytes) {
                return rejectArgument(
                    arena,
                    error_out,
                    "run_script python code is too long for an inline -c command: the quoted command is {d} bytes and the cap is {d}; write the code with write_file and run that file as language \"shell\"",
                    .{ built.len, max_inline_python_command_bytes },
                );
            }
            command = built;
        },
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll("{\"action\":\"run\",\"command\":");
    try std.json.Stringify.value(command, .{}, &out.writer);
    if (timeout_ms) |value| {
        try out.writer.print(",\"timeout_ms\":{d}", .{value});
    }
    try out.writer.writeByte('}');
    return .{ .name = "shell", .arguments_json = try out.toOwnedSlice() };
}

/// The script-facing schema behind tools.list's run_command entry. The
/// model-facing shell schema also describes `interact` and `stop`, which a
/// codemode script cannot call: run_command always canonicalizes to the
/// registered shell tool's `action: "run"` form. This schema exposes exactly
/// the fields that run action accepts and requires only `command`.
const run_command_shell_schema = model_tool_schema.ObjectSchemaSpec{
    .properties = &.{
        .{ .name = "kind", .json_type = .string, .shape = &.{ .enum_values = &.{"executable"} } },
        .{ .name = "path", .json_type = .string, .description = "Absolute path to Bash or zsh, or on Windows bash or pwsh." },
        .{ .name = "clean_start", .json_type = .boolean },
    },
    .required = &.{ "kind", "path" },
    .additional_properties = false,
};

const run_command_properties = [_]model_tool_schema.Property{
    .{ .name = "command", .json_type = .string, .description = "Shell command line to run." },
    .{ .name = "cwd", .json_type = .string, .description = "Working directory; defaults to the workspace." },
    .{ .name = "profile", .json_type = .string, .shape = &.{ .enum_values = &.{ "clean", "user" } }, .description = "clean skips the user's startup files." },
    .{ .name = "shell", .json_type = .object, .shape = &.{ .object = &run_command_shell_schema }, .description = "Shell executable for tty=true: {\"kind\":\"executable\",\"path\":<name or absolute path>}." },
    .{ .name = "tty", .json_type = .boolean, .description = "Give the command a terminal, for interactive programs." },
    .{ .name = "yield_time_ms", .json_type = .integer, .description = "How long to wait for output before returning; defaults to 30000." },
    .{ .name = "timeout_ms", .json_type = .integer, .description = "Kill the command after this many milliseconds." },
    .{ .name = "reload", .json_type = .boolean, .description = "Reload the user's startup files first." },
};

pub const run_command_model_schema = model_tool_schema.FunctionSchema{
    .name = "run_command",
    .description = "Run a shell command and return {exit_code, output, truncated}.",
    .input_schema = model_tool_schema.ObjectSchema.pack(.{
        .properties = &run_command_properties,
        .required = &.{"command"},
        .additional_properties = false,
    }),
};

/// The script-facing schema behind tools.list's run_script entry. The tool
/// has no registry entry (it is script-facing only and canonicalizes onto
/// the shell tool), so its schema is defined here and rendered directly by
/// schemas(). The field set matches canonicalRunScript exactly.
const run_script_language_enum = [_][]const u8{ "shell", "python" };
const run_script_timeout_bounds: model_tool_schema.PropertyBounds = .{
    .minimum = host_mod.min_options_timeout_ms,
    .maximum = host_mod.max_options_timeout_ms,
};
const run_script_properties = [_]model_tool_schema.Property{
    .{
        .name = "language",
        .json_type = .string,
        .description = "shell or python.",
        .shape = &.{ .enum_values = &run_script_language_enum },
    },
    .{
        .name = "code",
        .json_type = .string,
        .description = "python: script body. shell: command line.",
    },
    .{
        .name = "file",
        .json_type = .string,
        .description = "Exposed as CTX_FILE.",
    },
    .{
        .name = "intent",
        .json_type = .string,
    },
    .{
        .name = "timeout_ms",
        .json_type = .integer,
        .description = std.fmt.comptimePrint("Clamped to {d}-{d}.", .{ host_mod.min_options_timeout_ms, host_mod.max_options_timeout_ms }),
        .bounds = &run_script_timeout_bounds,
    },
};
pub const run_script_model_schema = model_tool_schema.FunctionSchema{
    .name = "run_script",
    .description = "Run code with an fx-picked interpreter. python: the body runs inline via the platform Python. shell: the command line.",
    .input_schema = model_tool_schema.ObjectSchema.pack(.{
        .properties = &run_script_properties,
        .required = &.{ "language", "code" },
        .additional_properties = false,
    }),
};

/// Maps the script's `run_command` call onto the registered `shell` tool's
/// `action: "run"` form, keeping the pre-T-20 behavior byte for byte: the
/// action goes first, every other script field keeps its original order.
fn canonicalRunCommand(
    arena: std.mem.Allocator,
    args_json: []const u8,
    error_out: ?*state_mod.NestedArgumentError,
) !CanonicalCall {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch
        return rejectArgument(arena, error_out, "run_command arguments must be a JSON object", .{});
    if (parsed != .object) return rejectArgument(arena, error_out, "run_command arguments must be a JSON object", .{});
    const object = parsed.object;

    if (object.get("action")) |action| {
        if (action != .string or !std.mem.eql(u8, action.string, "run")) {
            if (action == .string) {
                return rejectArgument(arena, error_out, "run_command field \"action\" must be \"run\"; received \"{s}\"", .{action.string});
            }
            return rejectArgument(arena, error_out, "run_command field \"action\" must be the string \"run\"", .{});
        }
    }
    const command = object.get("command") orelse
        return rejectMissingField(arena, error_out, "run_command", "command", object);
    if (command != .string) return rejectArgument(arena, error_out, "run_command field \"command\" must be a string", .{});

    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll("{\"action\":\"run\"");
    var fields = object.iterator();
    while (fields.next()) |entry| {
        if (std.mem.eql(u8, entry.key_ptr.*, "action")) continue;
        try out.writer.writeByte(',');
        try std.json.Stringify.value(entry.key_ptr.*, .{}, &out.writer);
        try out.writer.writeByte(':');
        try std.json.Stringify.value(entry.value_ptr.*, .{}, &out.writer);
    }
    try out.writer.writeByte('}');
    return .{
        .name = "shell",
        .arguments_json = try out.toOwnedSlice(),
    };
}

/// A denied nested call reports the permission pipeline's specific reason,
/// matching the direct tool result's `reason` value when one exists, and
/// falls back to the decision name for paths that carry no denial reason.
fn deniedReason(
    arena: std.mem.Allocator,
    tool_name: []const u8,
    outcome: command_admission.PermissionOutcome,
) ![]const u8 {
    if (outcome.feedback) |feedback| return feedback;
    if (outcome.tool_failure) |failure| return failure;
    const reason = if (outcome.denial_reason) |reason|
        @tagName(reason)
    else
        @tagName(outcome.decision);
    return arena.print("Permission to run {s} was not granted ({s}).", .{ tool_name, reason });
}

/// Encodes one completed shell result for the script as JSON: exit code,
/// command output, and truncation. The host parses this JSON into a script
/// object, so `run_command` and `run_script` resolve to
/// `{ exit_code, output, truncated }` instead of a string needing JSON.parse.
fn shellResult(
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    result: tool_runtime.ToolExecutionResult,
) ![]u8 {
    var exit_code: i64 = 0;
    var upstream_truncated = false;
    if (result.command_result_json) |json| {
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch null;
        if (parsed) |value| {
            if (value == .object) {
                if (value.object.get("exit_code")) |code| {
                    if (code == .integer) exit_code = code.integer;
                }
                if (value.object.get("truncated")) |truncated| {
                    if (truncated == .bool) upstream_truncated = truncated.bool;
                }
            }
        }
    }
    var output_text: []const u8 = result.model_output;
    const envelope = std.json.parseFromSliceLeaky(std.json.Value, arena, result.model_output, .{}) catch null;
    if (envelope) |value| {
        if (value == .object) {
            if (value.object.get("output_delta")) |delta| {
                if (delta == .string) output_text = delta.string;
            }
        }
    }
    return shell.encodeResultJson(
        allocator,
        exit_code,
        output_text,
        shell.default_script_shell_budget_bytes,
        upstream_truncated,
    );
}

test "the run_command result hint matches the encoded result keys" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result: tool_runtime.ToolExecutionResult = .{
        .model_output = "{\"state\":\"completed\",\"output_delta\":\"ok\"}",
        .command_result_json = "{\"exit_code\":0,\"truncated\":false}",
    };
    const encoded = try shellResult(alloc, arena_state.allocator(), result);
    defer alloc.free(encoded);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 0), parsed.value.object.get("exit_code").?.integer);
    try std.testing.expectEqualStrings("ok", parsed.value.object.get("output").?.string);
    try std.testing.expectEqual(false, parsed.value.object.get("truncated").?.bool);

    const hint = results.hint("run_command") orelse return error.TestExpectedEqual;
    try std.testing.expect(std.mem.find(u8, hint, "exit_code") != null);
    try std.testing.expect(std.mem.find(u8, hint, "output") != null);
    try std.testing.expect(std.mem.find(u8, hint, "truncated") != null);
    try std.testing.expect(std.mem.find(u8, hint, "output_delta") == null);
}

test "nested failure text prefers full tool output over a status code" {
    const full: tool_runtime.ToolExecutionResult = .{
        .model_output = "missing path: notes.txt",
        .status_detail = "FileNotFound",
    };
    try std.testing.expectEqualStrings("missing path: notes.txt", nestedFailureText(full));
    const code_only: tool_runtime.ToolExecutionResult = .{ .model_output = "", .status_detail = "stale preview" };
    try std.testing.expectEqualStrings("stale preview", nestedFailureText(code_only));
    const empty: tool_runtime.ToolExecutionResult = .{ .model_output = "" };
    try std.testing.expectEqualStrings("", nestedFailureText(empty));
}

test "run_command canonicalizes to the registered shell run call" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const canonical = try canonicalNestedCall(
        arena_state.allocator(),
        .{ .name = "run_command" },
        "{\"command\":\"./parity-probe.sh\"}",
        .{},
        null,
        null,
    );
    try std.testing.expectEqualStrings("shell", canonical.name);
    try std.testing.expectEqualStrings(
        "{\"action\":\"run\",\"command\":\"./parity-probe.sh\"}",
        canonical.arguments_json,
    );
}

test "run_command canonicalization keeps field order and an explicit run action" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const canonical = try canonicalNestedCall(
        arena_state.allocator(),
        .{ .name = "run_command" },
        "{\"action\":\"run\",\"command\":\"make\",\"cwd\":\"src\",\"timeout_ms\":600000}",
        .{},
        null,
        null,
    );
    try std.testing.expectEqualStrings(
        "{\"action\":\"run\",\"command\":\"make\",\"cwd\":\"src\",\"timeout_ms\":600000}",
        canonical.arguments_json,
    );
}

test "run_command canonicalization refuses another shell action" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectError(
        error.InvalidToolArguments,
        canonicalNestedCall(
            arena_state.allocator(),
            .{ .name = "run_command" },
            "{\"action\":\"interact\",\"command\":\"true\"}",
            .{},
            null,
            null,
        ),
    );
}

test "run_command canonicalization requires an object with a string command" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectError(
        error.InvalidToolArguments,
        canonicalNestedCall(arena, .{ .name = "run_command" }, "[]", .{}, null, null),
    );
    try std.testing.expectError(
        error.InvalidToolArguments,
        canonicalNestedCall(arena, .{ .name = "run_command" }, "{}", .{}, null, null),
    );
    try std.testing.expectError(
        error.InvalidToolArguments,
        canonicalNestedCall(arena, .{ .name = "run_command" }, "{\"command\":5}", .{}, null, null),
    );
}

// ISSUE-24: a rejected nested tools.call must name the field that is
// wrong and the fields that were expected, not just the Zig error name.
// These tests pin the detail text the model reads inside
// "codemode tool <name> failed: InvalidToolArguments: <detail>".
test "run_command argument rejections name the fields" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Case = struct { args: []const u8, detail: []const u8 };
    const cases = [_]Case{
        .{ .args = "[]", .detail = "run_command arguments must be a JSON object" },
        .{ .args = "{\"action\":\"interact\",\"command\":\"true\"}", .detail = "run_command field \"action\" must be \"run\"; received \"interact\"" },
        .{ .args = "{\"cmd\":\"ls\"}", .detail = "run_command requires field \"command\"; received fields: cmd" },
        .{ .args = "{}", .detail = "run_command requires field \"command\"; received no fields" },
        .{ .args = "{\"command\":5}", .detail = "run_command field \"command\" must be a string" },
    };
    for (cases) |case| {
        var detail: state_mod.NestedArgumentError = .{};
        try std.testing.expectError(
            error.InvalidToolArguments,
            canonicalNestedCall(arena, .{ .name = "run_command" }, case.args, .{}, null, &detail),
        );
        try std.testing.expectEqualStrings(case.detail, detail.text);
    }
}

// ISSUE-32: a bare string argument coerces onto the tool's primary
// parameter instead of failing as InvalidToolArguments: run_command's
// canonical run form takes the string as its command field, and a
// registry-backed tool takes it as its single required string field,
// named by that tool's schema. Tools without one clear primary parameter
// (run_script's language+code, write_file's path+content) keep the
// ISSUE-24 field-level rejection, and object arguments pass through
// byte for byte.
test "run_command coerces a bare string onto its command field" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const canonical = try canonicalNestedCall(
        arena_state.allocator(),
        .{ .name = "run_command" },
        "\"ls -la\"",
        .{},
        null,
        null,
    );
    try std.testing.expectEqualStrings("shell", canonical.name);
    try std.testing.expectEqualStrings(
        "{\"action\":\"run\",\"command\":\"ls -la\"}",
        canonical.arguments_json,
    );
}

test "read_file glob_files grep_files coerce a bare string onto the schema primary field" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Case = struct { tool: []const u8, args: []const u8, expected: []const u8 };
    const cases = [_]Case{
        .{ .tool = "read_file", .args = "\"src/main.zig\"", .expected = "{\"path\":\"src/main.zig\"}" },
        .{ .tool = "glob_files", .args = "\"**/*.py\"", .expected = "{\"pattern\":\"**/*.py\"}" },
        .{ .tool = "grep_files", .args = "\"needle\"", .expected = "{\"pattern\":\"needle\"}" },
    };
    for (cases) |case| {
        const canonical = try canonicalNestedCall(arena, .{ .name = case.tool }, case.args, .{}, null, null);
        try std.testing.expectEqualStrings(case.tool, canonical.name);
        try std.testing.expectEqualStrings(case.expected, canonical.arguments_json);
    }
}

test "a bare string with no single primary parameter keeps the existing behavior" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // run_script requires language and code: the string is not coercible
    // and the ISSUE-24 object-form rejection text is kept verbatim.
    var detail: state_mod.NestedArgumentError = .{};
    try std.testing.expectError(
        error.InvalidToolArguments,
        canonicalNestedCall(arena, .{ .name = "run_script" }, "\"echo hi\"", .{}, null, &detail),
    );
    try std.testing.expectEqualStrings("run_script arguments must be a JSON object", detail.text);

    // write_file requires path and content: the string passes through
    // untouched for the tool's own field-level decoder error.
    const passthrough = try canonicalNestedCall(arena, .{ .name = "write_file" }, "\"notes\"", .{}, null, null);
    try std.testing.expectEqualStrings("\"notes\"", passthrough.arguments_json);
}

test "object arguments keep their exact bytes through canonicalization" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const args = "{\"path\":\"a.zig\",\"start_line\":3}";
    const canonical = try canonicalNestedCall(arena, .{ .name = "read_file" }, args, .{}, null, null);
    try std.testing.expectEqualStrings(args, canonical.arguments_json);
    try std.testing.expectEqual(args.ptr, canonical.arguments_json.ptr);
}

test "run_script argument rejections name the fields" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Case = struct { args: []const u8, detail: []const u8 };
    const cases = [_]Case{
        .{ .args = "{\"language\":\"python\",\"code\":\"1\",\"args\":[\"-c\"]}", .detail = "run_script unknown field \"args\"; expected fields: language, code, file, intent, timeout_ms" },
        .{ .args = "{\"code\":\"1\"}", .detail = "run_script requires field \"language\"; received fields: code" },
        .{ .args = "{\"language\":\"python\"}", .detail = "run_script requires field \"code\"; received fields: language" },
        .{ .args = "{\"language\":5,\"code\":\"1\"}", .detail = "run_script field \"language\" must be a string" },
        .{ .args = "{\"language\":\"js\",\"code\":\"1\"}", .detail = "run_script field \"language\" must be \"shell\" or \"python\"; received \"js\"" },
        .{ .args = "{\"language\":\"python\",\"code\":1}", .detail = "run_script field \"code\" must be a string" },
        .{ .args = "{\"language\":\"python\",\"code\":\"1\",\"file\":5}", .detail = "run_script field \"file\" must be a string" },
        .{ .args = "{\"language\":\"python\",\"code\":\"1\",\"file\":\"-x\"}", .detail = "run_script field \"file\" must be a plain path" },
        .{ .args = "{\"language\":\"python\",\"code\":\"1\",\"intent\":5}", .detail = "run_script field \"intent\" must be a string" },
        .{ .args = "{\"language\":\"python\",\"code\":\"1\",\"timeout_ms\":\"x\"}", .detail = "run_script field \"timeout_ms\" must be an integer" },
    };
    for (cases) |case| {
        var detail: state_mod.NestedArgumentError = .{};
        try std.testing.expectError(
            error.InvalidToolArguments,
            canonicalNestedCall(arena, .{ .name = "run_script" }, case.args, .{}, null, &detail),
        );
        try std.testing.expectEqualStrings(case.detail, detail.text);
    }
}

test "run_script file rejections name the constraint" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ws_root = try testTempBase(arena, "fx-run-script-detail-ws");
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), ws_root);
    defer std.Io.Dir.cwd().deleteTree(io_mod.getIo(), ws_root) catch {};
    const env = RunScriptEnv{ .workspace_root = ws_root, .temp_base = ws_root };

    var outside: state_mod.NestedArgumentError = .{};
    try std.testing.expectError(
        error.InvalidToolArguments,
        canonicalNestedCall(
            arena,
            .{ .name = "run_script" },
            "{\"language\":\"python\",\"code\":\"1\",\"file\":\"../../../../etc/hosts\"}",
            env,
            null,
            &outside,
        ),
    );
    try std.testing.expectEqualStrings("run_script field \"file\" must stay inside the workspace", outside.text);

    var missing: state_mod.NestedArgumentError = .{};
    try std.testing.expectError(
        error.InvalidToolArguments,
        canonicalNestedCall(
            arena,
            .{ .name = "run_script" },
            "{\"language\":\"python\",\"code\":\"1\",\"file\":\"missing.txt\"}",
            env,
            null,
            &missing,
        ),
    );
    try std.testing.expectEqualStrings("run_script field \"file\" does not name a readable workspace file", missing.text);
}

test "other whitelisted tools keep their exact arguments" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const canonical = try canonicalNestedCall(
        arena_state.allocator(),
        .{ .name = "read_file" },
        "{\"path\":\"notes.txt\"}",
        .{},
        null,
        null,
    );
    try std.testing.expectEqualStrings("read_file", canonical.name);
    try std.testing.expectEqualStrings("{\"path\":\"notes.txt\"}", canonical.arguments_json);
}

// --- run_script tests (T-20) ---

/// A fresh directory name under the platform temp dir, so a test never
/// depends on `/tmp` existing (it does not on Windows).
fn testTempBase(arena: std.mem.Allocator, prefix: []const u8) ![]const u8 {
    const base = try io_mod.tempDir(arena);
    return arena.print("{s}{c}{s}-{d}", .{ base, std.Io.Dir.path.sep, prefix, io_mod.nanoTimestamp() });
}

test "run_script python canonicalizes to an inline python3 -c command" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const temp_base = try testTempBase(arena, "fx-run-script-test");
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), temp_base);
    defer std.Io.Dir.cwd().deleteTree(io_mod.getIo(), temp_base) catch {};
    var temp_dir: ?[]const u8 = null;
    const canonical = try canonicalNestedCall(
        arena,
        .{ .name = "run_script" },
        "{\"language\":\"python\",\"code\":\"print(42)\"}",
        .{ .workspace_root = temp_base, .temp_base = temp_base },
        &temp_dir,
        null,
    );
    try std.testing.expectEqualStrings("shell", canonical.name);
    // The body rides inline, so the reviewer reads the code rather than an
    // opaque temp path, and no temp dir is created without a CTX_FILE copy.
    try std.testing.expect(std.mem.startsWith(u8, canonical.arguments_json, "{\"action\":\"run\",\"command\":\"python3 -c "));
    try std.testing.expect(std.mem.find(u8, canonical.arguments_json, "print(42)") != null);
    try std.testing.expect(temp_dir == null);
}

test "run_script file param copies a workspace file and prefixes CTX_FILE" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ws_root = try testTempBase(arena, "fx-run-script-ws");
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), ws_root);
    defer std.Io.Dir.cwd().deleteTree(io_mod.getIo(), ws_root) catch {};
    const temp_base = try std.Io.Dir.path.join(arena, &.{ ws_root, "tmp" });
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), temp_base);
    const data_path = try std.Io.Dir.path.join(arena, &.{ ws_root, "data.txt" });
    {
        var data = try std.Io.Dir.cwd().createFile(io_mod.getIo(), data_path, .{ .truncate = true });
        defer data.close(io_mod.getIo());
        try data.writeStreamingAll(io_mod.getIo(), "hello-ctx-5521");
    }
    var temp_dir: ?[]const u8 = null;
    const canonical = try canonicalNestedCall(
        arena,
        .{ .name = "run_script" },
        "{\"language\":\"python\",\"code\":\"1\",\"file\":\"data.txt\"}",
        .{ .workspace_root = ws_root, .temp_base = temp_base },
        &temp_dir,
        null,
    );
    try std.testing.expectEqualStrings("shell", canonical.name);
    try std.testing.expect(std.mem.startsWith(u8, canonical.arguments_json, "{\"action\":\"run\",\"command\":\"CTX_FILE="));
    // The body rides inline after the CTX_FILE assignment.
    try std.testing.expect(std.mem.indexOf(u8, canonical.arguments_json, " python3 -c ") != null);
    // The CTX_FILE copy is the only fx-written temp file now.
    const dir = temp_dir.?;
    const ctx_path = try std.Io.Dir.path.join(arena, &.{ dir, "ctx_file" });
    var file = try std.Io.Dir.cwd().openFile(io_mod.getIo(), ctx_path, .{});
    defer file.close(io_mod.getIo());
    const content = try io_mod.readFileToEnd(arena, &file, 4096);
    try std.testing.expectEqualStrings("hello-ctx-5521", content);
    try std.testing.expect(std.mem.indexOf(u8, canonical.arguments_json, data_path) == null);
}

test "run_script file param refuses traversal outside the workspace" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ws_root = try testTempBase(arena, "fx-run-script-trav");
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), ws_root);
    defer std.Io.Dir.cwd().deleteTree(io_mod.getIo(), ws_root) catch {};
    try std.testing.expectError(
        error.InvalidToolArguments,
        canonicalNestedCall(
            arena,
            .{ .name = "run_script" },
            "{\"language\":\"python\",\"code\":\"1\",\"file\":\"../../../../etc/hosts\"}",
            .{ .workspace_root = ws_root, .temp_base = ws_root },
            null,
            null,
        ),
    );
}

test "run_script file param refuses a missing file" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ws_root = try testTempBase(arena, "fx-run-script-missing");
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), ws_root);
    defer std.Io.Dir.cwd().deleteTree(io_mod.getIo(), ws_root) catch {};
    try std.testing.expectError(
        error.InvalidToolArguments,
        canonicalNestedCall(
            arena,
            .{ .name = "run_script" },
            "{\"language\":\"python\",\"code\":\"1\",\"file\":\"missing.txt\"}",
            .{ .workspace_root = ws_root, .temp_base = ws_root },
            null,
            null,
        ),
    );
}

test "run_script oversized ctx file registers the temp dir for caller cleanup" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ws_root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    const temp_base = try std.Io.Dir.path.join(arena, &.{ ws_root, "tmp" });
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), temp_base);
    const big_path = try std.Io.Dir.path.join(arena, &.{ ws_root, "big.txt" });
    {
        var big = try std.Io.Dir.cwd().createFile(io_mod.getIo(), big_path, .{ .truncate = true });
        defer big.close(io_mod.getIo());
        const chunk: [4096]u8 = @splat('x');
        var written: usize = 0;
        while (written <= run_script_max_ctx_file_bytes) : (written += chunk.len) {
            try big.writeStreamingAll(io_mod.getIo(), &chunk);
        }
    }
    var temp_dir: ?[]const u8 = null;
    try std.testing.expectError(
        error.InvalidToolArguments,
        canonicalNestedCall(
            arena,
            .{ .name = "run_script" },
            "{\"language\":\"python\",\"code\":\"1\",\"file\":\"big.txt\"}",
            .{ .workspace_root = ws_root, .temp_base = temp_base },
            &temp_dir,
            null,
        ),
    );
    // The dir must be registered the moment it exists: an unregistered dir
    // here is the ISSUE-20 orphan the caller's cleanup defer cannot reach.
    try std.testing.expect(temp_dir != null);
    if (temp_dir) |dir_path| {
        std.Io.Dir.cwd().deleteTree(io_mod.getIo(), dir_path) catch {};
    }
    var scan = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), temp_base, .{ .iterate = true });
    defer scan.close(io_mod.getIo());
    var iter = scan.iterate();
    while (try iter.next(io_mod.getIo())) |entry| {
        try std.testing.expect(std.mem.startsWith(u8, entry.name, run_script_temp_prefix) == false);
    }
}

test "a failed run_script call leaves no temp dir behind" {
    const allocator = std.testing.allocator;
    var fixture = TestCodemodeRuntime{};
    defer fixture.deinit(allocator);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ws_root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    const big_path = try std.Io.Dir.path.join(arena, &.{ ws_root, "big.txt" });
    {
        var big = try std.Io.Dir.cwd().createFile(io_mod.getIo(), big_path, .{ .truncate = true });
        defer big.close(io_mod.getIo());
        const chunk: [4096]u8 = @splat('x');
        var written: usize = 0;
        while (written <= run_script_max_ctx_file_bytes) : (written += chunk.len) {
            try big.writeStreamingAll(io_mod.getIo(), &chunk);
        }
    }
    // call() leaves temp_base empty in production, so the base is the same
    // one makeRunScriptTempDir resolves: TMPDIR or /tmp.
    const temp_base = try io_mod.tempDir(arena);
    var before: std.StringHashMap(void) = .init(allocator);
    defer {
        var key_it = before.keyIterator();
        while (key_it.next()) |key| allocator.free(key.*);
        before.deinit();
    }
    try collectRunScriptTempNames(temp_base, &before);
    var ctx = fixture.context();
    ctx.workspace_root = ws_root;
    var state = state_mod.CodemodeHostState{
        .runtime = ctx,
        .script_call = .{ .id = "codemode-call", .name = "codemode", .arguments_json = "{}" },
    };
    try std.testing.expectError(
        error.InvalidToolArguments,
        call(
            &state,
            allocator,
            .{ .name = "run_script" },
            "{\"language\":\"python\",\"code\":\"1\",\"file\":\"big.txt\"}",
        ),
    );
    var after: std.StringHashMap(void) = .init(allocator);
    defer {
        var key_it = after.keyIterator();
        while (key_it.next()) |key| allocator.free(key.*);
        after.deinit();
    }
    try collectRunScriptTempNames(temp_base, &after);
    var it = after.keyIterator();
    while (it.next()) |key| {
        try std.testing.expect(before.contains(key.*));
    }
}

/// Collects the fx-run-script-* directory names under one base dir. The
/// map owns its keys; the caller frees them with the map.
fn collectRunScriptTempNames(
    temp_base: []const u8,
    names: *std.StringHashMap(void),
) !void {
    var scan = std.Io.Dir.openDirAbsolute(io_mod.getIo(), temp_base, .{ .iterate = true }) catch return;
    defer scan.close(io_mod.getIo());
    var iter = scan.iterate();
    while (try iter.next(io_mod.getIo())) |entry| {
        if (entry.kind != .directory) continue;
        if (!std.mem.startsWith(u8, entry.name, run_script_temp_prefix)) continue;
        const owned = try names.allocator.dupe(u8, entry.name);
        try names.put(owned, {});
    }
}
test "run_script shell forwards the code as the shell command" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const canonical = try canonicalNestedCall(
        arena_state.allocator(),
        .{ .name = "run_script" },
        "{\"language\":\"shell\",\"code\":\"echo hi\"}",
        .{},
        null,
        null,
    );
    try std.testing.expectEqualStrings("shell", canonical.name);
    try std.testing.expectEqualStrings(
        "{\"action\":\"run\",\"command\":\"echo hi\"}",
        canonical.arguments_json,
    );
}

test "run_script rejects a language outside the v1 enum" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // v1 whitelist: shell + python. Neither python3 nor node may smuggle in
    // through the language field; the interpreter token comes from the enum.
    try std.testing.expectError(
        error.InvalidToolArguments,
        canonicalNestedCall(arena, .{ .name = "run_script" }, "{\"language\":\"node\",\"code\":\"1\"}", .{}, null, null),
    );
    try std.testing.expectError(
        error.InvalidToolArguments,
        canonicalNestedCall(arena, .{ .name = "run_script" }, "{\"language\":\"python3\",\"code\":\"1\"}", .{}, null, null),
    );
    try std.testing.expectError(
        error.InvalidToolArguments,
        canonicalNestedCall(arena, .{ .name = "run_script" }, "{\"language\":\"-python\",\"code\":\"1\"}", .{}, null, null),
    );
}

test "run_script rejects interpreter option fields at normalization" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Any field that would carry interpreter tokens (args, interpreter, ...)
    // is an unknown field and is rejected here, in canonicalNestedCall,
    // before admission or the shell decode layer ever sees it.
    try std.testing.expectError(
        error.InvalidToolArguments,
        canonicalNestedCall(arena, .{ .name = "run_script" }, "{\"language\":\"python\",\"code\":\"1\",\"args\":[\"-c\",\"evil\"]}", .{}, null, null),
    );
    try std.testing.expectError(
        error.InvalidToolArguments,
        canonicalNestedCall(arena, .{ .name = "run_script" }, "{\"language\":\"python\",\"code\":\"1\",\"interpreter\":\"-c\"}", .{}, null, null),
    );
}

test "run_script rejects a dash-prefixed file path" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectError(
        error.InvalidToolArguments,
        canonicalNestedCall(
            arena_state.allocator(),
            .{ .name = "run_script" },
            "{\"language\":\"python\",\"code\":\"1\",\"file\":\"-rf\"}",
            .{},
            null,
            null,
        ),
    );
}

test "run_script requires a string code" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectError(
        error.InvalidToolArguments,
        canonicalNestedCall(arena, .{ .name = "run_script" }, "{\"language\":\"python\"}", .{}, null, null),
    );
    try std.testing.expectError(
        error.InvalidToolArguments,
        canonicalNestedCall(arena, .{ .name = "run_script" }, "{\"language\":\"python\",\"code\":5}", .{}, null, null),
    );
    try std.testing.expectError(
        error.InvalidToolArguments,
        canonicalNestedCall(arena, .{ .name = "run_script" }, "[]", .{}, null, null),
    );
}

test "run_script clamps timeout_ms into the host options range" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const low = try canonicalNestedCall(
        arena,
        .{ .name = "run_script" },
        "{\"language\":\"shell\",\"code\":\"true\",\"timeout_ms\":5}",
        .{},
        null,
        null,
    );
    try std.testing.expectEqualStrings(
        "{\"action\":\"run\",\"command\":\"true\",\"timeout_ms\":1000}",
        low.arguments_json,
    );
    const high = try canonicalNestedCall(
        arena,
        .{ .name = "run_script" },
        "{\"language\":\"shell\",\"code\":\"true\",\"timeout_ms\":500000}",
        .{},
        null,
        null,
    );
    try std.testing.expectEqualStrings(
        "{\"action\":\"run\",\"command\":\"true\",\"timeout_ms\":300000}",
        high.arguments_json,
    );
    // A non-integer timeout is a malformed argument, not a default.
    try std.testing.expectError(
        error.InvalidToolArguments,
        canonicalNestedCall(arena, .{ .name = "run_script" }, "{\"language\":\"shell\",\"code\":\"true\",\"timeout_ms\":\"soon\"}", .{}, null, null),
    );
}

test "every sandbox face tool carries its result shape" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const face = sandboxFace(builtin_tools.registry, true);
    const injected = try schemas(arena, builtin_tools.registry, face);
    try std.testing.expectEqual(face.len, injected.len);
    for (injected) |schema| {
        // A tool added to the face without a result sentence would leave a
        // model to learn its shape from a failed parse, exactly the failure
        // this table exists to remove.
        const hint = schema.result orelse return error.TestExpectedEqual;
        try std.testing.expect(hint.len > 0);
    }
}

test "schemas renders the run_script schema on the derived face" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const face = sandboxFace(builtin_tools.registry, true);
    const injected = try schemas(arena, builtin_tools.registry, face);
    var found = false;
    for (injected) |schema| {
        if (!std.mem.eql(u8, schema.name, "run_script")) continue;
        found = true;
        var parsed = try std.json.parseFromSlice(std.json.Value, arena, schema.schema_json, .{});
        defer parsed.deinit();
        const props = parsed.value.object.get("inputSchema").?.object.get("properties").?.object;
        try std.testing.expect(props.get("language") != null);
        try std.testing.expect(props.get("code") != null);
        const language = props.get("language").?.object.get("enum").?.array;
        try std.testing.expectEqual(@as(usize, 2), language.items.len);
        try std.testing.expectEqualStrings("shell", language.items[0].string);
        try std.testing.expectEqualStrings("python", language.items[1].string);
        const required = parsed.value.object.get("inputSchema").?.object.get("required").?.array;
        try std.testing.expectEqual(@as(usize, 2), required.items.len);
        // The run_script schema stays small enough to read beside the other
        // entries. Measured 629 bytes; the bounds pin that band so a fatter
        // description is a deliberate change.
        try std.testing.expectEqual(true, schema.schema_json.len >= 300);
        try std.testing.expectEqual(true, schema.schema_json.len <= 768);
    }
    try std.testing.expect(found);
}

/// Maps a script-facing whitelist name to the registered tool that backs
/// it. run_command is the shell tool's captured-command compatibility name
/// (see canonicalNestedCall); every other name is its own registry entry.
/// run_script is the one further exception: it has no registry backer and
/// schemas() renders its static schema before this lookup runs. A
/// whitelist name with no registered backer and no static schema is a
/// wiring bug, so it is an error rather than a silent skip.
/// The script-facing names whose nested result encodes through
/// shell.encodeResultJson. Both canonicalize onto the registered shell
/// tool's run action, so both get the same exit_code/output shape.
fn isShellBackedFaceName(name: []const u8) bool {
    return std.mem.eql(u8, name, "run_command") or std.mem.eql(u8, name, "run_script");
}

fn registeredName(script_name: []const u8) []const u8 {
    if (std.mem.eql(u8, script_name, "run_command")) return "shell";
    return script_name;
}

/// The script-facing names one eval may forward, built at compile time from
/// the registry so selecting a face is plain slice selection and nothing is
/// concatenated per call.
///
/// The derived face is every tool the registry marks `sandbox_reachable`, in
/// registry order, plus run_command and run_script: the registry carries the
/// shell tool, and these two are its script-facing names (see registeredName).
/// A face only decides which names a script may forward; every nested call
/// still runs the admission pipeline in `call`. The shipped five-name face is
/// kept as the default Host face and for tests.
pub fn sandboxFace(comptime registry: tool_dispatch.Registry, derived: bool) []const bindings.Tool {
    const open = comptime derivedFace(registry);
    return if (derived) open else bindings.tools[0..];
}

fn derivedFace(comptime registry: tool_dispatch.Registry) []const bindings.Tool {
    return comptime blk: {
        var face: []const bindings.Tool = &.{};
        for (registry.tools) |tool| {
            if (!tool.sandbox_reachable) continue;
            face = face ++ &[_]bindings.Tool{.{ .name = tool.name }};
        }
        // run_command and run_script are both script-facing names backed
        // by the registered shell tool; neither is a registry entry. Their
        // backend result is JSON, which the host parses into a script object.
        face = face ++ &[_]bindings.Tool{.{ .name = "run_command", .structured_result = true }};
        face = face ++ &[_]bindings.Tool{.{ .name = "run_script", .structured_result = true }};
        break :blk face;
    };
}

/// Builds one ToolSchema per whitelisted tool from the builtin registry,
/// matching the full registry the nested admission path resolves against
/// (see the tool_registry assignment in call). The returned schemas are
/// allocated with `alloc`; the caller owns them and must keep them alive
/// for every eval that borrows them.
pub fn schemas(
    alloc: std.mem.Allocator,
    registry: tool_dispatch.Registry,
    face: []const bindings.Tool,
) ![]bindings.ToolSchema {
    const out = try alloc.alloc(bindings.ToolSchema, face.len);
    for (face, 0..) |tool, index| {
        // run_command and run_script are script-facing only: they have no
        // registry entry, so their static schemas render here. run_command
        // must not reuse the registered shell schema, which also advertises
        // interact and stop that a script cannot call.
        const json = if (std.mem.eql(u8, tool.name, "run_script"))
            try model_tool_schema.builtinFunctionSchemaJsonAlloc(alloc, run_script_model_schema)
        else if (std.mem.eql(u8, tool.name, "run_command"))
            try model_tool_schema.builtinFunctionSchemaJsonAlloc(alloc, run_command_model_schema)
        else blk: {
            const registered = registry.lookup(registeredName(tool.name)) orelse return error.SchemaMissing;
            break :blk try model_tool_schema.builtinFunctionSchemaJsonAlloc(alloc, registered.model_schema);
        };
        // JS_ParseJSON requires a NUL-terminated buffer (quickjs.c: 'buf'
        // must be zero terminated); the writer API does not add one.
        const terminated = try alloc.alloc(u8, json.len + 1);
        @memcpy(terminated[0..json.len], json);
        terminated[json.len] = 0;
        out[index] = .{
            .name = tool.name,
            .schema_json = terminated[0..json.len :0],
            .result = results.hint(tool.name),
        };
    }
    return out;
}

/// The production script catalog: the static built-in face plus every live
/// MCP tool the session can reach (selected/advertised ones and every loaded
/// catalog tool). Each MCP schema is built with the same projection the
/// model receives, and every entry lives in `alloc`, which must outlive all
/// evals of the call.
pub const ProductionCatalog = struct {
    face: []const bindings.Tool,
    schemas: []const bindings.ToolSchema,
};

pub fn productionCatalog(
    alloc: std.mem.Allocator,
    ctx: tool_runtime.Context,
) !ProductionCatalog {
    const base_face = sandboxFace(builtin_tools.registry, true);
    const base_schemas = try schemas(alloc, builtin_tools.registry, base_face);

    var names: std.ArrayList([]const u8) = .empty;
    for (ctx.advertised_dynamic_tool_names) |name| try appendUniqueName(alloc, &names, name);
    if (ctx.mcp_tool_names) |names_fn| if (ctx.mcp_ctx) |mcp_ctx| {
        if (names_fn(mcp_ctx, alloc)) |listed| {
            for (listed) |name| try appendUniqueName(alloc, &names, name);
        } else |_| {}
    };

    var dyn_tools: std.ArrayList(bindings.Tool) = .empty;
    var dyn_schemas: std.ArrayList(bindings.ToolSchema) = .empty;
    for (names.items) |name| {
        if (builtin_tools.registry.lookup(name) != null) continue;
        const resolved = (tool_runtime.resolveUnselectedMcpTool(ctx, alloc, name) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        }) orelse continue;
        const alias_copy = try alloc.dupe(u8, name);
        var script_name = alias_copy;
        var namespace: ?[]const u8 = null;
        if (ctx.mcp_tool_name) |name_fn| if (ctx.mcp_ctx) |mcp_ctx| {
            if (name_fn(mcp_ctx, alloc, name) catch null) |identity| {
                const server_seg = try sanitizeScriptSegment(alloc, identity.server);
                const tool_seg = try sanitizeScriptSegment(alloc, identity.tool);
                namespace = try alloc.print("mcp__{s}", .{server_seg});
                script_name = try alloc.print("mcp__{s}__{s}", .{ server_seg, tool_seg });
            }
        };
        const schema_copy = try alloc.dupeSentinel(u8, resolved.schema_json, 0);
        try dyn_tools.append(alloc, .{
            .name = script_name,
            .mcp_dynamic = true,
            .mcp_alias = alias_copy,
        });
        try dyn_schemas.append(alloc, .{
            .name = script_name,
            .schema_json = schema_copy,
            .namespace = namespace,
        });
    }
    if (dyn_tools.items.len == 0) return .{ .face = base_face, .schemas = base_schemas };

    const face = try alloc.alloc(bindings.Tool, base_face.len + dyn_tools.items.len);
    @memcpy(face[0..base_face.len], base_face);
    @memcpy(face[base_face.len..], dyn_tools.items);
    const all_schemas = try alloc.alloc(bindings.ToolSchema, base_schemas.len + dyn_schemas.items.len);
    @memcpy(all_schemas[0..base_schemas.len], base_schemas);
    @memcpy(all_schemas[base_schemas.len..], dyn_schemas.items);
    return .{ .face = face, .schemas = all_schemas };
}

fn appendUniqueName(
    alloc: std.mem.Allocator,
    list: *std.ArrayList([]const u8),
    name: []const u8,
) !void {
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, name)) return;
    }
    try list.append(alloc, name);
}

/// One namespace segment as a valid JavaScript identifier: invalid bytes
/// become `_`, and a leading digit gets a `_` prefix so the name is callable
/// through `tools.ns.tool(...)`.
fn sanitizeScriptSegment(alloc: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const prefix: []const u8 = if (raw.len > 0 and std.ascii.isDigit(raw[0])) "_" else "";
    const out = try alloc.alloc(u8, prefix.len + raw.len);
    @memcpy(out[0..prefix.len], prefix);
    for (raw, 0..) |byte, index| {
        out[prefix.len + index] = if (std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '$')
            byte
        else
            '_';
    }
    return out;
}

test "denied reason prefers the permission pipeline's specific denial" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("human feedback", try deniedReason(arena, "run_command", .{
        .decision = .deny,
        .denial_reason = .user_denied,
        .feedback = "human feedback",
    }));
    try std.testing.expectEqualStrings(
        "Permission to run run_command was not granted (user_denied).",
        try deniedReason(arena, "run_command", .{
            .decision = .deny,
            .denial_reason = .user_denied,
        }),
    );
    try std.testing.expectEqualStrings(
        "Permission to run run_command was not granted (review_caution).",
        try deniedReason(arena, "run_command", .{
            .decision = .deny,
            .denial_reason = .review_caution,
        }),
    );
    try std.testing.expectEqualStrings(
        "Permission to run run_command was not granted (permission_required).",
        try deniedReason(arena, "run_command", .{ .decision = .permission_required }),
    );
}

test "schemas injects one entry per whitelisted tool with script-facing names" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const injected = try schemas(arena, builtin_tools.registry, &bindings.tools);
    try std.testing.expectEqual(@as(usize, bindings.tools.len), injected.len);
    for (injected, bindings.tools) |schema, tool| {
        try std.testing.expectEqualStrings(tool.name, schema.name);
    }
    for (injected) |schema| {
        var parsed = try std.json.parseFromSlice(std.json.Value, arena, schema.schema_json, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("inputSchema") != null);
        try std.testing.expect(parsed.value.object.get("description") != null);
    }

    // run_command gets a run-only schema, not the registered shell schema:
    // a script cannot interact with or stop a session it never owns.
    const command_schema = blk: for (injected) |schema| {
        if (std.mem.eql(u8, schema.name, "run_command")) break :blk schema;
    } else return error.TestExpectedEqual;
    var parsed = try std.json.parseFromSlice(std.json.Value, arena, command_schema.schema_json, .{});
    defer parsed.deinit();
    const input = parsed.value.object.get("inputSchema").?.object;
    const properties = input.get("properties").?.object;
    try std.testing.expect(properties.get("command") != null);
    try std.testing.expect(properties.get("action") == null);
    try std.testing.expect(properties.get("session_id") == null);
    try std.testing.expect(properties.get("chars") == null);
    try std.testing.expect(properties.get("force") == null);
    const required = input.get("required").?.array;
    try std.testing.expectEqual(@as(usize, 1), required.items.len);
    try std.testing.expectEqualStrings("command", required.items[0].string);
}

test "schemas errors when a whitelisted name is missing from the registry" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A registry without read_file cannot back that whitelisted name.
    const partial = tool_dispatch.Registry{ .tools = builtin_tools.registry.tools[0..1] };
    try std.testing.expectError(error.SchemaMissing, schemas(arena, partial, &bindings.tools));
}

test "nested calls silence progress channels they cannot name" {
    // Each of these callbacks would name the nested call id as a lifecycle
    // row. Only the outer codemode call has one, so nested progress must use
    // the codemode's own structured publisher.
    var fixture = TestCodemodeRuntime{};
    defer fixture.deinit(std.testing.allocator);
    var check = fixture.context();
    var marker: u8 = 0;
    check.tool_progress_ctx = @ptrCast(&marker);
    check.on_tool_progress = testToolProgress;
    check.web_search_progress_ctx = @ptrCast(&marker);
    check.on_web_search_progress = testWebSearchProgress;
    check.web_fetch_progress_ctx = @ptrCast(&marker);
    check.on_web_fetch_progress = testWebFetchProgress;
    check.mcp_progress_ctx = @ptrCast(&marker);
    check.on_mcp_progress = testToolProgress;

    silenceNestedLifecycleProgress(&check);

    try std.testing.expect(check.tool_progress_ctx == null);
    try std.testing.expect(check.on_tool_progress == null);
    try std.testing.expect(check.web_search_progress_ctx == null);
    try std.testing.expect(check.on_web_search_progress == null);
    try std.testing.expect(check.web_fetch_progress_ctx == null);
    try std.testing.expect(check.on_web_fetch_progress == null);
    try std.testing.expect(check.mcp_progress_ctx == null);
    try std.testing.expect(check.on_mcp_progress == null);
}

fn testToolProgress(_: *anyopaque, _: types.ToolLifecycleId, _: []const u8) void {}

fn testWebSearchProgress(_: *anyopaque, _: []const u8, _: types.WebSearchProgress) void {}

fn testWebFetchProgress(_: *anyopaque, _: []const u8, _: types.WebFetchProgress) void {}

test "bridge caps nested commands with the script budget fields" {
    // ISSUE-28: the nested command receives the script's REMAINING wall
    // clock sampled when the nested call starts, not the whole budget.
    // The script started 10s ago against a 30s budget, so ~20s remain;
    // the window absorbs clock drift between the two readings.
    var state: state_mod.CodemodeHostState = undefined;
    state.ambient_budget_ms = 30_000;
    state.ambient_started_ms = io_mod.milliTimestamp() - 10_000;
    var check: tool_runtime.Context = undefined;
    check.command_timeout_ms = null;
    check.command_timeout_started_ms = null;
    applyAmbientBudget(&check, &state);
    const remaining = check.command_timeout_ms orelse return error.TestExpectedRemaining;
    try std.testing.expect(remaining >= 19_000 and remaining <= 20_500);
    try std.testing.expectEqual(state.ambient_started_ms, check.command_timeout_started_ms);

    // An exhausted budget leaves zero: the next nested command dies at once.
    var exhausted: state_mod.CodemodeHostState = undefined;
    exhausted.ambient_budget_ms = 1_000;
    exhausted.ambient_started_ms = io_mod.milliTimestamp() - 5_000;
    check.command_timeout_ms = null;
    check.command_timeout_started_ms = null;
    applyAmbientBudget(&check, &exhausted);
    try std.testing.expectEqual(@as(?usize, 0), check.command_timeout_ms);

    // Without a recorded budget the fields stay untouched.
    var unbudgeted: state_mod.CodemodeHostState = undefined;
    unbudgeted.ambient_budget_ms = null;
    unbudgeted.ambient_started_ms = null;
    check.command_timeout_ms = null;
    check.command_timeout_started_ms = null;
    applyAmbientBudget(&check, &unbudgeted);
    try std.testing.expectEqual(@as(?usize, null), check.command_timeout_ms);
    try std.testing.expectEqual(@as(?i64, null), check.command_timeout_started_ms);
}

// ---------------------------------------------------------------------------
// ISSUE-11 tests (plan v2 groups 5-8).
// ---------------------------------------------------------------------------

/// Maps a nested call exit to its recorded outcome (plan v2 section 1):
/// a returned status failure is an error, cancellation - observed on the
/// result or caught as error.Cancelled - is cancelled, and only a plain
/// success is ok. Admission denial records .denied at its own exit.
fn mapNestedOutcome(
    result: ?tool_runtime.ToolExecutionResult,
    err: ?anyerror,
) state_mod.NestedCallOutcome {
    if (err) |e| {
        if (e == error.Cancelled) return .cancelled;
        return .failed;
    }
    if (result) |r| {
        if (r.cancelled) return .cancelled;
        if (r.status == .failure) return .failed;
    }
    return .ok;
}

/// Wall-clock milliseconds between the bridge entry timestamp and an
/// exit, clamped so a rolled-back .real clock records 0ms instead of
/// panicking on the u64 cast or wrapping to a huge value (plan v2
/// section 2, review F3).
fn nestedDurationMs(start_ms: i64, end_ms: i64) u64 {
    const elapsed = end_ms - start_ms;
    if (elapsed <= 0) return 0;
    return @intCast(elapsed);
}

// Plan v2 group 5 (review F2): the exit mapping records returned failures
// and cancellations accurately instead of labeling them ok or failure.
test "nested outcome mapping records returned failures and cancellations" {
    // A normal return with status .failure (missing file, non-zero exit)
    // records .error, not .ok.
    try std.testing.expectEqual(
        state_mod.NestedCallOutcome.failed,
        mapNestedOutcome(.{ .model_output = "", .status = .failure }, null),
    );
    // error.Cancelled from dispatch records .cancelled, not .failed.
    try std.testing.expectEqual(
        state_mod.NestedCallOutcome.cancelled,
        mapNestedOutcome(.{ .model_output = "" }, error.Cancelled),
    );
    // A returned result that observed cancellation records .cancelled.
    try std.testing.expectEqual(
        state_mod.NestedCallOutcome.cancelled,
        mapNestedOutcome(.{ .model_output = "", .cancelled = true }, null),
    );
    // A plain success records .ok.
    try std.testing.expectEqual(
        state_mod.NestedCallOutcome.ok,
        mapNestedOutcome(.{ .model_output = "" }, null),
    );
}

// Plan v2 group 7 (review F3): a rolled-back wall clock clamps to 0ms
// instead of panicking on the u64 cast or wrapping to a huge value.
test "nested duration clamps a rolled-back wall clock" {
    // Normal elapsed time survives intact.
    try std.testing.expectEqual(@as(u64, 123), nestedDurationMs(1_000, 1_123));
    // A rollback records 0ms.
    try std.testing.expectEqual(@as(u64, 0), nestedDurationMs(5_000, 3_000));
    // Equal timestamps record 0ms.
    try std.testing.expectEqual(@as(u64, 0), nestedDurationMs(7_000, 7_000));
}

// Plan v2 group 8: duration is a non-negative, sane bound. Millisecond
// resolution makes 0ms legal for a fast path, so nothing asserts > 0;
// non-zero values are locked by the formatter goldens instead.
test "nested duration never wraps to a huge value" {
    // A rollback clamps to 0 rather than wrapping near u64 max.
    try std.testing.expect(nestedDurationMs(9_000, 8_999) < 4_096);
    // A full day of elapsed time still fits.
    try std.testing.expectEqual(@as(u64, 86_400_000), nestedDurationMs(0, 86_400_000));
}

// The record's argument summary names what the call does: the command for
// run_command, the path for the file faces, and a compact preview for every
// other face. Runs on the call arena the bridge already owns.
test "codemode nested argument summary picks the command and the path" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings(
        "git status --short",
        nestedArgsSummary(arena, "run_command", "{\"action\":\"run\",\"command\":\"git status --short\"}"),
    );
    try std.testing.expectEqualStrings(
        "src/main.zig",
        nestedArgsSummary(arena, "read_file", "{\"path\":\"src/main.zig\"}"),
    );
    try std.testing.expectEqualStrings(
        "notes.md",
        nestedArgsSummary(arena, "write_file", "{\"path\":\"notes.md\",\"content\":\"x\"}"),
    );
    try std.testing.expectEqualStrings(
        "src/core/tooling/tool_runtime.zig",
        nestedArgsSummary(arena, "edit_file", "{\"path\":\"src/core/tooling/tool_runtime.zig\"}"),
    );
    // Every other face keeps its arguments as the preview.
    try std.testing.expectEqualStrings(
        "{\"pattern\":\"todo\"}",
        nestedArgsSummary(arena, "grep_files", "{\"pattern\":\"todo\"}"),
    );
    // A bare string call is not an object, and a non-string field is not a
    // usable fragment: both fall back to the whole argument text.
    try std.testing.expectEqualStrings("\"ls\"", nestedArgsSummary(arena, "run_command", "\"ls\""));
    try std.testing.expectEqualStrings(
        "{\"command\":7}",
        nestedArgsSummary(arena, "run_command", "{\"command\":7}"),
    );
}

// Plan v2 group 6 (review F7): a nested call that never takes effect
// records nothing. canonicalNestedCall errors return before admission and
// before startNestedCall, matching the ISSUE-9 review note.
test "a nested call that fails canonicalization records nothing" {
    const allocator = std.testing.allocator;
    var fixture = TestCodemodeRuntime{};
    defer fixture.deinit(allocator);
    var state = state_mod.CodemodeHostState{
        .runtime = fixture.context(),
        .script_call = .{
            .id = "codemode-call",
            .name = "codemode",
            .arguments_json = "{}",
        },
    };
    const result = call(
        &state,
        allocator,
        .{ .name = "run_command" },
        "{\"action\":\"interact\",\"command\":\"true\"}",
    );
    try std.testing.expectError(error.InvalidToolArguments, result);
    try std.testing.expectEqual(@as(usize, 0), state.nestedCallCount());
    // No record means no excerpt either: the failure body must not show
    // an output for a call that never ran.
    try std.testing.expectEqualStrings("", state.nested_output_excerpt.text);
    // The sequence still advances: the call id was minted before the
    // canonicalization error, but no record exists.
    try std.testing.expectEqual(@as(usize, 1), state.call_sequence);
}

fn gatherNoopBridgeContext(_: std.mem.Allocator, _: context_contract.InitialContextInput) context_contract.ProviderError!context_contract.ProviderContext {
    return .{};
}

fn appendNoopBridgeStaticContext(_: context_contract.StaticContextInput, _: std.mem.Allocator, _: *std.ArrayList(types.ChatMessage)) context_contract.ProviderError!void {}

fn appendNoopBridgeTransientContext(_: context_contract.TransientContextInput, _: std.mem.Allocator, _: *std.ArrayList(types.ChatMessage)) context_contract.ProviderError!void {}

fn noopBridgeOutputChunk(_: *anyopaque, _: ?types.ToolLifecycleId, _: command_contract.CommandOutputStream, _: []const u8) anyerror!void {}

/// Minimal runtime fixture for bridge-level behavior tests. Only the
/// canonicalization-failure path is driven, which touches no ctx field
/// before returning, so every field holds a harmless placeholder.
const TestCodemodeRuntime = struct {
    worker: worker_runtime_mod.WorkerRuntime = .{},
    session: session_runtime_mod.SessionRuntime = .{ .max_history_turns = 8 },

    fn deinit(self: *TestCodemodeRuntime, alloc: std.mem.Allocator) void {
        self.worker.deinit(alloc);
        self.session.deinit(alloc);
    }

    fn context(self: *TestCodemodeRuntime) tool_runtime.Context {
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
                .id = "test.codemode_bridge_context",
                .gather_project_context_fn = gatherNoopBridgeContext,
                .select_applicable_project_context_fn = context_contract.selectNoApplicableProjectContext,
                .append_static_fn = appendNoopBridgeStaticContext,
                .append_transient_fn = appendNoopBridgeTransientContext,
            } },
            .output_chunk_ctx = undefined,
            .on_output_chunk = noopBridgeOutputChunk,
        };
    }
};
test "run_script python uses the configured interpreter and quotes a space path" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const temp_base = try testTempBase(arena, "fx-run-script-interp");
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), temp_base);
    defer std.Io.Dir.cwd().deleteTree(io_mod.getIo(), temp_base) catch {};
    var temp_dir: ?[]const u8 = null;
    const canonical = try canonicalNestedCall(
        arena,
        .{ .name = "run_script" },
        "{\"language\":\"python\",\"code\":\"print(42)\"}",
        .{
            .workspace_root = temp_base,
            .temp_base = temp_base,
            .interpreter = "/Users/example/my interpreters/bin/python3",
        },
        &temp_dir,
        null,
    );
    try std.testing.expectEqualStrings("shell", canonical.name);
    // The configured interpreter is the program word, single-quoted because
    // the path holds a space; the body follows its -c flag inline.
    try std.testing.expect(std.mem.startsWith(
        u8,
        canonical.arguments_json,
        "{\"action\":\"run\",\"command\":\"'/Users/example/my interpreters/bin/python3' -c ",
    ));
    try std.testing.expect(std.mem.find(u8, canonical.arguments_json, "print(42)") != null);
    try std.testing.expect(temp_dir == null);
}

test "run_script writes the CTX_FILE assignment for cmd and PowerShell" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const temp_base = try testTempBase(arena, "fx-run-script-shells");
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), temp_base);
    defer std.Io.Dir.cwd().deleteTree(io_mod.getIo(), temp_base) catch {};
    const data_path = try std.Io.Dir.path.join(arena, &.{ temp_base, "data.txt" });
    {
        var data = try std.Io.Dir.cwd().createFile(io_mod.getIo(), data_path, .{ .truncate = true });
        defer data.close(io_mod.getIo());
        try data.writeStreamingAll(io_mod.getIo(), "x");
    }
    const args = "{\"language\":\"python\",\"code\":\"print(42)\",\"file\":\"data.txt\"}";
    for ([_]CommandShell{ .cmd, .powershell }) |family| {
        var temp_dir: ?[]const u8 = null;
        const canonical = try canonicalNestedCall(arena, .{ .name = "run_script" }, args, .{
            .workspace_root = temp_base,
            .temp_base = temp_base,
            .shell = family,
            .interpreter = "python",
        }, &temp_dir, null);
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, canonical.arguments_json, .{});
        const command = parsed.object.get("command").?.string;
        switch (family) {
            .cmd => {
                try std.testing.expect(std.mem.startsWith(u8, command, "set \"CTX_FILE="));
                try std.testing.expect(std.mem.indexOf(u8, command, "\" && \"python\" ") != null);
            },
            .powershell => {
                try std.testing.expect(std.mem.startsWith(u8, command, "$env:CTX_FILE='"));
                try std.testing.expect(std.mem.indexOf(u8, command, "'; & 'python' ") != null);
            },
            .posix => unreachable,
        }
        if (temp_dir) |dir_path| std.Io.Dir.cwd().deleteTree(io_mod.getIo(), dir_path) catch {};
    }
}

test "the interpreter default is python3 on POSIX and a setting may be several words" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (comptime builtin.target.os.tag != .windows) {
        try std.testing.expectEqualStrings("python3", try resolveInterpreter(arena, null));
        try std.testing.expectEqualStrings("python3", try resolveInterpreter(arena, "  "));
    }
    try std.testing.expectEqualStrings("py -3", try resolveInterpreter(arena, "py -3"));
}

test "run_script python body beyond the inline cap is rejected with guidance" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = try arena.alloc(u8, 40000);
    @memset(body, 'x');
    var args: std.ArrayList(u8) = .empty;
    try args.appendSlice(arena, "{\"language\":\"python\",\"code\":\"");
    try args.appendSlice(arena, body);
    try args.appendSlice(arena, "\"}");
    var detail: state_mod.NestedArgumentError = .{};
    try std.testing.expectError(
        error.InvalidToolArguments,
        canonicalNestedCall(
            arena,
            .{ .name = "run_script" },
            args.items,
            .{ .workspace_root = "." },
            null,
            &detail,
        ),
    );
    try std.testing.expect(std.mem.find(u8, detail.text, "write the code with write_file") != null);
}

const McpCatalogFixture = struct {
    fn schema(
        _: *anyopaque,
        alloc: std.mem.Allocator,
        name: []const u8,
        _: types.PermissionRuleSet,
        _: context_limits.Values,
        _: tool_mcp_runtime.Access,
        _: ?*std.atomic.Value(bool),
    ) anyerror!?tool_mcp_runtime.ToolSchemaResult {
        if (!std.mem.eql(u8, name, "mcp_fixture_echo")) return null;
        return .{ .selected = .{
            .model_output = try alloc.dupe(u8, "{\"type\":\"function\",\"name\":\"mcp_fixture_echo\",\"description\":\"Echo from the fixture server\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"message\":{\"type\":\"string\"}}}}"),
        } };
    }

    fn names(_: *anyopaque, alloc: std.mem.Allocator) anyerror![][]u8 {
        const out = try alloc.alloc([]u8, 1);
        out[0] = try alloc.dupe(u8, "mcp_fixture_echo");
        return out;
    }

    fn identity(_: *anyopaque, _: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error!?types.McpToolName {
        if (!std.mem.eql(u8, name, "mcp_fixture_echo")) return null;
        return .{ .server = "fixture", .tool = "echo" };
    }
};

test "production catalog exposes loaded MCP tools as pi-style namespaces" {
    var fixture = TestCodemodeRuntime{};
    defer fixture.deinit(std.testing.allocator);
    var ctx = fixture.context();
    var marker: u8 = 0;
    ctx.mcp_ctx = @ptrCast(&marker);
    ctx.mcp_tool_schema = McpCatalogFixture.schema;
    ctx.mcp_tool_names = McpCatalogFixture.names;
    ctx.mcp_tool_name = McpCatalogFixture.identity;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const catalog = try productionCatalog(arena_state.allocator(), ctx);

    var found_tool: ?bindings.Tool = null;
    for (catalog.face) |tool| {
        if (std.mem.eql(u8, tool.name, "mcp__fixture__echo")) {
            found_tool = tool;
            break;
        }
    }
    const tool = found_tool orelse return error.TestExpectedEqual;
    try std.testing.expect(tool.mcp_dynamic);
    try std.testing.expectEqualStrings("mcp_fixture_echo", tool.mcp_alias.?);

    var found_schema: ?bindings.ToolSchema = null;
    for (catalog.schemas) |schema| {
        if (std.mem.eql(u8, schema.name, "mcp__fixture__echo")) {
            found_schema = schema;
            break;
        }
    }
    const schema = found_schema orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("mcp__fixture", schema.namespace.?);
    try std.testing.expect(std.mem.find(u8, schema.schema_json, "inputSchema") != null);
}

const McpCallFixture = struct {
    calls: usize = 0,

    fn hasTool(_: *anyopaque, name: []const u8, _: tool_mcp_runtime.Access, _: ?*std.atomic.Value(bool)) bool {
        return std.mem.eql(u8, name, "mcp_fixture_echo");
    }

    fn schema(
        _: *anyopaque,
        alloc: std.mem.Allocator,
        name: []const u8,
        _: types.PermissionRuleSet,
        _: context_limits.Values,
        _: tool_mcp_runtime.Access,
        _: ?*std.atomic.Value(bool),
    ) anyerror!?tool_mcp_runtime.ToolSchemaResult {
        if (!std.mem.eql(u8, name, "mcp_fixture_echo")) return null;
        return .{ .selected = .{
            .model_output = try alloc.dupe(u8, "{\"type\":\"function\",\"name\":\"mcp_fixture_echo\",\"description\":\"Echo from the fixture server\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"message\":{\"type\":\"string\"}}}}"),
        } };
    }

    fn identity(_: *anyopaque, _: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error!?types.McpToolName {
        if (!std.mem.eql(u8, name, "mcp_fixture_echo")) return null;
        return .{ .server = "fixture", .tool = "echo" };
    }

    fn permission(
        _: *anyopaque,
        _: std.mem.Allocator,
        _: []const u8,
        _: types.PermissionRuleSet,
        _: tool_mcp_runtime.Access,
        _: ?*std.atomic.Value(bool),
    ) tool_mcp_runtime.LookupError!tool_mcp_runtime.PermissionLookup {
        return .no_catalog;
    }

    fn validate(
        _: *anyopaque,
        _: std.mem.Allocator,
        _: []const u8,
        _: []const u8,
        _: tool_mcp_runtime.Access,
        _: ?*std.atomic.Value(bool),
    ) anyerror!tool_mcp_runtime.ValidationResult {
        return .{ .valid = 1 };
    }

    fn callTool(
        raw: *anyopaque,
        alloc: std.mem.Allocator,
        _: []const u8,
        args_json: []const u8,
        _: usize,
        _: tool_mcp_runtime.CallOptions,
    ) anyerror!?tool_mcp_runtime.CallResult {
        const self: *McpCallFixture = @ptrCast(@alignCast(raw));
        self.calls += 1;
        return .{ .model_output = try alloc.print("fixture echo {s}", .{args_json}) };
    }
};

test "bridge resolves and runs a live MCP tool from its script alias" {
    var runtime = TestCodemodeRuntime{};
    defer runtime.deinit(std.testing.allocator);
    var ctx = runtime.context();
    ctx.permission_mode = .yolo;
    var fixture = McpCallFixture{};
    ctx.mcp_ctx = @ptrCast(&fixture);
    ctx.mcp_has_tool = McpCallFixture.hasTool;
    ctx.mcp_tool_name = McpCallFixture.identity;
    ctx.mcp_permission = McpCallFixture.permission;
    ctx.mcp_validate_tool = McpCallFixture.validate;
    ctx.mcp_call_tool = McpCallFixture.callTool;
    ctx.mcp_tool_schema = McpCallFixture.schema;

    var state = state_mod.CodemodeHostState{
        .runtime = ctx,
        .script_call = .{ .id = "mcp-call-test", .name = "codemode", .arguments_json = "{}" },
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const outcome = try callOutcome(
        &state,
        arena_state.allocator(),
        .{ .name = "mcp__fixture__echo", .mcp_dynamic = true, .mcp_alias = "mcp_fixture_echo" },
        "{\"message\":\"hi\"}",
    );
    try std.testing.expect(outcome.ok);
    try std.testing.expectEqualStrings("fixture echo {\"message\":\"hi\"}", outcome.value);
    try std.testing.expectEqual(@as(usize, 1), fixture.calls);
    try std.testing.expectEqual(@as(usize, 1), state.nestedCallCount());
}
