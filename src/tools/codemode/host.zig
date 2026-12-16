const std = @import("std");
const io_mod = @import("../../core/shared/io.zig");
const bindings = @import("bindings.zig");
const store_mod = @import("store.zig");
const discovery = @import("discovery.zig");

// Zig 0.17 removed @cImport; build.zig translates the vendored public header
// into this module.
const c = @import("quickjs");

const Allocator = std.mem.Allocator;

// translate-c's JS_MKVAL constants trip over extern unions at comptime, so
// the values the host returns are built directly.
const js_undefined: c.JSValue = .{ .u = .{ .uint64 = 0 }, .tag = c.JS_TAG_UNDEFINED };
const js_false: c.JSValue = .{ .u = .{ .uint64 = 0 }, .tag = c.JS_TAG_BOOL };
const js_exception: c.JSValue = .{ .u = .{ .uint64 = 0 }, .tag = c.JS_TAG_EXCEPTION };

pub const default_memory_limit_bytes: usize = 64 * 1024 * 1024;
pub const default_timeout_ms: u64 = 30_000;
/// The capture cap for one eval's text and console buffers. This is a
/// host memory budget, not a model-visible budget: the model-facing
/// inline and preview limits live in the session result store. Above the
/// cap the host drops the tail and counts the dropped bytes so the tool
/// result can say so. 1MiB matches the codemode shell bridge budget.
pub const default_capture_buffer_bytes: usize = 1024 * 1024;

/// Lower bound for a script-declared @options timeout.
pub const min_options_timeout_ms: u64 = 1_000;
/// Hard cap for a script-declared @options timeout: 5 minutes.
pub const max_options_timeout_ms: u64 = 300_000;
pub const drain_grace_ms: i64 = 500;
/// Hard cap for script-declared max_output_tokens: 1MiB / 4 bytes per token,
/// matching the default capture buffer so a declared budget can reach it.
pub const max_options_output_tokens: u64 = 262_144;
/// Floor for a script-declared output buffer in bytes.
pub const options_output_floor_bytes: usize = 1_024;

pub const Options = struct {
    memory_limit_bytes: usize = default_memory_limit_bytes,
    timeout_ms: u64 = default_timeout_ms,
    output_buffer_bytes: usize = default_capture_buffer_bytes,
};

/// Which stage of one eval produced the last ScriptError, so a failure
/// that loses its engine message can still tell the model where to look.
pub const ErrorStage = enum {
    /// The script did not parse.
    compile,
    /// The script ran and threw.
    runtime,
};

pub const EvalError = error{
    RuntimeInitFailed,
    ContextInitFailed,
    BindingFailed,
    ScriptError,
    Timeout,
    /// The eval promise is still pending and no job can run, so nothing in
    /// the sandbox can ever settle it (there are no timers, I/O, or
    /// asynchronous tool calls). Distinct from Timeout: the script did not
    /// spend its budget, it can never make progress.
    Stalled,
    MemoryLimit,
    Cancelled,
};

pub const Result = struct {
    value: []u8,
    text: []u8,
    console: []u8,
    /// Bytes the capture cap dropped from the text and console streams,
    /// and the cap that produced them. The buffers keep the head; these
    /// counts name what even the stored copy is missing.
    text_dropped_bytes: usize,
    console_dropped_bytes: usize,
    capture_limit_bytes: usize,
    /// End offset in `text` of each text() item that contributed bytes, in
    /// call order. The tool result formatter uses these to mark multiple
    /// text() outputs without guessing from the text's contents.
    text_item_ends: []const usize,
    allocator: Allocator,

    pub fn deinit(self: *Result) void {
        self.allocator.free(self.value);
        self.allocator.free(self.text);
        self.allocator.free(self.console);
        self.allocator.free(self.text_item_ends);
        self.* = undefined;
    }
};

/// The captured script-facing output moved out of the host buffers.
/// The caller owns the slices and frees them with the host allocator.
pub const PartialOutput = struct {
    text: []const u8 = "",
    console: []const u8 = "",
    text_dropped_bytes: usize = 0,
    console_dropped_bytes: usize = 0,
    capture_limit_bytes: usize = 0,
    text_item_ends: []const usize = &.{},
};

