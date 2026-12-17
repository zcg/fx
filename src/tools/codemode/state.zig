const std = @import("std");
const text_utils = @import("../../core/shared/text_utils.zig");
const tool_runtime = @import("../../core/tooling/tool_runtime.zig");
const types = @import("../../core/shared/types.zig");
const io_mod = @import("../../core/shared/io.zig");

const Allocator = std.mem.Allocator;

/// How a nested tool call a codemode script made ended. `running` is the
/// state a record carries from the call's start until its exit updates it.
/// `failed` is a failure of the nested tool itself (`error` is a Zig
/// keyword, so the tag spells it this way); an admission refusal is
/// `denied`, and an abandoned call is `cancelled`.
pub const NestedCallOutcome = enum { running, ok, denied, failed, cancelled };

/// The label a model-facing summary prints for one outcome. A failed
/// nested call has always read as "failure" in those summaries, and that
/// text stays byte-identical.
pub fn nestedOutcomeModelLabel(outcome: NestedCallOutcome) []const u8 {
    return switch (outcome) {
        .running => "running",
        .ok => "ok",
        .denied => "denied",
        .failed => "failure",
        .cancelled => "cancelled",
    };
}

/// The label a surface outside the model (a UI card) shows for one
/// outcome: the same words except that a failed call reads as "error".
pub fn nestedOutcomeDisplayLabel(outcome: NestedCallOutcome) []const u8 {
    return switch (outcome) {
        .running => "running",
        .ok => "ok",
        .denied => "denied",
        .failed => "error",
        .cancelled => "cancelled",
    };
}

/// Fixed capacity of one record's argument summary. The summary lives in
/// the record's own buffer, so the sandbox thread never hands the host a
/// slice of an arena that dies before the tool reads the records.
pub const max_nested_call_args_summary_bytes: usize = 96;

/// Fixed capacity of one record's optional error text, in the same buffer
/// discipline as the argument summary.
pub const max_nested_call_error_bytes: usize = 128;

/// One recorded nested call, written at the call's start (`running`, with
/// its argument summary) and updated at its exit (outcome, duration, error
/// text). The name is the static script-facing tool name; the argument
/// summary and error text are copied into fixed buffers as terminal-safe
/// one-line text, so no field borrows the call arena.
pub const NestedCallRecord = struct {
    name: []const u8 = "",
    outcome: NestedCallOutcome = .ok,
    args_bytes: [max_nested_call_args_summary_bytes]u8 = @splat(0),
    args_len: usize = 0,
    error_bytes: [max_nested_call_error_bytes]u8 = @splat(0),
    error_len: usize = 0,
    /// Wall-clock milliseconds the nested call took, including admission
    /// and any permission wait; a rolled-back clock clamps to 0. 0 while
    /// the call is still running.
    duration_ms: u64 = 0,

    /// The short terminal-safe summary of the call's arguments: the
    /// command for run_command, the path for the file faces, or a compact
    /// argument preview otherwise.
    pub fn argsSummary(self: *const NestedCallRecord) []const u8 {
        return self.args_bytes[0..self.args_len];
    }

    /// The optional short terminal-safe text naming why the call failed or
    /// was denied; empty for every other outcome.
    pub fn errorText(self: *const NestedCallRecord) []const u8 {
        return self.error_bytes[0..self.error_len];
    }

    pub fn isRunning(self: *const NestedCallRecord) bool {
        return self.outcome == .running;
    }

    /// Copies one fragment into `dest` as one line of terminal-safe text,
    /// shortened with `...` past its capacity. A write that cannot be
    /// encoded (allocation failure) degrades to an empty string: the
    /// metadata never fails the nested call it describes.
    fn writeSummary(alloc: Allocator, dest: []u8, dest_len: *usize, raw: []const u8) void {
        dest_len.* = 0;
        if (raw.len == 0) return;
        var encoded = text_utils.encodeTerminalSafeInline(alloc, raw, dest.len) catch return;
        defer encoded.deinit(alloc);
        const take = @min(encoded.bytes.len, dest.len);
        @memcpy(dest[0..take], encoded.bytes[0..take]);
        dest_len.* = take;
    }
};

/// Fixed failure-body summary capacity; past it only the overflow flag.
pub const max_nested_call_records: usize = 32;

/// Fixed failure-body excerpt capacity for the most recent returned nested
/// call's model-visible output. One slot, not per-record excerpts: the
/// state is a per-call stack variable and the failure body shows one
/// excerpt, so a single fixed buffer keeps the state bounded.
pub const max_nested_output_excerpt_bytes: usize = 1024;