/// A single-threaded QuickJS host. The runtime is created on the first eval so
/// startup never pays for the engine. Do not move a host after its first eval:
/// the interrupt handler keeps a pointer to it.
pub const Host = struct {
    allocator: Allocator,
    options: Options,
    runtime: ?*c.JSRuntime = null,
    context: ?*c.JSContext = null,
    deadline_ms: i64 = 0,
    grace_deadline_ms: i64 = 0,
    timed_out: bool = false,
    cancelled_flag: bool = false,
    last_script_error: ?[]u8 = null,
    /// The stage that produced last_script_error; meaningful only after a
    /// ScriptError, and reset at the start of every eval.
    last_error_stage: ErrorStage = .runtime,
    /// The script source of the eval in flight, borrowed for the eval's
    /// lifetime. The SyntaxError escape-leak scan reads it; empty otherwise.
    current_script: []const u8 = &.{},
    /// Whether a nested tool call returned a result during this eval; gates
    /// the shape-trap and .then hints (ISSUE-39/43). Reset at eval start.
    nested_result_seen: bool = false,
    /// Cancel source shared with the caller, typically
    /// &worker.worker_cancel_requested. Read only from the interrupt handler
    /// and eval, both on the host's own thread; the writer is any thread.
    cancel_flag: ?*const std.atomic.Value(bool) = null,
    /// The injected owner of real tool execution; the host only forwards
    /// JSON text across the bridge.
    tool_backend: ?bindings.Backend = null,
    /// The injected model-facing schemas behind tools.list. Borrowed: the
    /// injector owns the slices and keeps them alive for every eval.
    tool_schemas: ?[]const bindings.ToolSchema = null,
    /// The script-facing surface this eval may forward, injected by the
    /// bridge. The shipped set unless the gate selected the derived face.
    /// Borrowed: the bridge owns it for the life of the eval.
    tool_face: []const bindings.Tool = &bindings.tools,

    /// The search index behind searchTools and describeTool, built from
    /// the injected schemas. The host owns the index memory; strings in
    /// it are borrowed from the schemas and live as long as they do.
    discovery_index: ?*discovery.Index = null,
    /// The session's folded codemode store as raw JSON, injected by the
    /// caller before start(); borrowed for the call's lifetime. Null starts
    /// the store empty (T-13).
    store_initial: ?[]const u8 = null,
    /// This eval's store: the injected map plus the script's buffered
    /// writes, which reach the session only after the script succeeds.
    store: store_mod.Store,
    text_buf: std.ArrayList(u8) = .empty,
    /// End offset in `text_buf` after each text() call that appended bytes.
    text_item_ends: std.ArrayList(usize) = .empty,
    console_buf: std.ArrayList(u8) = .empty,
    /// Bytes the capture cap dropped from each stream during the current
    /// eval. Reset with the buffers at eval start; reported on Result and
    /// PartialOutput so neither the model nor a failure body loses them.
    text_dropped_bytes: usize = 0,
    console_dropped_bytes: usize = 0,

    pub fn init(allocator: Allocator, options: Options) Host {
        return .{ .allocator = allocator, .options = options, .store = store_mod.Store.init(allocator) };
    }

    pub fn deinit(self: *Host) void {
        self.clearDiscoveryIndex();
        if (self.context) |ctx| {
            c.JS_FreeContext(ctx);
            self.context = null;
        }
        if (self.runtime) |rt| {
            c.JS_FreeRuntime(rt);
            self.runtime = null;
        }
        self.store.deinit();
        self.text_buf.deinit(self.allocator);
        self.text_item_ends.deinit(self.allocator);
        self.console_buf.deinit(self.allocator);
        if (self.last_script_error) |message| self.allocator.free(message);
        self.last_script_error = null;
    }

    /// Moves the captured text and console buffers to the caller and empties
    /// them, the same post-eval read the exception message uses. A second
    /// take yields empty slices, so deinit never double frees. On allocation
    /// failure the buffer stays behind for deinit and the slice is empty.
    pub fn takePartialOutput(self: *Host) PartialOutput {
        const text = self.text_buf.toOwnedSlice(self.allocator) catch "";
        const console = self.console_buf.toOwnedSlice(self.allocator) catch "";
        const text_item_ends = self.text_item_ends.toOwnedSlice(self.allocator) catch &.{};
        return .{
            .text = text,
            .console = console,
            .text_item_ends = text_item_ends,
            .text_dropped_bytes = self.text_dropped_bytes,
            .console_dropped_bytes = self.console_dropped_bytes,
            .capture_limit_bytes = self.options.output_buffer_bytes,
        };
    }

    /// The script-visible message of the last ScriptError, for the tool result.
    /// Borrowed view of the last script-visible exception text; owned by the
    /// host until the next eval or deinit, so callers must not free it.
    pub fn lastExceptionMessage(self: *const Host) ?[]const u8 {
        return self.last_script_error;
    }

    /// The stage that produced the last ScriptError. Read after
    /// lastExceptionMessage, especially when it is empty: the stage is
    /// what the model gets when the engine message is lost.
    pub fn lastExceptionStage(self: *const Host) ErrorStage {
        return self.last_error_stage;
    }

    pub fn runtimeCreated(self: Host) bool {
        return self.runtime != null;
    }

    /// True when the last eval stopped because the cancel flag was set.
    pub fn cancelled(self: Host) bool {
        return self.cancelled_flag;
    }

    pub fn setToolBackend(self: *Host, backend: bindings.Backend) void {
        self.tool_backend = backend;
    }

    pub fn setToolSchemas(self: *Host, schemas: []const bindings.ToolSchema) void {
        self.tool_schemas = schemas;
        self.clearDiscoveryIndex();
        if (schemas.len == 0) return;
        self.discovery_index = discovery.build(self.allocator, schemas) catch null;
    }

    fn clearDiscoveryIndex(self: *Host) void {
        if (self.discovery_index) |index| {
            index.deinit(self.allocator);
            self.discovery_index = null;
        }
    }

    pub fn setToolFace(self: *Host, face: []const bindings.Tool) void {
        self.tool_face = face;
    }

    fn cancelRequested(self: Host) bool {
        const flag = self.cancel_flag orelse return self.cancelled_flag;
        return flag.load(.seq_cst);
    }

    /// This eval's buffered store writes as one codemode_store body, or
    /// null when the script wrote nothing. The caller owns the result; a
    /// failed eval's writes are never flushed (T-13).
    pub fn storeWritesJson(self: *Host, allocator: Allocator) error{OutOfMemory}!?[]u8 {
        // The allocating writer's WriteFailed is always an allocation failure.
        return self.store.writesJson(allocator) catch return error.OutOfMemory;
    }

    pub fn eval(self: *Host, script: []const u8) (EvalError || Allocator.Error)!Result {
        try self.ensureRuntime();
        const ctx = self.context.?;

        try self.store.reset(self.store_initial);
        self.text_buf.clearRetainingCapacity();
        self.text_item_ends.clearRetainingCapacity();
        self.console_buf.clearRetainingCapacity();
        self.text_dropped_bytes = 0;
        self.console_dropped_bytes = 0;
        self.timed_out = false;
        self.grace_deadline_ms = 0;
        self.cancelled_flag = false;
        self.nested_result_seen = false;
        if (self.last_script_error) |message| {
            self.allocator.free(message);
            self.last_script_error = null;
        }
        self.last_error_stage = .runtime;
        self.current_script = script;
        const timeout_ms: i64 = std.math.cast(i64, self.options.timeout_ms) orelse std.math.maxInt(i64);
        self.deadline_ms = io_mod.milliTimestamp() +| timeout_ms;
        const source = try self.allocator.dupeSentinel(u8, script, 0);
        defer self.allocator.free(source);
        // Global mode with the async flag: the script keeps its completion
        // value as the result, and the top-level await the tool contract
        // advertises works; eval returns a promise the drain below settles.
        const value = c.JS_Eval(ctx, source.ptr, script.len, "codemode.js", c.JS_EVAL_TYPE_GLOBAL | c.JS_EVAL_FLAG_ASYNC);
        defer c.JS_FreeValue(ctx, value);
        if (c.JS_IsException(value)) {
            // A synchronous eval exception before the promise exists is a
            // parse failure: the script never ran.
            self.last_error_stage = .compile;
            return self.takeExceptionError(ctx);
        }
        // Drain the microtask queue while the eval promise is pending, up
        // to the deadline or a cancel. A top-level throw rejects the
        // promise; quickjs-ng's JS_PromiseResult returns the reason as a
        // plain value (not a JS exception), so the rejected state drives
        // the error mapping, not JS_IsException.
        while (true) {
            if (c.JS_PromiseState(ctx, value) != c.JS_PROMISE_PENDING) break;
            if (self.cancelRequested()) return error.Cancelled;
            var job_ctx: ?*c.JSContext = null;
            const pending = c.JS_ExecutePendingJob(self.runtime.?, &job_ctx);
            const now = io_mod.milliTimestamp();
            if (pending == 0) {
                // The eval promise is pending and no job can run, so nothing
                // in the sandbox can settle it: there are no timers, I/O, or
                // asynchronous tool calls. A script past its deadline timed
                // out; one inside its budget stalled. Reporting the stall as
                // a timeout would claim a 30-second budget was spent in 0ms.
                if (now >= self.deadline_ms) {
                    self.timed_out = true;
                    return error.Timeout;
                }
                return error.Stalled;
            }
            if (self.grace_deadline_ms > 0) {
                if (now >= self.grace_deadline_ms) {
                    self.timed_out = true;
                    return error.Timeout;
                }
            } else if (now >= self.deadline_ms) {
                // Deadline reached with jobs still pending: open the grace
                // window so already-queued work can settle (ISSUE-33). Do not
                // set timed_out here; a grace rejection must stay ScriptError.
                self.grace_deadline_ms = now + drain_grace_ms;
            }
        }
        const settled = c.JS_PromiseResult(ctx, value);
        defer c.JS_FreeValue(ctx, settled);
        if (c.JS_PromiseState(ctx, value) == c.JS_PROMISE_REJECTED) {
            if (self.cancelRequested()) return error.Cancelled;
            if (self.timed_out) return error.Timeout;
            if (isOutOfMemory(self, ctx, settled)) return error.MemoryLimit;
            self.captureExceptionMessage(ctx, settled);
            return error.ScriptError;
        }
        // With the async flag the engine wraps the program's completion
        // value in a fresh {value: ...} object before resolving the eval
        // promise (js_parse_program emits OP_object/OP_put_field for
        // JS_FUNC_ASYNC), so unwrap it to recover the script result.
        var current = if (c.JS_VALUE_GET_TAG(settled) == c.JS_TAG_OBJECT)
            c.JS_GetPropertyStr(ctx, settled, "value")
        else
            settled;
        var current_owned = c.JS_VALUE_GET_TAG(settled) == c.JS_TAG_OBJECT;
        defer if (current_owned) c.JS_FreeValue(ctx, current);

        // A script that ends by returning its own promise - main() or an
        // async IIFE the script did not await - leaves that inner promise as
        // the completion value. Drain it like the eval promise: without
        // this the model sees "{}", the JSON of a promise object. The
        // {value: ...} wrapper is an eval-only artifact, so a resolved
        // inner value passes through unchanged.
        while (c.JS_PromiseState(ctx, current) != c.JS_PROMISE_NOT_A_PROMISE) {
            while (c.JS_PromiseState(ctx, current) == c.JS_PROMISE_PENDING) {
                if (self.cancelRequested()) return error.Cancelled;
                var job_ctx: ?*c.JSContext = null;
                const pending = c.JS_ExecutePendingJob(self.runtime.?, &job_ctx);
                const now = io_mod.milliTimestamp();
                if (pending == 0) {
                    // Same rule as the eval drain: no job and a pending
                    // promise means the script can never settle. A script
                    // past its deadline timed out; otherwise it stalled.
                    if (now >= self.deadline_ms) {
                        self.timed_out = true;
                        return error.Timeout;
                    }
                    return error.Stalled;
                }
                if (self.grace_deadline_ms > 0) {
                    if (now >= self.grace_deadline_ms) {
                        self.timed_out = true;
                        return error.Timeout;
                    }
                } else if (now >= self.deadline_ms) {
                    self.grace_deadline_ms = now + drain_grace_ms;
                }
            }
            const inner = c.JS_PromiseResult(ctx, current);
            if (c.JS_PromiseState(ctx, current) == c.JS_PROMISE_REJECTED) {
                if (self.cancelRequested()) {
                    c.JS_FreeValue(ctx, inner);
                    return error.Cancelled;
                }
                if (self.timed_out) {
                    c.JS_FreeValue(ctx, inner);
                    return error.Timeout;
                }
                if (isOutOfMemory(self, ctx, inner)) {
                    return error.MemoryLimit;
                }
                self.captureExceptionMessage(ctx, inner);
                c.JS_FreeValue(ctx, inner);
                return error.ScriptError;
            }
            if (current_owned) c.JS_FreeValue(ctx, current);
            current = inner;
            current_owned = true;
        }

        // A budget death marked during a nested call (or an exhausted grace)
        // is authoritative: a script cannot settle success past its budget.
        // Only finalization of work that completed within budget may succeed,
        // which is exactly the ISSUE-33 grace case (timed_out stays unset).
        if (self.timed_out) return error.Timeout;
        const rendered = try self.stringify(ctx, current);
        errdefer self.allocator.free(rendered);
        const text = try self.text_buf.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(text);
        const text_item_ends = try self.text_item_ends.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(text_item_ends);
        const console = try self.console_buf.toOwnedSlice(self.allocator);

        return .{
            .value = rendered,
            .text = text,
            .console = console,
            .text_dropped_bytes = self.text_dropped_bytes,
            .console_dropped_bytes = self.console_dropped_bytes,
            .capture_limit_bytes = self.options.output_buffer_bytes,
            .text_item_ends = text_item_ends,
            .allocator = self.allocator,
        };
    }

    fn ensureRuntime(self: *Host) (EvalError || Allocator.Error)!void {
        if (self.runtime != null) return;

        const rt = c.JS_NewRuntime() orelse return error.RuntimeInitFailed;
        errdefer c.JS_FreeRuntime(rt);
        c.JS_SetMemoryLimit(rt, self.options.memory_limit_bytes);

        const ctx = c.JS_NewContext(rt) orelse return error.ContextInitFailed;
        errdefer c.JS_FreeContext(ctx);
        c.JS_SetContextOpaque(ctx, self);

        try installBindings(ctx, self.tool_face);
        // The interrupt handler is installed after the bindings: the shim
        // install below evaluates JS while deadline_ms is still 0, and a
        // handler would see every check as past the deadline.
        c.JS_SetInterruptHandler(rt, interruptHandler, self);

        self.runtime = rt;
        self.context = ctx;
    }

    fn installBindings(ctx: *c.JSContext, face: []const bindings.Tool) EvalError!void {
        const global = c.JS_GetGlobalObject(ctx);
        defer c.JS_FreeValue(ctx, global);

        const text_fn = c.JS_NewCFunction(ctx, textCallback, "text", 1);
        if (c.JS_IsException(text_fn)) return error.BindingFailed;
        if (c.JS_SetPropertyStr(ctx, global, "text", text_fn) < 0) return error.BindingFailed;

        // store/load are unconditional globals like text: the store is
        // session state, not a tool, so no face or admission applies (T-13).
        const store_fn = c.JS_NewCFunction(ctx, storeCallback, "store", 2);
        if (c.JS_IsException(store_fn)) return error.BindingFailed;
        if (c.JS_SetPropertyStr(ctx, global, "store", store_fn) < 0) return error.BindingFailed;
        const load_fn = c.JS_NewCFunction(ctx, loadCallback, "load", 1);
        if (c.JS_IsException(load_fn)) return error.BindingFailed;
        if (c.JS_SetPropertyStr(ctx, global, "load", load_fn) < 0) return error.BindingFailed;

        const console_obj = c.JS_NewObject(ctx);
        if (c.JS_IsException(console_obj)) return error.BindingFailed;
        // Every level writes one line to the same console stream with the
        // same capture cap: the model reads one block regardless of method,
        // and a script using console.warn is not silently dropping output.
        const console_levels = [_][:0]const u8{ "log", "info", "warn", "error", "debug" };
        for (console_levels) |level| {
            const level_fn = c.JS_NewCFunction(ctx, consoleLogCallback, level.ptr, 1);
            if (c.JS_IsException(level_fn)) {
                c.JS_FreeValue(ctx, console_obj);
                return error.BindingFailed;
            }
            if (c.JS_SetPropertyStr(ctx, console_obj, level.ptr, level_fn) < 0) {
                c.JS_FreeValue(ctx, console_obj);
                return error.BindingFailed;
            }
        }
        if (c.JS_SetPropertyStr(ctx, global, "console", console_obj) < 0) return error.BindingFailed;

        // searchTools and describeTool are unconditional globals: the
        // discovery layer covers the whole injected face, listed or not,
        // and both are read-only projections of tool_schemas. They never
        // touch the whitelist or the tools object.
        const search_fn = c.JS_NewCFunction(ctx, searchToolsCallback, "searchTools", 1);
        if (c.JS_IsException(search_fn)) return error.BindingFailed;
        if (c.JS_SetPropertyStr(ctx, global, "searchTools", search_fn) < 0) return error.BindingFailed;
        const describe_fn = c.JS_NewCFunction(ctx, describeToolCallback, "describeTool", 1);
        if (c.JS_IsException(describe_fn)) return error.BindingFailed;
        if (c.JS_SetPropertyStr(ctx, global, "describeTool", describe_fn) < 0) return error.BindingFailed;

        const tools_obj = c.JS_NewObject(ctx);
        if (c.JS_IsException(tools_obj)) return error.BindingFailed;
        const list_fn = c.JS_NewCFunction(ctx, toolsListCallback, "list", 0);
        if (c.JS_IsException(list_fn)) {
            c.JS_FreeValue(ctx, tools_obj);
            return error.BindingFailed;
        }
        if (c.JS_SetPropertyStr(ctx, tools_obj, "list", list_fn) < 0) {
            c.JS_FreeValue(ctx, tools_obj);
            return error.BindingFailed;
        }
        const call_fn = c.JS_NewCFunction(ctx, toolsCallCallback, "__codemode_native_call", 3);
        if (c.JS_IsException(call_fn)) {
            c.JS_FreeValue(ctx, tools_obj);
            return error.BindingFailed;
        }
        if (c.JS_SetPropertyStr(ctx, tools_obj, "__codemode_native_call", call_fn) < 0) {
            c.JS_FreeValue(ctx, tools_obj);
            return error.BindingFailed;
        }
        // The visible tools.call is a shim that captures the script line the
        // call was made from and forwards it to the native entry. Line
        // numbers travel in a separate argument, never inside the review
        // origin or the call id. The shim reads the global tools object, so
        // it must be installed on the global first.
        if (c.JS_SetPropertyStr(ctx, global, "tools", tools_obj) < 0) {
            c.JS_FreeValue(ctx, tools_obj);
            return error.BindingFailed;
        }
        if (installCallShim(ctx, tools_obj, face) != 0) return error.BindingFailed;
    }

    /// Evaluates the tools.call shim against `tools_obj` and returns 0 on
    /// success. The shim throws from inside itself to read Error.stack, skips
    /// its own frames, and takes the first user-script frame's line number.
    fn installCallShim(ctx: *c.JSContext, tools_obj: c.JSValue, face: []const bindings.Tool) c_int {
        // The shim installs one named function per tool on the selected face.
        // The names come from the face rather than tools.list(): a tool stays
        // callable through tools.call even when the bridge has not injected
        // its schema, so its named function must exist too (see the "named
        // functions exist for every whitelisted tool" test in
        // bindings_tests.zig).
        //
        // Why the names are injected at runtime instead of as a compile-time
        // literal: two faces now exist and the binary selects one per eval at
        // runtime, so a single literal cannot describe both. Building the
        // array here keeps QuickJS owning its own copies of the names, so no
        // Zig slice outlives this call and no string is concatenated.
        //
        // This shim only decides which names the script can write down. It is
        // not an authorization point: toolsCallCallback checks the same face
        // after the interrupt and deadline checks, and the only execution
        // path past it is the bridge's nested admission, which resolves
        // against the full built-in registry on every call. Adding a name
        // here never makes a call review-free.
        const whitelist = c.JS_NewArray(ctx);
        if (c.JS_IsException(whitelist)) return -1;
        for (face, 0..) |tool, index| {
            const tool_name = c.JS_NewStringLen(ctx, tool.name.ptr, tool.name.len);
            if (c.JS_IsException(tool_name)) {
                c.JS_FreeValue(ctx, whitelist);
                return -1;
            }
            // JS_SetPropertyUint32 consumes tool_name whether it succeeds or
            // fails (quickjs.c JS_SetPropertyValue and add_fast_array_element, via JS_SetPropertyUint32), so the failure
            // branch frees only the array it still owns.
            if (c.JS_SetPropertyUint32(ctx, whitelist, @intCast(index), tool_name) < 0) {
                c.JS_FreeValue(ctx, whitelist);
                return -1;
            }
        }
        // JS_SetPropertyStr consumes whitelist on both outcomes, so a failed
        // write leaves nothing to free here.
        if (c.JS_SetPropertyStr(ctx, tools_obj, "__codemode_whitelist", whitelist) < 0) {
            return -1;
        }
        const shim =
            \\(function (tools, native, whitelist) {
            \\    "use strict";
            \\    // The engine's stack text is the only caller-position source QuickJS
            \\    // offers. A new Error is cheaper than a thrown TypeError and leaves
            \\    // the exception machinery alone; a changed stack format leaves line
            \\    // empty, and every hint degrades to its generic form.
            \\    function callerLine() {
            \\        var frames = String(new Error().stack || "").split("\n");
            \\        for (var i = 0; i < frames.length; i++) {
            \\            if (frames[i].indexOf("codemode-shim") >= 0) continue;
            \\            var m = frames[i].match(/:(\d+)(?::\d+)?\)?\s*$/);
            \\            if (m) return m[1];
            \\        }
            \\        return "";
            \\    }
            \\    function call(name, args) {
            \\        var line = callerLine();
            \\        return native(name, args, line);
            \\    }
            \\    tools.call = call;
            \\    for (var i = 0; i < whitelist.length; i++) {
            \\        (function (name) {
            \\            if (name === "call" || name === "list") return;
            \\            tools[name] = function (args) { return call(name, args); };
            \\        })(whitelist[i]);
            \\    }
            \\})(tools, tools.__codemode_native_call, tools.__codemode_whitelist)
        ;
        const script_len: usize = shim.len;
        const result = c.JS_Eval(
            ctx,
            shim.ptr,
            script_len,
            "codemode-shim",
            c.JS_EVAL_TYPE_GLOBAL,
        );
        if (c.JS_IsException(result)) {
            c.JS_FreeValue(ctx, result);
            return -1;
        }
        c.JS_FreeValue(ctx, result);
        // Drop the native entry so scripts cannot bypass the line capture.
        const native_atom = c.JS_NewAtomLen(ctx, "__codemode_native_call", "__codemode_native_call".len);
        if (native_atom == c.JS_ATOM_NULL) return -1;
        defer c.JS_FreeAtom(ctx, native_atom);
        if (c.JS_DeleteProperty(ctx, tools_obj, native_atom, 0) < 0) return -1;
        return 0;
    }

    /// Renders a completion value for the tool result: objects come out as
    /// JSON so the model can read a nested tool result without calling
    /// JSON.stringify itself. Serialization that fails, such as a circular
    /// reference, clears the pending exception and falls back to the plain
    /// string form so the engine stays healthy for later evals.
    fn stringify(self: *Host, ctx: *c.JSContext, value: c.JSValueConst) (EvalError || Allocator.Error)![]u8 {
        var len: usize = 0;
        const ptr = renderCValue(self, ctx, value, &len) orelse return self.takeExceptionError(ctx);
        defer c.JS_FreeCString(ctx, ptr);
        return self.allocator.dupe(u8, ptr[0..len]);
    }

    fn takeExceptionError(self: *Host, ctx: *c.JSContext) EvalError {
        const exception = c.JS_GetException(ctx);
        defer c.JS_FreeValue(ctx, exception);
        if (self.cancelled_flag) return error.Cancelled;
        if (self.timed_out) return error.Timeout;
        if (isOutOfMemory(self, ctx, exception)) return error.MemoryLimit;
        self.captureExceptionMessage(ctx, exception);
        return error.ScriptError;
    }

    /// Keeps the script-visible exception text for the tool result; a bare
    /// ScriptError name gives the model nothing to correct. Common engine
    /// mistakes get one appended line naming the fix (ISSUE-25), and
    /// parse errors carry the failing line and column when the engine
    /// reports them.
    fn captureExceptionMessage(self: *Host, ctx: *c.JSContext, exception: c.JSValue) void {
        if (self.last_script_error) |old_message| self.allocator.free(old_message);
        self.last_script_error = null;
        var len: usize = 0;
        const ptr = c.JS_ToCStringLen(ctx, &len, exception) orelse return;
        defer c.JS_FreeCString(ctx, ptr);
        const stack = exceptionStack(self, ctx, exception);
        defer if (stack) |bytes| self.allocator.free(bytes);
        const name = exceptionField(self, ctx, exception, "name");
        defer if (name) |bytes| self.allocator.free(bytes);
        const message = exceptionField(self, ctx, exception, "message");
        defer if (message) |bytes| self.allocator.free(bytes);
        self.last_script_error = annotatedExceptionMessage(self.allocator, ptr[0..len], name orelse "", message orelse "", stack orelse "", self.current_script, self.nested_result_seen, self.tool_face) catch null;
    }
};