/// The head-and-tail excerpt of the most recent returned nested call's
/// model-visible output, kept in a fixed buffer like NestedArgumentError:
/// the sandbox thread writes it without touching the host allocator the
/// engine caps, and the failure-body renderer reads it right after eval
/// returns. Cleared whenever the latest exit carries no output text, so
/// one call's excerpt never bleeds into a later failure body.
pub const NestedOutputExcerpt = struct {
    bytes: [max_nested_output_excerpt_bytes]u8 = undefined,
    text: []const u8 = "",
    name: []const u8 = "",
    outcome: NestedCallOutcome = .ok,
    duration_ms: u64 = 0,

    /// Stores one exit's output head and tail into the fixed buffer, or
    /// clears the slot when the exit carries no output text. The shared
    /// head-tail truncation keeps both ends visible, so the record line
    /// naming this excerpt can be trusted for what the call produced and
    /// where it stopped. Never fails: a write that cannot fit degrades to
    /// an empty slot.
    pub fn set(self: *NestedOutputExcerpt, name: []const u8, outcome: NestedCallOutcome, duration_ms: u64, text: []const u8) void {
        self.name = name;
        self.outcome = outcome;
        self.duration_ms = duration_ms;
        if (text.len == 0) {
            self.text = "";
            return;
        }
        var writer = std.Io.Writer.fixed(&self.bytes);
        text_utils.writeHeadTailOmittedBounded(&writer, text, self.bytes.len, .down) catch {
            self.text = "";
            return;
        };
        self.text = writer.buffered();
    }
};

/// The model-visible detail of a nested tool-call argument rejection:
/// the unknown or missing field names and the expected field names, set
/// by the codemode bridge before it returns error.InvalidToolArguments.
/// Fixed-buffer like NestedCallRecord: the sandbox thread records
/// without touching the host allocator the engine caps, and the host
/// reads it right after the call returns. Truncation is the only
/// degradation; nothing here changes which calls are accepted.
pub const NestedArgumentError = struct {
    bytes: [768]u8 = undefined,
    text: []const u8 = "",

    pub fn clear(self: *NestedArgumentError) void {
        self.text = "";
    }

    pub fn set(self: *NestedArgumentError, message: []const u8) void {
        const take = @min(message.len, self.bytes.len);
        @memcpy(self.bytes[0..take], message[0..take]);
        self.text = self.bytes[0..take];
    }
};

/// A stable read view of one recorded nested call for surfaces outside the
/// tool call, such as a UI card: the script-facing name, the outcome, the
/// short argument summary, the clamped duration, and the optional error
/// text. Every slice borrows the record's fixed buffers or its static name,
/// so a snapshot never allocates and never outlives the CodemodeHostState
/// that produced it. A snapshot taken before an exit reports `.running`.
pub const NestedCallSnapshot = struct {
    name: []const u8,
    outcome: NestedCallOutcome,
    args_summary: []const u8,
    duration_ms: u64,
    error_text: []const u8,
};