/// The exception's own stack text, copied onto the host allocator, or
/// null when the exception is a primitive or the copy cannot allocate.
fn exceptionStack(self: *Host, ctx: *c.JSContext, exception: c.JSValue) ?[]u8 {
    const stack_value = c.JS_GetPropertyStr(ctx, exception, "stack");
    defer c.JS_FreeValue(ctx, stack_value);
    var len: usize = 0;
    const ptr = c.JS_ToCStringLen(ctx, &len, stack_value) orelse return null;
    defer c.JS_FreeCString(ctx, ptr);
    return self.allocator.dupe(u8, ptr[0..len]) catch null;
}

/// One string property of an exception (`name`, `message`), copied onto the
/// host allocator. Primitive throws have no such property, so both read as
/// empty and every classification falls back to the message text alone.
fn exceptionField(self: *Host, ctx: *c.JSContext, exception: c.JSValue, field: []const u8) ?[]u8 {
    if (!c.JS_IsObject(exception)) return null;
    const atom = c.JS_NewAtomLen(ctx, field.ptr, field.len);
    if (atom == c.JS_ATOM_NULL) return null;
    defer c.JS_FreeAtom(ctx, atom);
    const value = c.JS_GetProperty(ctx, exception, atom);
    defer c.JS_FreeValue(ctx, value);
    var len: usize = 0;
    const ptr = c.JS_ToCStringLen(ctx, &len, value) orelse return null;
    defer c.JS_FreeCString(ctx, ptr);
    return self.allocator.dupe(u8, ptr[0..len]) catch null;
}

/// The "line:column" the engine blamed, read from the first codemode.js
/// frame of the stack. Empty when the stack carries no position.
fn enginePosition(stack: []const u8) []const u8 {
    const marker = "codemode.js:";
    const at = std.mem.indexOf(u8, stack, marker) orelse return "";
    var rest = stack[at + marker.len ..];
    var len: usize = 0;
    while (len < rest.len and (std.ascii.isDigit(rest[len]) or rest[len] == ':')) len += 1;
    rest = rest[0..len];
    // Drop a trailing colon when the engine gave only a line.
    if (rest.len > 0 and rest[rest.len - 1] == ':') rest = rest[0 .. rest.len - 1];
    return rest;
}

/// The script line the engine blamed, read from enginePosition's "line:col".
/// Empty when the stack carries no usable position, so the ISSUE-43 line
/// scans degrade to the generic hint instead of guessing.
fn failingLine(script: []const u8, stack: []const u8) []const u8 {
    const position = enginePosition(stack);
    var line_no: usize = 0;
    for (position) |ch| {
        if (!std.ascii.isDigit(ch)) break;
        line_no = line_no * 10 + (ch - '0');
    }
    if (line_no == 0 or line_no > script.len) return "";
    var start: usize = 0;
    var line: usize = 1;
    while (line < line_no) : (line += 1) {
        const nl = std.mem.findScalar(u8, script[start..], '\n') orelse return "";
        start += nl + 1;
    }
    const len = std.mem.findScalar(u8, script[start..], '\n') orelse script.len - start;
    return script[start .. start + len];
}

/// Composes the model-visible exception text: the engine's own message
/// plus, for the mistake classes ISSUE-25 catalogued, one line naming the
/// correction. Everything else keeps its text untouched.
/// ISSUE-39/43 shared hint: one sentence covers both the string shape and
/// the synchronous (no .then) shape of a nested tool result.
const synchronous_result_hint = "tool results are synchronous JSON strings, not promises; use JSON.parse(r) first";

fn annotatedExceptionMessage(
    alloc: Allocator,
    base: []const u8,
    name: []const u8,
    message: []const u8,
    stack: []const u8,
    script: []const u8,
    nested_result_seen: bool,
    face: []const bindings.Tool,
) ![]u8 {
    // No module loader is installed for the sandbox: dynamic import() rejects
    // with the engine's module text, and import.meta is module-only syntax.
    // Name the rule, so a model stops guessing at a path or a package name.
    if (std.mem.find(u8, message, "could not load module") != null or
        std.mem.find(u8, message, "import.meta only valid in module code") != null)
    {
        return alloc.print(
            "{s}. QuickJS sandbox: no module loader; import()/require load nothing. Reach the outside through tools.call(\"name\", args) or tools.<name>(args)",
            .{base},
        );
    }
    if (std.mem.eql(u8, name, "SyntaxError")) {
        const position = enginePosition(stack);
        // ISSUE-31 A: a residual JSON escape (backslash-quote at code token
        // level) is the dominant compile failure. The scan only runs after a
        // SyntaxError, so a legal escaped string literal that compiles never
        // reaches it. One directed line names the fix.
        const escape_leak = std.mem.find(u8, script, "\\\"") != null;
        if (std.mem.indexOf(u8, base, "return not in a function") != null) {
            if (position.len > 0) return alloc.print(
                "{s} (codemode.js:{s}). top-level return is not allowed; use text() or make the last expression the result",
                .{ base, position },
            );
            return alloc.print(
                "{s}. top-level return is not allowed; use text() or make the last expression the result",
                .{base},
            );
        }
        const escape_hint = " JSON escape leak: the script still contains backslash-quote; write \" directly instead of escaping quotes.";
        if (position.len > 0) {
            if (escape_leak) return alloc.print("{s} (codemode.js:{s}).{s}", .{ base, position, escape_hint });
            return alloc.print("{s} (codemode.js:{s})", .{ base, position });
        }
        if (escape_leak) return alloc.print("{s}.{s}", .{ base, escape_hint });
        return alloc.dupe(u8, base);
    }
    if (std.mem.eql(u8, name, "ReferenceError") and
        std.mem.endsWith(u8, message, " is not defined"))
    {
        return alloc.print(
            "{s}. QuickJS sandbox: no Node.js APIs (require, setTimeout, process); tools go through tools.call(\"name\", args) or tools.<name>(args)",
            .{base},
        );
    }
    if (std.mem.eql(u8, name, "TypeError") and std.mem.eql(u8, message, "not a function")) {
        const line = failingLine(script, stack);
        // ISSUE-43: a global written as tools.X gets the directed line; the
        // generic tools.call advice would send it to an unknown tool. The
        // face guard keeps a real same-named tool on the generic path.
        const misprefixed = [_]struct { needle: []const u8, global: []const u8 }{
            .{ .needle = "tools.searchTools", .global = "searchTools" },
            .{ .needle = "tools.describeTool", .global = "describeTool" },
            .{ .needle = "tools.text", .global = "text" },
            .{ .needle = "tools.store", .global = "store" },
            .{ .needle = "tools.load", .global = "load" },
        };
        for (misprefixed) |entry| {
            var rest = line;
            while (std.mem.find(u8, rest, entry.needle)) |at| {
                const after = at + entry.needle.len;
                const boundary_ok = after >= rest.len or
                    !(std.ascii.isAlphanumeric(rest[after]) or rest[after] == '_' or rest[after] == '$');
                if (boundary_ok and bindings.findIn(face, entry.global) == null) {
                    return alloc.print(
                        "{s}. {s} is a global function; call it without the tools. prefix",
                        .{ base, entry.global },
                    );
                }
                rest = rest[after..];
            }
        }
        // ISSUE-43: .then/.catch on a synchronous nested result shares the
        // ISSUE-39 string-shape hint.
        if (nested_result_seen and
            (std.mem.find(u8, line, ".then") != null or std.mem.find(u8, line, ".catch") != null))
        {
            return alloc.print("{s}. {s}", .{ base, synchronous_result_hint });
        }
        return alloc.print(
            "{s}. if the callee was a tool, use tools.call(\"name\", args); tools.list() names the callable tools",
            .{base},
        );
    }
    // ISSUE-39: reading a field on a nested result (a JSON string) fails
    // with "of undefined"; the flag keeps ordinary undefined bugs quiet.
    if (nested_result_seen and
        std.mem.eql(u8, name, "TypeError") and
        std.mem.startsWith(u8, message, "cannot read property '") and
        std.mem.endsWith(u8, message, " of undefined"))
    {
        return alloc.print("{s}. {s}", .{ base, synchronous_result_hint });
    }
    return alloc.dupe(u8, base);
}

fn interruptHandler(_: ?*c.JSContext, opaque_ptr: ?*anyopaque) callconv(.c) c_int {
    const host: *Host = @ptrCast(@alignCast(opaque_ptr orelse return 0));
    // A zero deadline means no eval is in flight (bindings still installing);
    // only the cancel source may interrupt then.
    if (host.deadline_ms != 0) {
        const now = io_mod.milliTimestamp();
        const effective = if (host.grace_deadline_ms > 0)
            host.grace_deadline_ms
        else
            host.deadline_ms + drain_grace_ms;
        if (now >= effective) {
            host.timed_out = true;
            return 1;
        }
    }
    // The cancel flag is the same atomic the worker path sets, so Escape and
    // every other cancel route stop the script through one source.
    if (host.cancel_flag) |flag| {
        if (flag.load(.seq_cst)) {
            host.cancelled_flag = true;
            return 1;
        }
    }
    return 0;
}

fn textCallback(ctx: ?*c.JSContext, _: c.JSValue, argc: c_int, argv: [*c]c.JSValue) callconv(.c) c.JSValue {
    const context = ctx orelse return js_exception;
    const host: *Host = @ptrCast(@alignCast(c.JS_GetContextOpaque(context) orelse return js_exception));
    if (argc > 0) {
        var len: usize = 0;
        const ptr = renderCValue(host, context, argv[0], &len) orelse return js_exception;
        defer c.JS_FreeCString(context, ptr);
        const before = host.text_buf.items.len;
        const complete = switch (appendCapped(host, &host.text_buf, &host.text_dropped_bytes, ptr[0..len])) {
            .complete => true,
            .truncated => false,
            .out_of_memory => return c.JS_ThrowOutOfMemory(context),
        };
        if (host.text_buf.items.len > before) {
            host.text_item_ends.append(host.allocator, host.text_buf.items.len) catch
                return c.JS_ThrowOutOfMemory(context);
        }
        if (!complete) return js_false;
    }
    return js_undefined;
}

/// pi's store hint, without image() which fx's sandbox does not inject.
const store_hint = "store() is for small state such as IDs or summaries. Keep large data in variables, or write it to a file with a tool.";

/// store(key, value) with pi's prelude semantics: the key must be a string,
/// undefined deletes, a value that is not JSON-serializable throws
/// TypeError, and the per-value and total caps throw RangeError. Writes
/// buffer in the host; the caller flushes them only after success (T-13).
fn storeCallback(ctx: ?*c.JSContext, _: c.JSValue, argc: c_int, argv: [*c]c.JSValue) callconv(.c) c.JSValue {
    const context = ctx orelse return js_exception;
    const host: *Host = @ptrCast(@alignCast(c.JS_GetContextOpaque(context) orelse return js_exception));
    if (argc < 1 or !c.JS_IsString(argv[0])) return c.JS_ThrowTypeError(context, "store() key must be a string");
    var key_len: usize = 0;
    const key_ptr = c.JS_ToCStringLen(context, &key_len, argv[0]) orelse return js_exception;
    defer c.JS_FreeCString(context, key_ptr);
    const key = key_ptr[0..key_len];
    const value = if (argc > 1) argv[1] else js_undefined;
    if (c.JS_IsUndefined(value)) {
        host.store.set(key, null) catch |err| return throwStoreError(context, argv[0], 0, err);
        return js_undefined;
    }
    // JS_JSONStringify is the real JSON implementation, so a script cannot
    // shadow it; circular references and BigInt throw, functions and symbols
    // stringify to undefined, exactly as pi's guarded stringify does.
    const json = c.JS_JSONStringify(context, value, js_undefined, js_undefined);
    if (c.JS_IsException(json)) {
        const pending = c.JS_GetException(context);
        defer c.JS_FreeValue(context, pending);
        if (isOutOfMemory(host, context, pending)) return c.JS_ThrowOutOfMemory(context);
        return throwNotSerializable(context, argv[0], pending);
    }
    defer c.JS_FreeValue(context, json);
    if (c.JS_IsUndefined(json)) return throwNotSerializable(context, argv[0], null);
    var json_len: usize = 0;
    const json_ptr = c.JS_ToCStringLen(context, &json_len, json) orelse return js_exception;
    defer c.JS_FreeCString(context, json_ptr);
    host.store.set(key, json_ptr[0..json_len]) catch |err| return throwStoreError(context, argv[0], json_len, err);
    return js_undefined;
}

/// load(key): the stored JSON parsed fresh, or undefined for a missing key.
fn loadCallback(ctx: ?*c.JSContext, _: c.JSValue, argc: c_int, argv: [*c]c.JSValue) callconv(.c) c.JSValue {
    const context = ctx orelse return js_exception;
    const host: *Host = @ptrCast(@alignCast(c.JS_GetContextOpaque(context) orelse return js_exception));
    if (argc < 1 or !c.JS_IsString(argv[0])) return c.JS_ThrowTypeError(context, "load() key must be a string");
    var key_len: usize = 0;
    const key_ptr = c.JS_ToCStringLen(context, &key_len, argv[0]) orelse return js_exception;
    defer c.JS_FreeCString(context, key_ptr);
    const json = host.store.get(key_ptr[0..key_len]) orelse return js_undefined;
    // JS_ParseJSON requires a NUL-terminated buffer (see bridge.schemas).
    const terminated = host.allocator.dupeSentinel(u8, json, 0) catch return c.JS_ThrowOutOfMemory(context);
    defer host.allocator.free(terminated);
    return c.JS_ParseJSON(context, terminated.ptr, terminated.len, "<codemode store>");
}

/// pi's TypeError for a value JSON cannot carry, with the quoted key and,
/// when stringify threw, the engine's own reason.
fn throwNotSerializable(context: *c.JSContext, key_value: c.JSValue, exception: ?c.JSValue) c.JSValue {
    const quoted = c.JS_JSONStringify(context, key_value, js_undefined, js_undefined);
    if (c.JS_IsException(quoted)) return js_exception;
    defer c.JS_FreeValue(context, quoted);
    var quoted_len: usize = 0;
    const quoted_ptr = c.JS_ToCStringLen(context, &quoted_len, quoted) orelse return js_exception;
    defer c.JS_FreeCString(context, quoted_ptr);
    if (exception) |exc| {
        var msg_len: usize = 0;
        const msg_ptr = c.JS_ToCStringLen(context, &msg_len, exc) orelse return js_exception;
        defer c.JS_FreeCString(context, msg_ptr);
        return c.JS_ThrowTypeError(context, "store(%s) value is not JSON-serializable: %s", quoted_ptr, msg_ptr);
    }
    return c.JS_ThrowTypeError(context, "store(%s) value is not JSON-serializable", quoted_ptr);
}