pub const CodemodeHostState = struct {
    runtime: tool_runtime.Context,
    script_call: types.ToolCall,
    /// Guards nested call records, the call sequence, and the legacy error
    /// buffer because Promise-returning tool calls settle on worker tasks.
    mutex: std.Io.Mutex = .init,
    /// Serializes progress snapshot publication so concurrent completions
    /// reach the transcript publisher one at a time.
    publish_mutex: std.Io.Mutex = .init,
    /// Set when the eval stops (exit, timeout, cancel): in-flight nested
    /// calls see it through their dispatch cancel flag and wind down.
    eval_cancel: std.atomic.Value(bool) = .init(false),
    /// Counts nested tool calls a codemode script made through the bridge;
    /// each gets a distinct nested call id.
    call_sequence: usize = 0,
    /// The codemode script's own wall-clock budget and the moment its call
    /// started. The bridge samples the remaining budget at each nested call's
    /// start and hands the registered shell path min(requested, remaining),
    /// so a stalled command cannot outlive the script deadline; null keeps
    /// the previous never-times-out nesting behavior (tests, direct runs).
    ambient_budget_ms: ?usize = null,
    ambient_started_ms: ?i64 = null,
    /// The exits of nested tool calls the script made, for the failure
    /// body. Fixed-size per-call state: the sandbox thread records without
    /// allocation, the tool thread reads after eval returns, and the state
    /// dies with the call so nothing leaks across calls.
    nested_calls: [max_nested_call_records]NestedCallRecord = @splat(.{}),
    /// The last nested-call argument rejection's detail, described above.
    /// Cleared at the start of every bridge call; read by the host only
    /// when that call returned error.InvalidToolArguments.
    nested_argument_error: NestedArgumentError = .{},
    nested_call_count: usize = 0,
    nested_call_overflow: bool = false,
    /// The last returned nested call's output excerpt, described above.
    /// Cleared by every exit that carries no output text; past record
    /// capacity it freezes so the excerpt never names a dropped record.
    nested_output_excerpt: NestedOutputExcerpt = .{},
    /// Mints the next nested-call id. Safe to call from concurrent tasks.
    pub fn nextCallSequence(self: *CodemodeHostState) usize {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.call_sequence += 1;
        return self.call_sequence;
    }

    /// Stores the legacy bridge argument-error detail under the state lock.
    pub fn setArgumentError(self: *CodemodeHostState, text: []const u8) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.nested_argument_error.set(text);
    }

    /// The legacy argument-error detail, copied into the caller's buffer by
    /// the host immediately after a synchronous call.
    pub fn argumentErrorText(self: *CodemodeHostState) ?[]const u8 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.nested_argument_error.text.len == 0) return null;
        return self.nested_argument_error.text;
    }

    /// Opens one nested call's record as `running` and returns its slot,
    /// or null when the fixed capacity is spent: a call past capacity
    /// raises the overflow flag, records nothing, and leaves the excerpt
    /// frozen. Callers record at the call's start so a reader can see the
    /// call while it runs, then update the slot at its exit.
    pub fn startNestedCall(self: *CodemodeHostState, alloc: Allocator, name: []const u8, raw_args_summary: []const u8) ?usize {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.nested_call_count >= max_nested_call_records) {
            self.nested_call_overflow = true;
            return null;
        }
        const index = self.nested_call_count;
        const record = &self.nested_calls[index];
        record.* = .{ .name = name, .outcome = .running };
        NestedCallRecord.writeSummary(alloc, &record.args_bytes, &record.args_len, raw_args_summary);
        self.nested_call_count += 1;
        return index;
    }

    /// Closes the record `startNestedCall` opened with the exit's outcome,
    /// its clamped duration, optional error text, and the model-visible
    /// output the exit carries (null clears the excerpt slot). A null slot
    /// means the call was past capacity, so nothing is recorded and the
    /// excerpt stays frozen.
    pub fn finishNestedCall(
        self: *CodemodeHostState,
        alloc: Allocator,
        slot: ?usize,
        outcome: NestedCallOutcome,
        duration_ms: u64,
        error_text: ?[]const u8,
        output_text: ?[]const u8,
    ) void {
        const index = slot orelse return;
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (index >= self.nested_call_count) return;
        const record = &self.nested_calls[index];
        // An errdefer closes a call that a prompt cancellation or an
        // allocation failure left running. The call's own exit closes it
        // first on every ordinary path, so this is a no-op there.
        if (record.outcome != .running) return;
        record.outcome = outcome;
        record.duration_ms = duration_ms;
        NestedCallRecord.writeSummary(alloc, &record.error_bytes, &record.error_len, error_text orelse "");
        self.nested_output_excerpt.set(record.name, outcome, duration_ms, output_text orelse "");
    }

    pub fn nestedCallRunning(self: *const CodemodeHostState, slot: ?usize) bool {
        const index = slot orelse return false;
        const io = io_mod.getIo();
        const mutex = @constCast(&self.mutex);
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        return index < self.nested_call_count and self.nested_calls[index].outcome == .running;
    }

    pub fn nestedCallCount(self: *const CodemodeHostState) usize {
        const io = io_mod.getIo();
        const mutex = @constCast(&self.mutex);
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        return self.nested_call_count;
    }

    /// The recorded nested calls, in the order the script made them. The
    /// slice borrows the state's fixed array; callers read it after the eval
    /// has joined every task.
    pub fn nestedCallRecords(self: *const CodemodeHostState) []const NestedCallRecord {
        return self.nested_calls[0..self.nested_call_count];
    }

    fn snapshotLocked(self: *const CodemodeHostState, index: usize) ?NestedCallSnapshot {
        if (index >= self.nested_call_count) return null;
        const record = &self.nested_calls[index];
        return .{
            .name = record.name,
            .outcome = record.outcome,
            .args_summary = record.argsSummary(),
            .duration_ms = record.duration_ms,
            .error_text = record.errorText(),
        };
    }

    /// One recorded call as the stable read view a surface outside the tool
    /// call (a UI card) consumes, or null past the recorded count. Every
    /// slice borrows the record's fixed buffers or its static name, so the
    /// snapshot neither allocates nor outlives the state.
    pub fn nestedCallSnapshot(self: *const CodemodeHostState, index: usize) ?NestedCallSnapshot {
        const io = io_mod.getIo();
        const mutex = @constCast(&self.mutex);
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        return self.snapshotLocked(index);
    }

    /// Fills `out` with the recorded calls in order and returns the filled
    /// prefix. No allocation: this is the read accessor a UI card calls
    /// while the call that owns this state is still running.
    pub fn nestedCallSnapshots(self: *const CodemodeHostState, out: []NestedCallSnapshot) []NestedCallSnapshot {
        const io = io_mod.getIo();
        const mutex = @constCast(&self.mutex);
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        const count = @min(out.len, self.nested_call_count);
        for (0..count) |index| {
            out[index] = self.snapshotLocked(index) orelse unreachable;
        }
        return out[0..count];
    }

    /// Writes the progress card's JSON snapshot while holding the record
    /// lock, so concurrent completions cannot tear the array mid-copy.
    pub fn writeSnapshotJson(self: *CodemodeHostState, writer: *std.Io.Writer, elapsed_ms: i64) !void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        try writer.writeAll("{\"overflow\":");
        try writer.writeAll(if (self.nested_call_overflow) "true" else "false");
        try writer.print(",\"elapsed_ms\":{d},\"calls\":[", .{elapsed_ms});
        const count = @min(self.nested_call_count, self.nested_calls.len);
        for (self.nested_calls[0..count], 0..) |*record, index| {
            if (index > 0) try writer.writeByte(',');
            try writer.writeAll("{\"name\":");
            try text_utils.writeJsonString(writer, record.name);
            try writer.writeAll(",\"args\":");
            try text_utils.writeJsonString(writer, record.argsSummary());
            try writer.writeAll(",\"status\":");
            try text_utils.writeJsonString(writer, nestedOutcomeDisplayLabel(record.outcome));
            if (record.outcome != .running) {
                try writer.print(",\"duration_ms\":{d}", .{record.duration_ms});
            }
            if (record.errorText().len > 0) {
                try writer.writeAll(",\"error\":");
                try text_utils.writeJsonString(writer, record.errorText());
            }
            try writer.writeByte('}');
        }
        try writer.writeAll("]}");
    }

    pub fn cancelled(self: *const CodemodeHostState) bool {
        return self.runtime.worker.worker_cancel_requested.load(.seq_cst);
    }

    /// Whether the script stopped (cancel or early eval end) and nested work
    /// still running should wind down.
    pub fn stopRequested(self: *const CodemodeHostState) bool {
        return self.eval_cancel.load(.acquire) or self.cancelled();
    }
};