/// pi's RangeErrors for the two caps, and the engine OOM unchanged so the
/// MemoryLimit classification survives.
fn throwStoreError(context: *c.JSContext, key_value: c.JSValue, json_len: usize, err: store_mod.Store.SetError) c.JSValue {
    if (err == error.OutOfMemory) return c.JS_ThrowOutOfMemory(context);
    const quoted = c.JS_JSONStringify(context, key_value, js_undefined, js_undefined);
    if (c.JS_IsException(quoted)) return js_exception;
    defer c.JS_FreeValue(context, quoted);
    var quoted_len: usize = 0;
    const quoted_ptr = c.JS_ToCStringLen(context, &quoted_len, quoted) orelse return js_exception;
    defer c.JS_FreeCString(context, quoted_ptr);
    if (err == error.ValueTooLarge) {
        return c.JS_ThrowRangeError(
            context,
            "store(%s) value has %d characters of JSON, more than the limit of %d. " ++ store_hint,
            quoted_ptr,
            @as(c_int, @intCast(json_len)),
            @as(c_int, store_mod.Store.max_value_chars),
        );
    }
    return c.JS_ThrowRangeError(
        context,
        "store is full: stored values would exceed %d characters of JSON. Delete keys with store(key, undefined). " ++ store_hint,
        @as(c_int, store_mod.Store.max_total_chars),
    );
}

/// Appends one console argument. An Error renders as its `Name: message`
/// text, which is what pi's console prints: JSON.stringify would report
/// "{}" and tell the model nothing about what threw. Every other value,
/// including an Error nested inside an object, renders as before.
fn appendConsoleValue(host: *Host, ctx: *c.JSContext, value: c.JSValueConst) ?AppendOutcome {
    if (c.JS_IsError(value)) {
        var len: usize = 0;
        // ToString on an Error is Error.prototype.toString: "Name: message".
        const ptr = c.JS_ToCStringLen(ctx, &len, value) orelse return null;
        defer c.JS_FreeCString(ctx, ptr);
        return appendCapped(host, &host.console_buf, &host.console_dropped_bytes, ptr[0..len]);
    }
    var len: usize = 0;
    const ptr = renderCValue(host, ctx, value, &len) orelse return null;
    defer c.JS_FreeCString(ctx, ptr);
    return appendCapped(host, &host.console_buf, &host.console_dropped_bytes, ptr[0..len]);
}

fn consoleLogCallback(ctx: ?*c.JSContext, _: c.JSValue, argc: c_int, argv: [*c]c.JSValue) callconv(.c) c.JSValue {
    const context = ctx orelse return js_exception;
    const host: *Host = @ptrCast(@alignCast(c.JS_GetContextOpaque(context) orelse return js_exception));
    var truncated = false;
    var index: c_int = 0;
    while (index < argc) : (index += 1) {
        if (index > 0) {
            switch (appendCapped(host, &host.console_buf, &host.console_dropped_bytes, " ")) {
                .complete => {},
                .truncated => truncated = true,
                .out_of_memory => return c.JS_ThrowOutOfMemory(context),
            }
        }
        const outcome = appendConsoleValue(host, context, argv[@intCast(index)]) orelse return js_exception;
        switch (outcome) {
            .complete => {},
            .truncated => truncated = true,
            .out_of_memory => return c.JS_ThrowOutOfMemory(context),
        }
    }
    switch (appendCapped(host, &host.console_buf, &host.console_dropped_bytes, "\n")) {
        .complete => {},
        .truncated => truncated = true,
        .out_of_memory => return c.JS_ThrowOutOfMemory(context),
    }
    return if (truncated) js_false else js_undefined;
}

/// Each entry is {name, description, parameters} where parameters is the
/// tool's inputSchema parsed into a real JS object, so scripts never call
/// JSON.parse on introspection data. The schema JSON itself is produced by
/// builtinFunctionSchemaJsonAlloc ({"type":"function",...,"inputSchema":{...}});
/// only description and inputSchema are borrowed from the parsed value, and
/// name comes from the ToolSchema entry, which carries the script-facing
/// whitelist name (run_command, not the registered shell). Ownership note:
/// every JSValue created here is owned by the array once stored; the errdefer
/// paths free the ones that never made it in.
fn toolsListCallback(ctx: ?*c.JSContext, _: c.JSValue, _: c_int, _: [*c]c.JSValue) callconv(.c) c.JSValue {
    const context = ctx orelse return js_exception;
    const host: *Host = @ptrCast(@alignCast(c.JS_GetContextOpaque(context) orelse return js_exception));
    const schemas = host.tool_schemas orelse &.{};

    const array = c.JS_NewArray(context);
    if (c.JS_IsException(array)) return array;
    for (schemas, 0..) |tool_schema, index| {
        if (appendListEntry(context, array, index, tool_schema) != 0) {
            c.JS_FreeValue(context, array);
            return js_exception;
        }
    }
    return array;
}

/// Parses one schema, extracts description and inputSchema, and returns
/// the {name, description, parameters, result} entry, or an exception value.
/// `result` appears only when the tool declares a shape out loud (see
/// results.zig); without it the call resolves to the tool's text output.
fn buildListEntry(context: *c.JSContext, tool_schema: bindings.ToolSchema) c.JSValue {
    const parsed = c.JS_ParseJSON(context, tool_schema.schema_json.ptr, tool_schema.schema_json.len, "<codemode schema>");
    if (c.JS_IsException(parsed)) return parsed;
    const description = c.JS_GetPropertyStr(context, parsed, "description");
    const input_schema = c.JS_GetPropertyStr(context, parsed, "inputSchema");
    // The parsed wrapper is dropped after its two properties move out.
    // A moved-out property is a plain string/object value, not a
    // reference into the wrapper, so freeing it here is safe.
    c.JS_FreeValue(context, parsed);
    if (c.JS_IsException(description) or c.JS_IsException(input_schema)) {
        c.JS_FreeValue(context, description);
        c.JS_FreeValue(context, input_schema);
        return js_exception;
    }

    const entry = c.JS_NewObject(context);
    if (c.JS_IsException(entry)) {
        c.JS_FreeValue(context, description);
        c.JS_FreeValue(context, input_schema);
        return entry;
    }
    const name = c.JS_NewStringLen(context, tool_schema.name.ptr, tool_schema.name.len);
    if (c.JS_IsException(name)) {
        c.JS_FreeValue(context, entry);
        c.JS_FreeValue(context, description);
        c.JS_FreeValue(context, input_schema);
        return name;
    }
    // From here each JS_SetPropertyStr failure frees every value not yet
    // stored, matching the cleanup pattern this callback has always used.
    if (c.JS_SetPropertyStr(context, entry, "name", name) < 0) {
        c.JS_FreeValue(context, entry);
        c.JS_FreeValue(context, description);
        c.JS_FreeValue(context, input_schema);
        return js_exception;
    }
    if (c.JS_SetPropertyStr(context, entry, "description", description) < 0) {
        c.JS_FreeValue(context, entry);
        c.JS_FreeValue(context, input_schema);
        return js_exception;
    }
    if (c.JS_SetPropertyStr(context, entry, "parameters", input_schema) < 0) {
        c.JS_FreeValue(context, entry);
        return js_exception;
    }
    // The result sentence is what a call resolves to. It rides beside the
    // input schema so a script reads the shape before writing the call,
    // instead of learning it from a failed parse.
    if (tool_schema.result) |result| {
        const result_value = c.JS_NewStringLen(context, result.ptr, result.len);
        if (c.JS_IsException(result_value)) {
            c.JS_FreeValue(context, entry);
            return result_value;
        }
        if (c.JS_SetPropertyStr(context, entry, "result", result_value) < 0) {
            c.JS_FreeValue(context, entry);
            return js_exception;
        }
    }
    return entry;
}

/// Stores one entry at position in the array. Returns 0 on success; on
/// failure every value it still owns is freed and -1 is returned, with
/// the array left for the caller to free.
fn appendListEntry(context: *c.JSContext, array: c.JSValue, position: usize, tool_schema: bindings.ToolSchema) c_int {
    const entry = buildListEntry(context, tool_schema);
    if (c.JS_IsException(entry)) return -1;
    // A failed array store leaves ownership of entry with the caller,
    // so it is freed here like every value the writes rejected.
    if (c.JS_SetPropertyUint32(context, array, @intCast(position), entry) < 0) {
        c.JS_FreeValue(context, entry);
        return -1;
    }
    return 0;
}

fn searchToolsCallback(ctx: ?*c.JSContext, _: c.JSValue, argc: c_int, argv: [*c]c.JSValue) callconv(.c) c.JSValue {
    const context = ctx orelse return js_exception;
    const host: *Host = @ptrCast(@alignCast(c.JS_GetContextOpaque(context) orelse return js_exception));
    if (argc < 1 or !c.JS_IsString(argv[0])) {
        return c.JS_ThrowTypeError(context, "searchTools requires a query string");
    }
    var limit: usize = discovery.default_search_limit;
    if (argc >= 2 and c.JS_IsObject(argv[1])) {
        const limit_value = c.JS_GetPropertyStr(context, argv[1], "limit");
        if (!c.JS_IsUndefined(limit_value)) {
            if (!c.JS_IsNumber(limit_value)) {
                c.JS_FreeValue(context, limit_value);
                return c.JS_ThrowTypeError(context, "searchTools limit must be a positive integer");
            }
            var as_float: f64 = 0;
            _ = c.JS_ToFloat64(context, &as_float, limit_value);
            // Shape first, then the cap: a positive integer over the cap is
            // a range error, and Infinity must report the shape message.
            // isFinite guards Infinity, which the cap comparison alone no
            // longer catches now that the messages are split.
            if (!std.math.isFinite(as_float) or as_float != @trunc(as_float) or as_float < 1.0) {
                c.JS_FreeValue(context, limit_value);
                return c.JS_ThrowTypeError(context, "searchTools limit must be a positive integer");
            }
            if (as_float > discovery.max_search_limit) {
                c.JS_FreeValue(context, limit_value);
                // QuickJS reads variadic arguments as int: pass c_int, not
                // the 64-bit constant.
                return c.JS_ThrowTypeError(context, "searchTools limit must not exceed %d", @as(c_int, @intCast(discovery.max_search_limit)));
            }
            limit = @intFromFloat(as_float);
        }
        c.JS_FreeValue(context, limit_value);
    }
    var query_len: usize = 0;
    const query_ptr = c.JS_ToCStringLen(context, &query_len, argv[0]) orelse return js_exception;
    defer c.JS_FreeCString(context, query_ptr);

    const index = host.discovery_index orelse {
        // No schemas injected: no tool can match any query. The empty
        // result keeps the global callable instead of throwing on a
        // surface that simply has nothing to search.
        return c.JS_NewArray(context);
    };
    const hits = index.search(host.allocator, query_ptr[0..query_len], limit) catch |err| switch (err) {
        error.OutOfMemory => return c.JS_ThrowOutOfMemory(context),
    };
    defer host.allocator.free(hits);

    const array = c.JS_NewArray(context);
    if (c.JS_IsException(array)) return array;
    for (hits, 0..) |hit, position| {
        const entry = c.JS_NewObject(context);
        if (c.JS_IsException(entry)) {
            c.JS_FreeValue(context, array);
            return entry;
        }
        const name = c.JS_NewStringLen(context, hit.name.ptr, hit.name.len);
        if (c.JS_IsException(name)) {
            c.JS_FreeValue(context, entry);
            c.JS_FreeValue(context, array);
            return name;
        }
        if (c.JS_SetPropertyStr(context, entry, "name", name) < 0) {
            c.JS_FreeValue(context, entry);
            c.JS_FreeValue(context, array);
            return js_exception;
        }
        const description = c.JS_NewStringLen(context, hit.description.ptr, hit.description.len);
        if (c.JS_IsException(description)) {
            c.JS_FreeValue(context, entry);
            c.JS_FreeValue(context, array);
            return description;
        }
        if (c.JS_SetPropertyStr(context, entry, "description", description) < 0) {
            c.JS_FreeValue(context, entry);
            c.JS_FreeValue(context, array);
            return js_exception;
        }
        if (c.JS_SetPropertyUint32(context, array, @intCast(position), entry) < 0) {
            c.JS_FreeValue(context, entry);
            c.JS_FreeValue(context, array);
            return js_exception;
        }
    }
    return array;
}

fn describeToolCallback(ctx: ?*c.JSContext, _: c.JSValue, argc: c_int, argv: [*c]c.JSValue) callconv(.c) c.JSValue {
    const context = ctx orelse return js_exception;
    const host: *Host = @ptrCast(@alignCast(c.JS_GetContextOpaque(context) orelse return js_exception));
    if (argc < 1 or !c.JS_IsString(argv[0])) {
        return c.JS_ThrowTypeError(context, "describeTool requires a tool name string");
    }
    var name_len: usize = 0;
    const name_ptr = c.JS_ToCStringLen(context, &name_len, argv[0]) orelse return js_exception;
    defer c.JS_FreeCString(context, name_ptr);
    const name = name_ptr[0..name_len];

    const schemas = host.tool_schemas orelse &.{};
    var found: ?bindings.ToolSchema = null;
    for (schemas) |tool_schema| {
        if (std.mem.eql(u8, tool_schema.name, name)) {
            found = tool_schema;
            break;
        }
    }
    // The lookup covers the whole injected face, so every callable tool
    // describes fully.
    const tool_schema = found orelse return throwUnknownTool(context, host, name);
    return buildListEntry(context, tool_schema);
}

/// Throws the unknown-name TypeError with up to five did-you-mean
/// candidates and a searchTools pointer. Degrades to a plain message
/// when the suggestion build cannot allocate.
fn throwUnknownTool(context: *c.JSContext, host: *Host, name: []const u8) c.JSValue {
    var message = std.ArrayList(u8).empty;
    defer message.deinit(host.allocator);
    message.appendSlice(host.allocator, "unknown codemode tool: ") catch {};
    message.appendSlice(host.allocator, name) catch {};
    var candidates: []const []const u8 = &.{};
    if (host.discovery_index) |index| {
        candidates = index.suggest(host.allocator, name, discovery.max_describe_candidates) catch &.{};
    }
    defer if (candidates.len > 0) host.allocator.free(candidates);
    var listed_any = false;
    for (candidates) |candidate| {
        if (!listed_any) {
            message.appendSlice(host.allocator, ". did you mean: ") catch break;
            listed_any = true;
        } else {
            message.appendSlice(host.allocator, ", ") catch break;
        }
        message.appendSlice(host.allocator, candidate) catch break;
    }
    if (listed_any) message.appendSlice(host.allocator, "?") catch {};
    message.appendSlice(host.allocator, ". use searchTools(\"") catch {};
    message.appendSlice(host.allocator, name) catch {};
    message.appendSlice(host.allocator, "\") to discover tools") catch {};
    const sentinel = host.allocator.allocSentinel(u8, message.items.len, 0) catch {
        return c.JS_ThrowTypeError(context, "unknown codemode tool");
    };
    @memcpy(sentinel[0..message.items.len], message.items);
    defer host.allocator.free(sentinel);
    return c.JS_ThrowTypeError(context, "%s", sentinel.ptr);
}

fn toolsCallCallback(ctx: ?*c.JSContext, _: c.JSValue, argc: c_int, argv: [*c]c.JSValue) callconv(.c) c.JSValue {
    const context = ctx orelse return js_exception;
    const host: *Host = @ptrCast(@alignCast(c.JS_GetContextOpaque(context) orelse return js_exception));

    // A cancelled script must not start another tool call. The interrupt
    // handler covers code between calls; this covers the call entry itself.
    if (host.cancelRequested()) {
        host.cancelled_flag = true;
        return c.JS_ThrowPlainError(context, "codemode cancelled");
    }
    if (io_mod.milliTimestamp() >= host.deadline_ms) {
        host.timed_out = true;
        return c.JS_ThrowPlainError(context, "codemode timed out");
    }
    if (argc < 2) {
        return c.JS_ThrowTypeError(context, "tools.call requires a tool name and a JSON string");
    }

    var name_len: usize = 0;
    const name_ptr = c.JS_ToCStringLen(context, &name_len, argv[0]) orelse return js_exception;
    defer c.JS_FreeCString(context, name_ptr);
    const name = name_ptr[0..name_len];
    // The same suggestion path describeTool takes: an unknown name lists
    // the closest callable names and points at searchTools (ISSUE-25).
    const tool = bindings.findIn(host.tool_face, name) orelse
        return throwUnknownTool(context, host, name);

    // The schema shows an object argument; stringify objects here so the
    // model does not need to remember JSON.stringify for every call.
    // JS_JSONStringify uses the real JSON implementation, so a script
    // cannot shadow it, and the single defer owns the one held value.
    // A call with no argument at all reaches the tool as {}, so its own
    // field errors name the missing field instead of a JSON parse failure.
    const missing_args = c.JS_IsUndefined(argv[1]) or c.JS_IsNull(argv[1]);
    const empty_args = if (missing_args) c.JS_NewObject(context) else js_undefined;
    if (c.JS_IsException(empty_args)) return js_exception;
    defer if (missing_args) c.JS_FreeValue(context, empty_args);
    var args_value = if (missing_args) empty_args else argv[1];
    var args_from_object = false;
    if (c.JS_IsObject(args_value)) {
        args_value = c.JS_JSONStringify(context, args_value, js_undefined, js_undefined);
        if (c.JS_IsException(args_value)) return js_exception;
        args_from_object = true;
    }
    defer if (args_from_object) c.JS_FreeValue(context, args_value);
    var args_len: usize = 0;
    const args_ptr = c.JS_ToCStringLen(context, &args_len, args_value) orelse
        return js_exception;
    defer c.JS_FreeCString(context, args_ptr);

    const backend = host.tool_backend orelse {
        var message_buf: [256]u8 = undefined;
        const message: [:0]const u8 = std.mem.printSentinel(
            &message_buf,
            "codemode tool {s} has no backend",
            .{tool.name},
            0,
        ) catch "codemode tool has no backend";
        return c.JS_ThrowPlainError(context, "%s", message.ptr);
    };
    const result = backend.call(backend.ctx, host.allocator, tool, args_ptr[0..args_len]) catch |err| {
        // An argument rejection carries the field detail the bridge wrote
        // for exactly this call (ISSUE-24); other errors keep the plain
        // error-name form.
        var message_buf: [768]u8 = undefined;
        const detail: ?[]const u8 = if (err == error.InvalidToolArguments and backend.argument_error != null)
            backend.argument_error.?(backend.ctx)
        else
            null;
        const message: [:0]const u8 = if (detail) |text|
            std.mem.printSentinel(
                &message_buf,
                "codemode tool {s} failed: {s}: {s}",
                .{ tool.name, @errorName(err), text },
                0,
            ) catch std.mem.printSentinel(
                &message_buf,
                "codemode tool {s} failed: {s}",
                .{ tool.name, @errorName(err) },
                0,
            ) catch "codemode tool call failed"
        else
            std.mem.printSentinel(
                &message_buf,
                "codemode tool {s} failed: {s}",
                .{ tool.name, @errorName(err) },
                0,
            ) catch "codemode tool call failed";
        if (io_mod.milliTimestamp() >= host.deadline_ms) host.timed_out = true;
        return c.JS_ThrowPlainError(context, "%s", message.ptr);
    };
    if (io_mod.milliTimestamp() >= host.deadline_ms) host.timed_out = true;
    defer host.allocator.free(result);
    host.nested_result_seen = true;
    return c.JS_NewStringLen(context, result.ptr, result.len);
}

const AppendOutcome = enum { complete, truncated, out_of_memory };

/// Appends what fits under the capture cap and counts the dropped bytes
/// into the per-stream counter, so the two streams never cross.
/// text and console.log return false in that case so a script can notice
/// truncation without the eval failing. These buffers live on the host
/// allocator, so JS_SetMemoryLimit does not bound them.
fn appendCapped(host: *Host, out: *std.ArrayList(u8), dropped: *usize, bytes: []const u8) AppendOutcome {
    if (bytes.len == 0) return .complete;
    const remaining = host.options.output_buffer_bytes -| out.items.len;
    if (remaining == 0) {
        dropped.* += bytes.len;
        return .truncated;
    }
    const take = @min(bytes.len, remaining);
    out.appendSlice(host.allocator, bytes[0..take]) catch return .out_of_memory;
    if (take < bytes.len) {
        dropped.* += bytes.len - take;
        return .truncated;
    }
    return .complete;
}

/// Renders one script value for text(), console.log, or the completion
/// value: objects are JSON-stringified first so the model reads real
/// content instead of "[object Object]". JS_JSONStringify uses the real
/// JSON implementation, so a script cannot shadow it. The returned c-string
/// view stays valid until the caller calls JS_FreeCString; on the fallback
/// path it is the plain ToCString form. Returns null only when the value
/// itself failed to convert, which means an exception is pending and the
/// caller reports it through its own error path.
fn renderCValue(host: *Host, ctx: *c.JSContext, value: c.JSValueConst, len: *usize) ?[*:0]const u8 {
    if (c.JS_IsObject(value)) {
        const json = c.JS_JSONStringify(ctx, value, js_undefined, js_undefined);
        if (!c.JS_IsException(json)) {
            defer c.JS_FreeValue(ctx, json);
            const ptr = c.JS_ToCStringLen(ctx, len, json);
            return ptr;
        }
        // The value cannot be JSON, typically a circular reference or a
        // BigInt: drop the pending exception so it cannot leak into a later
        // eval, then fall back to the plain string form. At the memory limit
        // the fallback would fail too, so the exception goes back to the
        // engine instead and the caller's error path keeps the MemoryLimit
        // classification that a plain ScriptError would lose.
        const pending = c.JS_GetException(ctx);
        if (isOutOfMemory(host, ctx, pending)) {
            _ = c.JS_Throw(ctx, pending);
            return null;
        }
        c.JS_FreeValue(ctx, pending);
    }
    return c.JS_ToCStringLen(ctx, len, value);
}

fn isOutOfMemory(host: *Host, ctx: *c.JSContext, exception: c.JSValue) bool {
    if (c.JS_IsUninitialized(exception)) return memoryLimitReached(host);
    // quickjs-ng throws JS_NULL when the heap is too full to build the error
    // object itself (vendor/quickjs/quickjs.c JS_ThrowError2: "out of memory:
    // throw JS_NULL to avoid recursing"), so a null exception near the cap is
    // the missing "out of memory" message. The tradeoff: a script's own
    // `throw null` while the heap sits within 64KiB of the cap is also
    // reported as MemoryLimit, because memoryLimitReached fires at
    // malloc_limit - 65536 and the JS_ToCStringLen failure path below calls
    // it too. The slack recognizes the engine null-OOM signal without
    // moving the cap.
    if (c.JS_IsNull(exception)) return memoryLimitReached(host);
    var len: usize = 0;
    const ptr = c.JS_ToCStringLen(ctx, &len, exception) orelse {
        const pending = c.JS_GetException(ctx);
        c.JS_FreeValue(ctx, pending);
        return memoryLimitReached(host);
    };
    defer c.JS_FreeCString(ctx, ptr);
    if (std.mem.find(u8, ptr[0..len], "out of memory") != null) return true;
    return false;
}