/// A state whose runtime is never read by the record APIs under test.
fn nestedRecordTestState() CodemodeHostState {
    return .{
        .runtime = undefined,
        .script_call = .{ .id = "codemode-record-test", .name = "codemode", .arguments_json = "{}" },
    };
}

test "codemode nested call records a terminal-safe running summary at its start" {
    const allocator = std.testing.allocator;
    var state = nestedRecordTestState();
    const slot = state.startNestedCall(
        allocator,
        "run_command",
        "echo ok\r\n\tAPI_KEY=\"value\" \x1b[31mred\x1b[0m",
    );
    try std.testing.expectEqual(@as(?usize, 0), slot);
    try std.testing.expectEqual(@as(usize, 1), state.nestedCallCount());
    const record = &state.nestedCallRecords()[0];
    try std.testing.expect(record.isRunning());
    try std.testing.expectEqual(NestedCallOutcome.running, record.outcome);
    try std.testing.expectEqual(@as(u64, 0), record.duration_ms);
    const summary = record.argsSummary();
    // One line, and no byte a terminal would act on.
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, summary, "\n"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, summary, "\r"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, summary, "\x1b"));
    try std.testing.expect(std.mem.find(u8, summary, "echo ok") != null);
    try std.testing.expect(std.mem.find(u8, summary, "API_KEY") != null);
    // The running record borrows no error text.
    try std.testing.expectEqualStrings("", record.errorText());
}