/// A cap this close leaves no room for the error object's own allocation, so
/// the exception message is lost; the usage numbers still identify the cause.
fn memoryLimitReached(host: *Host) bool {
    var usage: c.JSMemoryUsage = undefined;
    c.JS_ComputeMemoryUsage(host.runtime.?, &usage);
    // The script's own failed allocation also leaves the heap short of the
    // cap: a 64KiB "x".repeat push lands tens of kilobytes below it, too
    // little for the engine to build the error object, so it throws null
    // (vendor/quickjs/quickjs.c JS_ThrowError2). One 64KiB allocation of
    // slack covers that gap without moving the cap itself.
    return usage.malloc_limit > 0 and
        usage.malloc_size >= usage.malloc_limit - 65536;
}

test "codemode host creates its runtime lazily" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    try std.testing.expect(!host.runtimeCreated());

    var result = try host.eval("1 + 2");
    defer result.deinit();
    try std.testing.expect(host.runtimeCreated());
    try std.testing.expectEqualStrings("3", result.value);
}

test "codemode host returns the script value" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();

    var result = try host.eval("40 + 2");
    defer result.deinit();
    try std.testing.expectEqualStrings("42", result.value);
    try std.testing.expectEqualStrings("", result.text);
    try std.testing.expectEqualStrings("", result.console);
}

test "codemode text collects output" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();

    var result = try host.eval(
        \\text("hello ");
        \\text(42);
        \\"done";
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("done", result.value);
    try std.testing.expectEqualStrings("hello 42", result.text);
    try std.testing.expectEqualStrings("", result.console);
}

test "codemode console.log captures every argument" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();

    var result = try host.eval(
        \\console.log("a", 1, true);
        \\console.log();
        \\"ok";
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("ok", result.value);
    try std.testing.expectEqualStrings("a 1 true\n\n", result.console);
    try std.testing.expectEqualStrings("", result.text);
}

test "codemode console.info, warn, error, and debug write like console.log" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();

    var result = try host.eval(
        \\console.info("i", 1);
        \\console.warn({a: 1});
        \\console.error("e");
        \\console.debug();
        \\"ok";
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("ok", result.value);
    // Same joining, JSON rendering, trailing newline, and empty-call newline
    // as console.log; one stream for every level.
    try std.testing.expectEqualStrings("i 1\n{\"a\":1}\ne\n\n", result.console);
    try std.testing.expectEqualStrings("", result.text);
}

test "codemode console renders an Error as its name and message" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();

    var result = try host.eval(
        \\console.log(new Error("boom"));
        \\console.warn(new TypeError("bad"));
        \\console.error({e: new Error("nested")});
        \\"ok";
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("ok", result.value);
    // Top-level Errors print like pi's console; an Error nested in an object
    // keeps the JSON rendering every other object gets.
    try std.testing.expectEqualStrings("Error: boom\nTypeError: bad\n{\"e\":{}}\n", result.console);
}

test "codemode module errors name the missing module loader" {
    const first = try annotatedExceptionMessage(
        std.testing.allocator,
        "ReferenceError: could not load module 'left-pad'",
        "ReferenceError",
        "could not load module 'left-pad'",
        "",
        "await import('left-pad');",
        false,
        bindings.tools[0..],
    );
    defer std.testing.allocator.free(first);
    try std.testing.expect(std.mem.find(u8, first, "no module loader") != null);
    try std.testing.expect(std.mem.find(u8, first, "tools.call(\"name\", args)") != null);

    const second = try annotatedExceptionMessage(
        std.testing.allocator,
        "SyntaxError: import.meta only valid in module code",
        "SyntaxError",
        "import.meta only valid in module code",
        "",
        "import.meta;",
        false,
        bindings.tools[0..],
    );
    defer std.testing.allocator.free(second);
    try std.testing.expect(std.mem.find(u8, second, "no module loader") != null);
}

test "codemode text renders object arguments as JSON" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();

    var result = try host.eval(
        \\text({a: 1});
        \\"done";
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("done", result.value);
    try std.testing.expectEqualStrings("{\"a\":1}", result.text);
}

test "codemode text renders a circular reference as its fallback form" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();

    var result = try host.eval(
        \\const o = {};
        \\o.self = o;
        \\text(o);
        \\"recovered";
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("recovered", result.value);
    try std.testing.expectEqualStrings("[object Object]", result.text);
}

test "codemode console.log renders object arguments as JSON" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();

    var result = try host.eval(
        \\console.log({a: 1});
        \\console.log(1, {a: 1});
        \\"ok";
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("ok", result.value);
    try std.testing.expectEqualStrings("{\"a\":1}\n1 {\"a\":1}\n", result.console);
}

test "codemode console.log renders a circular reference as its fallback form" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();

    var result = try host.eval(
        \\const o = {};
        \\o.self = o;
        \\console.log(o);
        \\"recovered";
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("recovered", result.value);
    try std.testing.expectEqualStrings("[object Object]\n", result.console);
}

test "codemode renders an object completion value as JSON" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();

    var result = try host.eval("({a: 1, nested: {b: \"x\"}})");
    defer result.deinit();
    try std.testing.expectEqualStrings("{\"a\":1,\"nested\":{\"b\":\"x\"}}", result.value);
}

test "codemode renders a circular completion value as its fallback form and keeps the engine healthy" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();

    var result = try host.eval(
        \\const o = {};
        \\o.self = o;
        \\o;
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("[object Object]", result.value);

    // The pending exception from the failed stringify must not leak into a
    // later eval.
    var next = try host.eval("1 + 1");
    defer next.deinit();
    try std.testing.expectEqualStrings("2", next.value);
}
test "codemode text renders a BigInt as its plain string form" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();

    var result = try host.eval(
        \\text(1n);
        \\"recovered";
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("recovered", result.value);
    // JSON.stringify rejects BigInt, and the ToCString fallback renders
    // it as its digits, so the model still reads a usable value.
    try std.testing.expectEqualStrings("1", result.text);
}

test "codemode text stops at the output buffer cap" {
    var host = Host.init(std.testing.allocator, .{ .output_buffer_bytes = 32 });
    defer host.deinit();

    var result = try host.eval(
        \\let drops = 0;
        \\for (let i = 0; i < 3; i++) if (text("x".repeat(100)) === false) drops++;
        \\drops;
    );
    defer result.deinit();
    // text reports truncation, but the script still finishes normally, and
    // the dropped bytes are counted instead of lost silently.
    try std.testing.expectEqualStrings("3", result.value);
    try std.testing.expectEqual(@as(usize, 32), result.text.len);
    for (result.text) |byte| try std.testing.expectEqual(@as(u8, 'x'), byte);
    // The first call fills the cap and drops 68; the next two drop whole.
    try std.testing.expectEqual(@as(usize, 268), result.text_dropped_bytes);
    try std.testing.expectEqual(@as(usize, 0), result.console_dropped_bytes);
    try std.testing.expectEqual(@as(usize, 32), result.capture_limit_bytes);
}

test "codemode console.log stops at the output buffer cap" {
    var host = Host.init(std.testing.allocator, .{ .output_buffer_bytes = 32 });
    defer host.deinit();

    var result = try host.eval(
        \\let drops = 0;
        \\for (let i = 0; i < 3; i++) if (console.log("x".repeat(100)) === false) drops++;
        \\drops;
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("3", result.value);
    try std.testing.expectEqual(@as(usize, 32), result.console.len);
    for (result.console) |byte| try std.testing.expectEqual(@as(u8, 'x'), byte);
    // 68 dropped inside the first call, plus its newline, plus two whole
    // calls with their newlines once the cap is full.
    try std.testing.expectEqual(@as(usize, 271), result.console_dropped_bytes);
    try std.testing.expectEqual(@as(usize, 0), result.text_dropped_bytes);
}

test "codemode text returns true inside the capture cap and false only past it" {
    var host = Host.init(std.testing.allocator, .{ .output_buffer_bytes = 32 });
    defer host.deinit();

    var result = try host.eval(
        \\const inside = text("a".repeat(31));
        \\const fills = text("b");
        \\const past = text("c");
        \\`${inside}/${fills}/${past}`;
    );
    defer result.deinit();
    // Threshold moves, semantics do not: every append that fits under the
    // cap reports true, only the one that cannot fit reports false.
    // text() answers undefined on success and false only on truncation.
    try std.testing.expectEqualStrings("undefined/undefined/false", result.value);
    try std.testing.expectEqual(@as(usize, 32), result.text.len);
    try std.testing.expectEqual(@as(usize, 1), result.text_dropped_bytes);
}

test "codemode text and console dropped bytes count independently" {
    var host = Host.init(std.testing.allocator, .{ .output_buffer_bytes = 32 });
    defer host.deinit();

    var result = try host.eval(
        \\text("t".repeat(50));
        \\console.log("c".repeat(50));
        \\1;
    );
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 18), result.text_dropped_bytes);
    // console.log also counts the newline it cannot append.
    try std.testing.expectEqual(@as(usize, 19), result.console_dropped_bytes);
}

test "codemode capture cap is 1MiB and a bigger script still finishes" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();

    var result = try host.eval(
        \\text("x".repeat(1024 * 1024 + 100));
        \\1;
    );
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 1024 * 1024), result.text.len);
    try std.testing.expectEqual(@as(usize, 100), result.text_dropped_bytes);
}

test "codemode exposes no host globals" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();

    var result = try host.eval(
        \\[typeof std, typeof os, typeof require, typeof process, typeof tools, typeof tools.list, typeof tools.call].join(",");
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("undefined,undefined,undefined,undefined,object,function,function", result.value);
}

test "codemode reports script exceptions" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();

    try std.testing.expectError(error.ScriptError, host.eval("throw new Error('boom')"));
}

test "codemode memory cap stops runaway allocation" {
    var host = Host.init(std.testing.allocator, .{
        .memory_limit_bytes = 4 * 1024 * 1024,
        .timeout_ms = 10_000,
    });
    defer host.deinit();

    try std.testing.expectError(error.MemoryLimit, host.eval(
        \\let parts = [];
        \\for (;;) parts.push("x".repeat(65536));
    ));
}

test "codemode timeout interrupts a tight loop" {
    var host = Host.init(std.testing.allocator, .{ .timeout_ms = 50 });
    defer host.deinit();

    try std.testing.expectError(error.Timeout, host.eval("while (true) {}"));

    var result = try host.eval("1 + 1");
    defer result.deinit();
    try std.testing.expectEqualStrings("2", result.value);
}

test {
    // Pull the sandbox thread model and the tool bridge tests into every
    // test build.
    _ = @import("bindings_tests.zig");
    _ = @import("store.zig");
    _ = @import("discovery.zig");
    _ = @import("sandbox.zig");
}

test "takePartialOutput moves captured buffers to the caller" {
    var host = Host.init(std.testing.allocator, .{ .output_buffer_bytes = 12 });
    defer host.deinit();
    _ = appendCapped(&host, &host.text_buf, &host.text_dropped_bytes, "partial text");
    _ = appendCapped(&host, &host.console_buf, &host.console_dropped_bytes, "console line\n");

    const partial = host.takePartialOutput();
    defer host.allocator.free(partial.text);
    defer host.allocator.free(partial.console);
    try std.testing.expectEqualStrings("partial text", partial.text);
    try std.testing.expectEqualStrings("console line", partial.console);
    // The failure path sees the dropped counts and the cap that produced
    // them alongside the buffers.
    try std.testing.expectEqual(@as(usize, 0), partial.text_dropped_bytes);
    try std.testing.expectEqual(@as(usize, 1), partial.console_dropped_bytes);
    try std.testing.expectEqual(@as(usize, 12), partial.capture_limit_bytes);

    // The buffers are emptied: a later take yields empty slices, and deinit
    // must not double free what the caller now owns.
    const empty = host.takePartialOutput();
    defer host.allocator.free(empty.text);
    defer host.allocator.free(empty.console);
    try std.testing.expectEqualStrings("", empty.text);
    try std.testing.expectEqualStrings("", empty.console);
}

/// Counts whether a nested call ever reached the backend, so a grace-window
/// test can prove a call started after the budget died was refused at entry.
const CountBackend = struct {
    calls: usize = 0,
    fn call(raw_ctx: ?*anyopaque, allocator: Allocator, _: bindings.Tool, _: []const u8) anyerror![]u8 {
        const self: *CountBackend = @ptrCast(@alignCast(raw_ctx.?));
        self.calls += 1;
        return allocator.dupe(u8, "{\"ok\":true}");
    }
};

/// Records the argument JSON of the last nested call, so a test can prove
/// what the sandbox handed the tool for a call with no arguments.
const ArgsBackend = struct {
    args: [64]u8 = undefined,
    args_len: usize = 0,
    calls: usize = 0,
    fn call(raw_ctx: ?*anyopaque, allocator: Allocator, _: bindings.Tool, args_json: []const u8) anyerror![]u8 {
        const self: *ArgsBackend = @ptrCast(@alignCast(raw_ctx.?));
        self.calls += 1;
        self.args_len = @min(args_json.len, self.args.len);
        @memcpy(self.args[0..self.args_len], args_json[0..self.args_len]);
        return allocator.dupe(u8, "{\"ok\":true}");
    }
};

test "codemode tools.call without arguments sends an empty object" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var fake = ArgsBackend{};
    host.setToolBackend(.{ .ctx = &fake, .call = ArgsBackend.call });

    var result = try host.eval(
        \\var first = await tools.call("read_file");
        \\var second = await tools.call("read_file", null);
        \\first.length + second.length;
    );
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    // Both the missing and the null argument reach the tool as an empty
    // object, so the tool's own field error decides what to report.
    try std.testing.expectEqualStrings("{}", fake.args[0..fake.args_len]);
}

/// Simulates the ambient budget killing a nested command: the call starts
/// before the deadline, blocks past it, then returns the timeout error the
/// shell bridge raises when the remaining script budget runs out.
const KillBackend = struct {
    fn call(_: ?*anyopaque, _: Allocator, _: bindings.Tool, _: []const u8) anyerror![]u8 {
        const start = io_mod.milliTimestamp();
        while (io_mod.milliTimestamp() - start < 150) {}
        return error.TimeoutExpired;
    }
};

/// Returns a normal success result only after the budget has died, the way
/// the shell bridge hands back a budget-killed command's result envelope.
const LateSuccessBackend = struct {
    fn call(_: ?*anyopaque, allocator: Allocator, _: bindings.Tool, _: []const u8) anyerror![]u8 {
        const start = io_mod.milliTimestamp();
        while (io_mod.milliTimestamp() - start < 150) {}
        return allocator.dupe(u8, "{\"ok\":true}");
    }
};

// The burn chain below spends real wall clock in deterministic 25ms hops so
// the deadline genuinely passes while microtask jobs are still pending. Each
// hop yields with await, so the drain loop runs (and checks the deadline)
// between hops; that is what lets the loop enter the grace window. Field
// injection cannot work here because eval() owns deadline_ms and
// grace_deadline_ms and resets both at entry (T-33b-review Finding 1).
const burn_chain =
    \\function burn(ms){var t=Date.now();while(Date.now()-t<ms){}}
    \\async function work(n){for(var i=0;i<n;i++){burn(25);await Promise.resolve();}return 42;}
;

test "codemode first drain loop grace lets an awaited script finish past budget" {
    var host = Host.init(std.testing.allocator, .{ .timeout_ms = 120 });
    defer host.deinit();
    const start = io_mod.milliTimestamp();
    var result = try host.eval(burn_chain ++ "await work(10);");
    defer result.deinit();
    try std.testing.expectEqualStrings("42", result.value);
    // Non-vacuous: the first loop entered grace (deadline passed while the
    // eval promise was pending) and the script settled inside the window.
    try std.testing.expect(host.grace_deadline_ms > 0);
    const elapsed = io_mod.milliTimestamp() - start;
    try std.testing.expect(elapsed >= 120);
    try std.testing.expect(elapsed < 120 + drain_grace_ms + 200);
}

test "codemode inner drain loop grace lets a returned promise finish past budget" {
    var host = Host.init(std.testing.allocator, .{ .timeout_ms = 120 });
    defer host.deinit();
    // No top-level await: work()'s promise is the completion value, so the
    // inner drain loop settles it. This is the shape the inner grace already
    // handles; the test pins it against the base tree (no grace at all).
    var result = try host.eval(burn_chain ++ "work(10);");
    defer result.deinit();
    try std.testing.expectEqualStrings("42", result.value);
    try std.testing.expect(host.grace_deadline_ms > 0);
}

test "a stalled promise past its deadline is a timeout" {
    var host = Host.init(std.testing.allocator, .{ .timeout_ms = 120 });
    defer host.deinit();
    // Burn past the budget, then hand back a promise that can never settle:
    // the deadline is the honest classification once it has passed.
    try std.testing.expectError(error.Timeout, host.eval(burn_chain ++
        \\async function stall(){for(var i=0;i<6;i++){burn(25);await Promise.resolve();}return new Promise(function(){});}
        \\await stall();
    ));
    try std.testing.expect(host.grace_deadline_ms > 0);
}

test "a promise that can never settle stalls instead of timing out" {
    var host = Host.init(std.testing.allocator, .{ .timeout_ms = 30_000 });
    defer host.deinit();
    const start = io_mod.milliTimestamp();
    // The eval promise is pending and no job can run: nothing in the
    // sandbox can settle it (no timers, I/O, or asynchronous tool calls).
    // Reporting Timeout here would claim a 30-second budget was spent in
    // zero milliseconds.
    try std.testing.expectError(error.Stalled, host.eval("await new Promise(function(){});"));
    try std.testing.expect(io_mod.milliTimestamp() - start < 1_000);

    // The completion-value path (the inner drain) obeys the same rule.
    try std.testing.expectError(error.Stalled, host.eval("new Promise(function(){});"));
}

test "codemode first loop grace rejection is ScriptError not Timeout" {
    var host = Host.init(std.testing.allocator, .{ .timeout_ms = 120 });
    defer host.deinit();
    try std.testing.expectError(error.ScriptError, host.eval(burn_chain ++
        \\async function boom(){for(var i=0;i<6;i++){burn(25);await Promise.resolve();}throw new Error('boom');}
        \\await boom();
    ));
    try std.testing.expect(host.grace_deadline_ms > 0);
    try std.testing.expect(!host.timed_out);
}

test "codemode synchronous loop is killed at budget plus grace deliberately" {
    var host = Host.init(std.testing.allocator, .{ .timeout_ms = 50 });
    defer host.deinit();
    const start = io_mod.milliTimestamp();
    try std.testing.expectError(error.Timeout, host.eval("while (true) {}"));
    const elapsed = io_mod.milliTimestamp() - start;
    // Deliberate decision (contract case c): the interrupt handler hands
    // synchronous code budget+grace, then kills it. The lower bound makes
    // this red on the base tree (kills at ~budget); the upper bound catches
    // an over-long grace. A bare <750ms bound could not see the difference.
    try std.testing.expect(elapsed >= 50 + drain_grace_ms - 100);
    try std.testing.expect(elapsed < 50 + drain_grace_ms + 200);
    try std.testing.expect(host.timed_out);
}

test "codemode first loop grace cancel returns Cancelled" {
    var host = Host.init(std.testing.allocator, .{ .timeout_ms = 120 });
    defer host.deinit();
    var flag = std.atomic.Value(bool).init(false);
    host.cancel_flag = &flag;
    const Setter = struct {
        fn run(f: *std.atomic.Value(bool)) void {
            io_mod.sleep(250 * std.time.ns_per_ms);
            f.store(true, .seq_cst);
        }
    };
    const thread = try std.Thread.spawn(.{}, Setter.run, .{&flag});
    defer thread.join();
    // The chain runs ~500ms; grace enters at ~120ms and the flag flips at
    // ~250ms inside the window, so the drain loop must return Cancelled.
    try std.testing.expectError(error.Cancelled, host.eval(burn_chain ++ "await work(20);"));
    try std.testing.expect(host.grace_deadline_ms > 0);
}

test "codemode grace refuses a nested call started after the budget died" {
    var host = Host.init(std.testing.allocator, .{ .timeout_ms = 120 });
    defer host.deinit();
    var fake = CountBackend{};
    host.setToolBackend(.{ .ctx = &fake, .call = CountBackend.call });
    // Burn into grace, then try to START a new call: the entry deadline check
    // must refuse it (Finding 6), so the backend is never reached. Catching the
    // refusal cannot wash the dead budget into a success either: the settlement
    // stays Timeout. grace_deadline proves the window was actually entered.
    try std.testing.expectError(error.Timeout, host.eval(burn_chain ++
        \\async function probe(){for(var i=0;i<6;i++){burn(25);await Promise.resolve();}
        \\try{await tools.call('run_command',{});return 'started';}catch(e){return 'refused';}}
        \\await probe();
    ));
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expect(host.grace_deadline_ms > 0);
}

test "codemode budget-killed nested call rejection stays Timeout in grace" {
    var host = Host.init(std.testing.allocator, .{ .timeout_ms = 120 });
    defer host.deinit();
    var fake = KillBackend{};
    host.setToolBackend(.{ .ctx = &fake, .call = KillBackend.call });
    // The call starts before the deadline and the backend kills it past the
    // deadline. The uncaught rejection settles in grace, but because the
    // budget died during the call it must stay Timeout, not become
    // ScriptError (the four budget-expiry e2e cases depend on this).
    try std.testing.expectError(error.Timeout, host.eval(
        \\await tools.call('run_command',{});
        \\text('never');
    ));
    // The rejection may settle before the loop formally opens grace, so the
    // pin is the Timeout mapping (timed_out marked at the budget-killed call),
    // not a grace_deadline assertion. Without the marking this is ScriptError.
    try std.testing.expect(host.timed_out);
}

test "codemode nested call returning after the budget died raises Timeout" {
    var host = Host.init(std.testing.allocator, .{ .timeout_ms = 120 });
    defer host.deinit();
    var fake = LateSuccessBackend{};
    host.setToolBackend(.{ .ctx = &fake, .call = LateSuccessBackend.call });
    // The call starts before the deadline and returns a success result past
    // it. The callback marks timed_out and the settled-success path honors it,
    // so the script cannot settle success inside grace. This is the mechanism
    // that keeps the four budget-expiry e2e cases Timeout under first-loop
    // grace while still returning the result (preserving partial output).
    try std.testing.expectError(error.Timeout, host.eval(
        \\await tools.call('run_command',{});
        \\text('never');
    ));
    try std.testing.expect(host.timed_out);
}