test "codemode nested call updates a running record to ok and to error" {
    const allocator = std.testing.allocator;
    var state = nestedRecordTestState();
    const ok_slot = state.startNestedCall(allocator, "read_file", "{\"path\":\"src/main.zig\"}");
    state.finishNestedCall(allocator, ok_slot, .ok, 12, null, "file body");
    const ok_record = &state.nestedCallRecords()[0];
    try std.testing.expectEqual(NestedCallOutcome.ok, ok_record.outcome);
    try std.testing.expectEqual(@as(u64, 12), ok_record.duration_ms);
    try std.testing.expectEqualStrings("{\"path\":\"src/main.zig\"}", ok_record.argsSummary());
    try std.testing.expectEqualStrings("", ok_record.errorText());
    try std.testing.expectEqualStrings("file body", state.nested_output_excerpt.text);

    const error_slot = state.startNestedCall(allocator, "run_command", "false");
    // Between the start and the exit the record is visibly running.
    try std.testing.expect(state.nestedCallRecords()[1].isRunning());
    state.finishNestedCall(allocator, error_slot, .failed, 3, "exit status 1\nsecond line", null);
    const error_record = &state.nestedCallRecords()[1];
    try std.testing.expectEqual(NestedCallOutcome.failed, error_record.outcome);
    try std.testing.expectEqual(@as(u64, 3), error_record.duration_ms);
    // A multi-line reason flattens to one terminal-safe line.
    try std.testing.expectEqualStrings("exit status 1 second line", error_record.errorText());
    // The model-facing vocabulary keeps saying "failure" for an error.
    try std.testing.expectEqualStrings("failure", nestedOutcomeModelLabel(.failed));
    try std.testing.expectEqualStrings("error", nestedOutcomeDisplayLabel(.failed));
    // A null output clears the excerpt slot instead of keeping the older one.
    try std.testing.expectEqualStrings("", state.nested_output_excerpt.text);
}

test "codemode nested call overflow keeps the recorded window and drops the rest" {
    const allocator = std.testing.allocator;
    var state = nestedRecordTestState();
    for (0..max_nested_call_records) |index| {
        const slot = state.startNestedCall(allocator, "read_file", "summary");
        try std.testing.expectEqual(@as(?usize, index), slot);
        state.finishNestedCall(allocator, slot, .ok, index, null, "output");
    }
    try std.testing.expect(!state.nested_call_overflow);
    const dropped = state.startNestedCall(allocator, "read_file", "past capacity");
    try std.testing.expectEqual(@as(?usize, null), dropped);
    try std.testing.expect(state.nested_call_overflow);
    try std.testing.expectEqual(@as(usize, max_nested_call_records), state.nestedCallCount());
    // The dropped exit updates nothing, including the excerpt.
    const excerpt_before = state.nested_output_excerpt.text;
    state.finishNestedCall(allocator, dropped, .failed, 1, "never recorded", null);
    try std.testing.expectEqualStrings(excerpt_before, state.nested_output_excerpt.text);
    const last = &state.nestedCallRecords()[max_nested_call_records - 1];
    try std.testing.expectEqual(NestedCallOutcome.ok, last.outcome);
    try std.testing.expectEqualStrings("", last.errorText());
}

test "codemode nested call snapshots expose the record shape without allocating" {
    const allocator = std.testing.allocator;
    var state = nestedRecordTestState();
    var long: [300]u8 = @splat('x');
    @memcpy(long[0..8], "nested-c");
    const slot = state.startNestedCall(allocator, "run_command", &long);
    state.finishNestedCall(allocator, slot, .denied, 0, "denied: read-only session", null);

    const snapshot = state.nestedCallSnapshot(0) orelse return error.TestExpectedSnapshot;
    try std.testing.expectEqualStrings("run_command", snapshot.name);
    try std.testing.expectEqual(NestedCallOutcome.denied, snapshot.outcome);
    try std.testing.expectEqualStrings("denied: read-only session", snapshot.error_text);
    try std.testing.expectEqual(@as(u64, 0), snapshot.duration_ms);
    // Past the fixed capacity the summary is shortened, never truncated
    // mid-escape or left unmarked.
    try std.testing.expectEqual(@as(usize, max_nested_call_args_summary_bytes), snapshot.args_summary.len);
    try std.testing.expect(std.mem.endsWith(u8, snapshot.args_summary, "..."));
    try std.testing.expect(std.mem.startsWith(u8, snapshot.args_summary, "nested-c"));

    var out: [4]NestedCallSnapshot = undefined;
    const filled = state.nestedCallSnapshots(&out);
    try std.testing.expectEqual(@as(usize, 1), filled.len);
    try std.testing.expectEqualStrings("run_command", filled[0].name);
    try std.testing.expect(state.nestedCallSnapshot(1) == null);
}
