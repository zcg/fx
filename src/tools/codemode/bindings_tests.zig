const std = @import("std");
const bindings = @import("bindings.zig");
const host_mod = @import("host.zig");
const shell = @import("shell.zig");
const bridge = @import("bridge.zig");
const builtin_tools = @import("../../builtins/tools.zig");
const io_mod = @import("../../core/shared/io.zig");

const Host = host_mod.Host;

test "codemode tool registry holds four read-only tools plus run_command" {
    try std.testing.expectEqual(@as(usize, 5), bindings.tools.len);
    try std.testing.expect(bindings.find("glob_files") != null);
    try std.testing.expect(bindings.find("grep_files") != null);
    try std.testing.expect(bindings.find("read_file") != null);
    try std.testing.expect(bindings.find("read_tool_result") != null);
    try std.testing.expect(bindings.find("run_command") != null);
    try std.testing.expect(bindings.find("write_file") == null);
}

test "sandbox face keeps the shipped five names and lists the registry-derived face" {
    const registry = builtin_tools.registry;
    // The shipped face is the default Host face and the narrow test face.
    const closed = bridge.sandboxFace(registry, false);
    try std.testing.expectEqual(@as(usize, 5), closed.len);
    const closed_names = [_][]const u8{ "glob_files", "grep_files", "read_file", "read_tool_result", "run_command" };
    for (closed_names, closed) |expected, tool| {
        try std.testing.expectEqualStrings(expected, tool.name);
    }
    try std.testing.expect(bindings.find("run_script") == null);
    try std.testing.expect(bindings.findIn(closed, "run_script") == null);

    // The derived face is every marked tool in registry order, then
    // run_command, then run_script; production codemode always selects it.
    // It only decides which names a script can write down and never
    // authorizes a call, so write and edit tools appear here and are still
    // admitted per call. run_script is script-facing only: it has no
    // registry entry and canonicalizes onto the shell tool like run_command.
    const open = bridge.sandboxFace(registry, true);
    const open_names = [_][]const u8{
        "glob_files",
        "grep_files",
        "read_file",
        "write_file",
        "edit_file",
        "web_fetch",
        "web_search",
        "monitor",
        "install_skill",
        "subagent",
        "ask_user_question",
        "vision",
        "read_tool_result",
        "toolbox",
        "run_command",
        "run_script",
    };
    try std.testing.expectEqual(open_names.len, open.len);
    for (open_names, open) |expected, tool| {
        try std.testing.expectEqualStrings(expected, tool.name);
    }
    try std.testing.expectEqual(true, builtin_tools.registry.lookup("write_file").?.sandbox_reachable);
    try std.testing.expectEqual(true, builtin_tools.registry.lookup("edit_file").?.sandbox_reachable);
    try std.testing.expectEqual(true, builtin_tools.registry.lookup("read_file").?.sandbox_reachable);
    try std.testing.expectEqual(true, builtin_tools.registry.lookup("read_tool_result").?.sandbox_reachable);
    try std.testing.expectEqual(false, builtin_tools.registry.lookup("shell").?.sandbox_reachable);
    try std.testing.expectEqual(true, builtin_tools.registry.lookup("subagent").?.sandbox_reachable);
    try std.testing.expectEqual(true, builtin_tools.registry.lookup("toolbox").?.sandbox_reachable);
    try std.testing.expectEqual(true, builtin_tools.registry.lookup("monitor").?.sandbox_reachable);
    try std.testing.expectEqual(true, builtin_tools.registry.lookup("install_skill").?.sandbox_reachable);
    // codemode itself is not in the builtin registry (the tool set adds it),
    // so reachability for it cannot be asserted here.
    try std.testing.expect(builtin_tools.registry.lookup("codemode") == null);
}

fn faceIndexOf(face: []const bindings.Tool, name: []const u8) ?usize {
    for (face, 0..) |tool, index| {
        if (std.mem.eql(u8, tool.name, name)) return index;
    }
    return null;
}

test "read_tool_result joins the shipped and derived sandbox faces" {
    const registry = builtin_tools.registry;
    try std.testing.expectEqual(true, registry.lookup("read_tool_result").?.sandbox_reachable);
    // Shipped face: read_tool_result sits between read_file and run_command
    // so a script can read a truncated nested result back in the same eval.
    const closed = bridge.sandboxFace(registry, false);
    const closed_pos = faceIndexOf(closed, "read_tool_result").?;
    const closed_read_file = faceIndexOf(closed, "read_file").?;
    const closed_run_command = faceIndexOf(closed, "run_command").?;
    try std.testing.expect(closed_read_file < closed_pos);
    try std.testing.expect(closed_pos < closed_run_command);
    // Derived face: registry order, so read_tool_result lands before the
    // appended script-facing names.
    const open = bridge.sandboxFace(registry, true);
    const open_pos = faceIndexOf(open, "read_tool_result").?;
    const open_vision = faceIndexOf(open, "vision").?;
    const open_toolbox = faceIndexOf(open, "toolbox").?;
    const open_run_command = faceIndexOf(open, "run_command").?;
    try std.testing.expect(open_vision < open_pos);
    try std.testing.expect(open_pos < open_toolbox);
    try std.testing.expect(open_toolbox < open_run_command);
}

const FakeBackend = struct {
    calls: usize = 0,
    last_tool: []const u8 = "",
    last_args: [256]u8 = undefined,
    last_args_len: usize = 0,
    fail: bool = false,
    /// When set, the call returns error.InvalidToolArguments so tests can
    /// pin the message the host throws, with and without the detail.
    fail_invalid_args: bool = false,
    /// When set, the call returns error.ToolFailed (or error.ToolDenied),
    /// with arg_detail carrying the model-visible tool error text.
    fail_tool: bool = false,
    fail_denied: bool = false,
    arg_detail: []const u8 = "",
    request_cancel: ?*std.atomic.Value(bool) = null,
    shell_exit_code: i64 = 0,
    shell_output: []const u8 = "ok\n",
    shell_budget: usize = shell.default_script_shell_budget_bytes,
    shell_upstream_truncated: bool = false,

    fn call(
        raw_ctx: ?*anyopaque,
        allocator: std.mem.Allocator,
        tool: bindings.Tool,
        args_json: []const u8,
    ) anyerror![]u8 {
        const self: *FakeBackend = @ptrCast(@alignCast(raw_ctx.?));
        self.calls += 1;
        self.last_tool = tool.name;
        self.last_args_len = @min(args_json.len, self.last_args.len);
        @memcpy(self.last_args[0..self.last_args_len], args_json[0..self.last_args_len]);
        if (self.request_cancel) |flag| flag.store(true, .seq_cst);
        if (self.fail) return error.FakeToolFailure;
        if (self.fail_invalid_args) return error.InvalidToolArguments;
        if (self.fail_tool) return error.ToolFailed;
        if (self.fail_denied) return error.ToolDenied;

        // The bridge carries JSON text; parsing proves the script sent JSON.
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, args_json, .{});
        defer parsed.deinit();
        if (std.mem.eql(u8, tool.name, "run_command")) {
            return shell.encodeResultJson(allocator, self.shell_exit_code, self.shell_output, self.shell_budget, self.shell_upstream_truncated);
        }
        return allocator.dupe(u8, "{\"ok\":true}");
    }

    fn errorDetail(raw_ctx: ?*anyopaque) ?[]const u8 {
        const self: *FakeBackend = @ptrCast(@alignCast(raw_ctx.?));
        if (self.arg_detail.len == 0) return null;
        return self.arg_detail;
    }
};

test "codemode run_command returns a structured object to the script" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var fake = FakeBackend{ .shell_exit_code = 2, .shell_output = "hi\n" };
    host.setToolBackend(.{ .ctx = &fake, .call = FakeBackend.call });

    var result = try host.eval(
        \\const r = await tools.run_command({ command: "echo hi" });
        \\typeof r + "|" + r.exit_code + "|" + r.output + "|" + r.truncated
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("object|2|hi\n|false", result.value);
}

test "codemode failed and denied nested calls throw the tool error text" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var failed = FakeBackend{ .fail_tool = true, .arg_detail = "file not found" };
    host.setToolBackend(.{
        .ctx = &failed,
        .call = FakeBackend.call,
        .argument_error = FakeBackend.errorDetail,
    });
    var failed_result = try host.eval(
        \\try { await tools.call("read_file", { path: "missing" }); "did not throw"; }
        \\catch (e) { e.message; }
    );
    defer failed_result.deinit();
    try std.testing.expectEqualStrings("file not found", failed_result.value);

    var denied = FakeBackend{ .fail_denied = true, .arg_detail = "user denied the command" };
    host.setToolBackend(.{
        .ctx = &denied,
        .call = FakeBackend.call,
        .argument_error = FakeBackend.errorDetail,
    });
    var denied_result = try host.eval(
        \\try { await tools.call("run_command", { command: "rm -rf /" }); "did not throw"; }
        \\catch (e) { e.message; }
    );
    defer denied_result.deinit();
    try std.testing.expectEqualStrings("user denied the command", denied_result.value);
}

const sample_schemas = [_]bindings.ToolSchema{
    .{ .name = "glob_files", .schema_json = "{\"type\":\"function\",\"name\":\"glob_files\",\"description\":\"match files\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\"}},\"required\":[\"pattern\"]}}" },
    .{ .name = "read_file", .schema_json = "{\"type\":\"function\",\"name\":\"read_file\",\"description\":\"read a file\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}}}}" },
};

test "codemode tools.list returns schema objects with script-facing names" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    host.setToolSchemas(&sample_schemas);

    var result = try host.eval("tools.list().map(t => t.name).join(',') + '|' + typeof tools.list()[0]");
    defer result.deinit();
    try std.testing.expectEqualStrings("glob_files,read_file|object", result.value);
}

test "codemode tools.list exposes parsed input schema as parameters" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    host.setToolSchemas(&sample_schemas);

    var result = try host.eval(
        \\var t = tools.list()[0];
        \\t.description + '|' + t.parameters.properties.pattern.type + '|' + t.parameters.required[0]
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("match files|string|pattern", result.value);
}

test "codemode tools.call forwards JSON to the injected backend" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var fake = FakeBackend{};
    host.setToolBackend(.{ .ctx = &fake, .call = FakeBackend.call });

    var result = try host.eval(
        \\tools.call("read_file", JSON.stringify({ path: "notes.txt" }));
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("{\"ok\":true}", result.value);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqualStrings("read_file", fake.last_tool);
    try std.testing.expectEqualStrings("{\"path\":\"notes.txt\"}", fake.last_args[0..fake.last_args_len]);
}

test "codemode tools.call throws for a tool outside the whitelist" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var fake = FakeBackend{};
    host.setToolBackend(.{ .ctx = &fake, .call = FakeBackend.call });

    var result = try host.eval(
        \\try { await tools.call("write_file", "{}"); "did not throw"; }
        \\catch (e) { e.message; }
    );
    defer result.deinit();
    try std.testing.expect(std.mem.find(u8, result.value, "write_file") != null);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
}

test "codemode tools.call throws with the tool name when the backend fails" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var fake = FakeBackend{ .fail = true };
    host.setToolBackend(.{ .ctx = &fake, .call = FakeBackend.call });

    var result = try host.eval(
        \\try { await tools.call("grep_files", "{}"); "did not throw"; }
        \\catch (e) { e.message; }
    );
    defer result.deinit();
    try std.testing.expect(std.mem.find(u8, result.value, "grep_files") != null);
    try std.testing.expect(std.mem.find(u8, result.value, "FakeToolFailure") != null);
}

test "codemode tools.call stops before the backend when cancellation is requested" {
    var host = Host.init(std.testing.allocator, .{ .timeout_ms = 60_000 });
    defer host.deinit();
    var cancel = std.atomic.Value(bool).init(true);
    host.cancel_flag = &cancel;
    var fake = FakeBackend{};
    host.setToolBackend(.{ .ctx = &fake, .call = FakeBackend.call });

    try std.testing.expectError(error.Cancelled, host.eval("tools.call('read_file', '{}')"));
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expect(host.cancelled());
}

test "codemode tools.call cancellation during the backend stops the script" {
    var host = Host.init(std.testing.allocator, .{ .timeout_ms = 10_000 });
    defer host.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    host.cancel_flag = &cancel;
    var fake = FakeBackend{ .request_cancel = &cancel };
    host.setToolBackend(.{ .ctx = &fake, .call = FakeBackend.call });

    try std.testing.expectError(error.Cancelled, host.eval(
        \\tools.call("read_file", "{}");
        \\while (true) {}
    ));
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
}

test "codemode run_command bridge passes small output through" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var fake = FakeBackend{ .shell_exit_code = 7, .shell_output = "hello\n" };
    host.setToolBackend(.{ .ctx = &fake, .call = FakeBackend.call });

    var result = try host.eval(
        \\tools.call("run_command", JSON.stringify({ command: "printf hello" }));
    );
    defer result.deinit();

    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, result.value, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 7), object.get("exit_code").?.integer);
    try std.testing.expectEqualStrings("hello\n", object.get("output").?.string);
    try std.testing.expectEqual(false, object.get("truncated").?.bool);
    try std.testing.expectEqualStrings("run_command", fake.last_tool);
    try std.testing.expectEqualStrings("{\"command\":\"printf hello\"}", fake.last_args[0..fake.last_args_len]);
}

test "codemode run_command bridge keeps output exactly at the budget" {
    const budget = 16;
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var fake = FakeBackend{ .shell_output = "abcdefghijklmnop", .shell_budget = budget };
    host.setToolBackend(.{ .ctx = &fake, .call = FakeBackend.call });

    var result = try host.eval(
        \\tools.call("run_command", JSON.stringify({ command: "echo" }));
    );
    defer result.deinit();

    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, result.value, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqualStrings("abcdefghijklmnop", object.get("output").?.string);
    try std.testing.expectEqual(false, object.get("truncated").?.bool);
}

test "codemode run_command bridge keeps the head and tail over the budget" {
    const budget = 16;
    const head = "HEAD----";
    const tail = "----TAIL";
    var big: [128]u8 = undefined;
    @memset(&big, 'x');
    @memcpy(big[0..head.len], head);
    @memcpy(big[big.len - tail.len ..], tail);
    const omitted = big.len - budget;

    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var fake = FakeBackend{ .shell_exit_code = 3, .shell_output = &big, .shell_budget = budget };
    host.setToolBackend(.{ .ctx = &fake, .call = FakeBackend.call });

    var result = try host.eval(
        \\tools.call("run_command", JSON.stringify({ command: "yes" }));
    );
    defer result.deinit();

    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, result.value, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    const output = object.get("output").?.string;
    try std.testing.expectEqual(@as(i64, 3), object.get("exit_code").?.integer);
    try std.testing.expectEqual(true, object.get("truncated").?.bool);
    try std.testing.expect(std.mem.startsWith(u8, output, head));
    try std.testing.expect(std.mem.endsWith(u8, output, tail));
    var marker_buf: [64]u8 = undefined;
    const marker = try std.mem.print(&marker_buf, "{} bytes omitted", .{omitted});
    try std.testing.expect(std.mem.find(u8, output, marker) != null);
}

test "codemode run_command bridge merges upstream truncation alone" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var fake = FakeBackend{ .shell_output = "hello\n", .shell_upstream_truncated = true };
    host.setToolBackend(.{ .ctx = &fake, .call = FakeBackend.call });

    var result = try host.eval(
        \\tools.call("run_command", JSON.stringify({ command: "echo hello" }));
    );
    defer result.deinit();

    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, result.value, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqual(true, object.get("truncated").?.bool);
    try std.testing.expectEqualStrings("hello\n", object.get("output").?.string);
}

test "codemode run_command bridge merges upstream and budget truncation together" {
    const budget = 16;
    var big: [128]u8 = undefined;
    @memset(&big, 'x');

    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var fake = FakeBackend{ .shell_output = &big, .shell_budget = budget, .shell_upstream_truncated = true };
    host.setToolBackend(.{ .ctx = &fake, .call = FakeBackend.call });

    var result = try host.eval(
        \\tools.call("run_command", JSON.stringify({ command: "yes" }));
    );
    defer result.deinit();

    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, result.value, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqual(true, object.get("truncated").?.bool);
    var marker_buf: [64]u8 = undefined;
    const marker = try std.mem.print(&marker_buf, "{} bytes omitted", .{big.len - budget});
    try std.testing.expect(std.mem.find(u8, object.get("output").?.string, marker) != null);
}

test "codemode run_command captures more than the direct-path budget without truncation" {
    // The script budget aligns with default_script_shell_budget_bytes (1MiB),
    // so output well past the direct run_command capture limit flows through
    // with truncation false.
    const size = 128 * 1024;
    const big = try std.testing.allocator.alloc(u8, size);
    defer std.testing.allocator.free(big);
    @memset(big, 'a');

    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var fake = FakeBackend{ .shell_output = big };
    host.setToolBackend(.{ .ctx = &fake, .call = FakeBackend.call });

    var result = try host.eval(
        \\tools.call("run_command", JSON.stringify({ command: "yes" }));
    );
    defer result.deinit();

    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, result.value, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqual(false, object.get("truncated").?.bool);
    try std.testing.expectEqual(@as(usize, size), object.get("output").?.string.len);
}

test "codemode top-level await works and tools.call results are values" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var backend = FakeBackend{};
    host.setToolBackend(.{ .ctx = &backend, .call = FakeBackend.call });

    var r = try host.eval("const r = await tools.call('read_file', '{}'); typeof r");
    defer r.deinit();
    try std.testing.expectEqualStrings("string", r.value);
    try std.testing.expectEqual(@as(usize, 1), backend.calls);
}

test "tools.call accepts an object argument without JSON.stringify" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var backend = FakeBackend{};
    host.setToolBackend(.{ .ctx = &backend, .call = FakeBackend.call });
    var r = try host.eval("await tools.call('read_file', { path: 'README.md' })");
    defer r.deinit();
    try std.testing.expectEqual(@as(usize, 1), backend.calls);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, backend.last_args[0..backend.last_args_len], .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object);
    try std.testing.expectEqualStrings("README.md", parsed.value.object.get("path").?.string);
}

test "tools.call object argument that cannot stringify reports the error" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var backend = FakeBackend{};
    host.setToolBackend(.{ .ctx = &backend, .call = FakeBackend.call });
    try std.testing.expectError(error.ScriptError, host.eval("const a = {}; a.self = a; await tools.call('read_file', a)"));
    const message = host.lastExceptionMessage() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, message, "circular") != null);
    try std.testing.expectEqual(@as(usize, 0), backend.calls);
}

test "codemode script exceptions carry the message to the tool result" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();

    try std.testing.expectError(error.ScriptError, host.eval("throw new TypeError('bad args shape');"));
    // The message stays owned by the host until the next eval or deinit.
    const message = host.lastExceptionMessage() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, message, "bad args shape") != null);
}

test "codemode named functions exist for every whitelisted tool" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    host.setToolSchemas(&sample_schemas);
    var result = try host.eval(
        \\var names = [];
        \\var entries = tools.list();
        \\for (var i = 0; i < entries.length; i++) {
        \\    if (typeof tools[entries[i].name] === "function") names.push(entries[i].name);
        \\}
        \\if (names.length !== entries.length) throw new Error("missing named functions");
        \\names.join(",");
    );
    defer result.deinit();
    try std.testing.expect(result.value.len > 0);
}

test "codemode named call forwards the object like tools.call" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var fake = FakeBackend{};
    host.setToolBackend(.{ .ctx = &fake, .call = FakeBackend.call });
    var result = try host.eval(
        \\tools.read_file({ path: "notes.txt" });
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("{\"ok\":true}", result.value);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqualStrings("read_file", fake.last_tool);
    try std.testing.expectEqualStrings("{\"path\":\"notes.txt\"}", fake.last_args[0..fake.last_args_len]);
}

test "codemode named run_command reaches the backend as run_command" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var fake = FakeBackend{};
    host.setToolBackend(.{ .ctx = &fake, .call = FakeBackend.call });
    var result = try host.eval(
        \\tools.run_command({ command: "echo hi" });
    );
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqualStrings("run_command", fake.last_tool);
}

test "codemode named call runs alongside tools.call" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var fake = FakeBackend{};
    host.setToolBackend(.{ .ctx = &fake, .call = FakeBackend.call });
    var result = try host.eval(
        \\var first = tools.read_file({ path: "a.txt" });
        \\var second = tools.call("read_file", { path: "a.txt" });
        \\var both = await Promise.all([first, second]);
        \\both.length;
    );
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
}

const list_schemas = [_]bindings.ToolSchema{
    .{ .name = "glob_files", .schema_json =
    \\{"description":"match files","inputSchema":{"type":"object","properties":{"pattern":{"type":"string"}}}}
    },
    .{ .name = "write_file", .schema_json =
    \\{"description":"write a file to disk","inputSchema":{"type":"object","properties":{"path":{"type":"string"},"content":{"type":"string"}}}}
    },
};

test "searchTools and describeTool are injected globals that leave tools untouched" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    host.setToolSchemas(&list_schemas);

    var result = try host.eval(
        \\var before_keys = Object.keys(tools).join();
        \\var before_wl = JSON.stringify(tools.__codemode_whitelist);
        \\searchTools("file");
        \\describeTool("glob_files");
        \\typeof searchTools + "," + typeof describeTool + "," +
        \\(Object.keys(tools).join() === before_keys) + "," +
        \\(JSON.stringify(tools.__codemode_whitelist) === before_wl)
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("function,function,true,true", result.value);
}

test "tools.list and describeTool carry a tool's result shape" {
    const schemas = [_]bindings.ToolSchema{
        .{
            .name = "run_command",
            .schema_json =
            \\{"description":"run a command","inputSchema":{"type":"object","properties":{"command":{"type":"string"}}}}
            ,
            .result = "a JSON object: {exit_code, output, truncated}",
        },
        .{
            .name = "read_file",
            .schema_json =
            \\{"description":"read a file","inputSchema":{"type":"object","properties":{"path":{"type":"string"}}}}
            ,
        },
    };
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    host.setToolSchemas(&schemas);

    var result = try host.eval(
        \\var described = describeTool("run_command");
        \\var listed = tools.list();
        \\var plain = listed.filter(function (entry) { return entry.name === "read_file"; })[0];
        \\var hint = "result" in described ? described.result : "";
        \\[
        \\  hint.indexOf("exit_code") >= 0 && hint.indexOf("output_delta") < 0,
        \\  typeof listed[0].result === "string",
        \\  plain.result === undefined
        \\].join(",")
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("true,true,true", result.value);
}

test "tools.list stays unfiltered and unannotated" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    host.setToolSchemas(&list_schemas);

    var result = try host.eval(
        \\var list = tools.list();
        \\var extra = Object.getOwnPropertyNames(list).filter(function (p) { return p !== "0" && p !== "1" && p !== "length"; }).join();
        \\list.length + "|" + extra + "|" + (("omitted" in list) || ("hint" in list))
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("2||false", result.value);
}

test "searchTools returns fresh objects and finds a tool by description" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    host.setToolSchemas(&list_schemas);

    var result = try host.eval(
        \\var first = searchTools("write a file");
        \\var hit = first.find(function (h) { return h.name === "write_file"; });
        \\first.length + "|" + (hit !== undefined) + "|" + (typeof hit.description === "string") + "|" +
        \\(function () { first[0].name = "mutated"; return searchTools("write")[0].name !== "mutated"; })()
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("1|true|true|true", result.value);
}

test "searchTools validates the query and the limit option" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    host.setToolSchemas(&list_schemas);

    var result = try host.eval(
        \\var results = [];
        \\function probe(fn) { try { fn(); results.push("ok"); } catch (e) { results.push(e.name); } }
        \\probe(() => searchTools(42));
        \\probe(() => searchTools("file", { limit: 0 }));
        \\probe(() => searchTools("file", { limit: -1 }));
        \\probe(() => searchTools("file", { limit: 1.5 }));
        \\probe(() => searchTools("file", { limit: "8" }));
        \\probe(() => searchTools("file", { limit: 1 }));
        \\results.join()
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("TypeError,TypeError,TypeError,TypeError,TypeError,ok", result.value);
}

test "searchTools limit errors split shape from the maximum" {
    // F6: a positive integer over the cap is not a shape error. The old
    // probe test keeps covering the TypeError shape; this one pins the
    // message text for each side of the split, including the Infinity
    // case that must report the shape message, and the 65536 boundary
    // that stays allowed.
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    host.setToolSchemas(&list_schemas);

    var result = try host.eval(
        \\var results = [];
        \\function probe(fn) { try { fn(); results.push("ok"); } catch (e) { results.push(e.message); } }
        \\probe(() => searchTools("file", { limit: 0 }));
        \\probe(() => searchTools("file", { limit: 100000 }));
        \\probe(() => searchTools("file", { limit: 65536 }));
        \\probe(() => searchTools("file", { limit: Infinity }));
        \\probe(() => searchTools("file", { limit: -1 }));
        \\results.join()
    );
    defer result.deinit();
    try std.testing.expectEqualStrings(
        "searchTools limit must be a positive integer" ++
            ",searchTools limit must not exceed 65536" ++
            ",ok,searchTools limit must be a positive integer" ++
            ",searchTools limit must be a positive integer",
        result.value,
    );
}

test "searchTools defaults the limit to eight" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var schemas: [10]bindings.ToolSchema = undefined;
    var names: [10][]const u8 = undefined;
    var bufs: [10][64]u8 = undefined;
    var json_bufs: [10][96:0]u8 = undefined;
    for (0..10) |i| {
        names[i] = try std.mem.print(&bufs[i], "tool_{d}", .{i});
        const json = try std.mem.printSentinel(&json_bufs[i], "{{\"description\":\"common haystack\"}}", .{}, 0);
        schemas[i] = .{ .name = names[i], .schema_json = json };
    }
    host.setToolSchemas(&schemas);

    var result = try host.eval("searchTools(\"haystack\").length");
    defer result.deinit();
    try std.testing.expectEqualStrings("8", result.value);
}

test "describeTool returns the same shape as a tools.list element" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    host.setToolSchemas(&list_schemas);

    var result = try host.eval(
        \\var described = describeTool("glob_files");
        \\var listed = tools.list()[0];
        \\JSON.stringify(described) === JSON.stringify(listed)
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("true", result.value);
}

test "describeTool throws a TypeError with suggestions for an unknown name" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    host.setToolSchemas(&list_schemas);

    var result = try host.eval(
        \\try { describeTool("glob_filez"); "did not throw"; }
        \\catch (e) { e.name + "|" + (e.message.indexOf("glob_files") >= 0) + "|" + (e.message.indexOf("searchTools") >= 0) }
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("TypeError|true|true", result.value);
}

test "describeTool covers every tool on the face" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    host.setToolSchemas(&list_schemas);

    var result = try host.eval(
        \\var described = describeTool("write_file");
        \\described.name + "|" + (typeof described.description === "string") + "|" +
        \\(typeof described.parameters === "object") + "|" +
        \\(typeof described.parameters.properties.content === "object")
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("write_file|true|true|true", result.value);
}

const call_face = [_]bindings.Tool{
    .{ .name = "glob_files" },
    .{ .name = "write_file" },
};

test "a tool on the face is callable and searchable" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    host.setToolFace(&call_face);
    host.setToolSchemas(&list_schemas);
    var fake = FakeBackend{};
    host.setToolBackend(.{ .ctx = &fake, .call = FakeBackend.call });

    var result = try host.eval(
        \\var listed = tools.list().map(function (e) { return e.name; });
        \\var out = [];
        \\out.push(listed.join());
        \\out.push(listed.indexOf("write_file") >= 0);
        \\out.push(await tools.call("write_file", { path: "notes.txt" }));
        \\out.push(await tools.write_file({ path: "notes.txt" }));
        \\out.push(searchTools("write").some(function (h) { return h.name === "write_file"; }));
        \\out.join("|")
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("glob_files,write_file|true|{\"ok\":true}|{\"ok\":true}|true", result.value);
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    try std.testing.expectEqualStrings("write_file", fake.last_tool);
}

// ISSUE-24 and ISSUE-25: failure feedback wording the model can act on.
// These tests pin the exact strings; changing one means changing the pin.

// pi's script body is an async function, so a top-level return supplies the
// completion value like any other return.
test "codemode top-level return supplies the completion value" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();

    var result = try host.eval("var a = 1;\nreturn a;");
    defer result.deinit();
    try std.testing.expectEqualStrings("1", result.value);
}

test "codemode exit ends successfully with earlier output and store writes" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();

    var result = try host.eval(
        \\text("before");
        \\store("k", 1);
        \\exit();
        \\text("after");
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("undefined", result.value);
    try std.testing.expectEqualStrings("before", result.text);
    const writes = (try host.storeWritesJson(std.testing.allocator)) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(writes);
    try std.testing.expect(std.mem.find(u8, writes, "\"set\"") != null);
    try std.testing.expect(std.mem.find(u8, writes, "\"k\"") != null);
}

test "codemode exit stays terminal when the script catches its throw" {
    var host = Host.init(std.testing.allocator, .{ .timeout_ms = 2000 });
    defer host.deinit();

    var result = try host.eval(
        \\text("before");
        \\try { exit(); } catch (e) {}
        \\text("after");
        \\store("late", 2);
        \\while (true) {}
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("undefined", result.value);
    try std.testing.expectEqualStrings("before", result.text);
    try std.testing.expect((try host.storeWritesJson(std.testing.allocator)) == null);
}

test "codemode exit in a detached promise ends a script waiting forever" {
    var host = Host.init(std.testing.allocator, .{ .timeout_ms = 2000 });
    defer host.deinit();

    var result = try host.eval(
        \\Promise.resolve().then(function () {
        \\    exit();
        \\    while (true) {}
        \\});
        \\await new Promise(function () {});
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("undefined", result.value);
    try std.testing.expectEqualStrings("", result.text);
}

test "codemode ALL_TOOLS lists full script tool entries and freezes them" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    host.setToolSchemas(&sample_schemas);

    var result = try host.eval(
        \\ALL_TOOLS.map(function (t) {
        \\    return Object.keys(t).sort().join("+") + ":" + t.name + ":" + t.description +
        \\        ":" + t.parameters.properties[Object.keys(t.parameters.properties)[0]].type +
        \\        ":" + Object.isFrozen(t) + ":" + Object.isFrozen(ALL_TOOLS);
        \\}).join("|")
    );
    defer result.deinit();
    try std.testing.expectEqualStrings(
        "description+name+parameters:glob_files:match files:string:true:true|" ++
            "description+name+parameters:read_file:read a file:string:true:true",
        result.value,
    );
}

test "codemode searchTools hits carry the schema and result hint" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    host.setToolSchemas(&sample_schemas);

    var result = try host.eval(
        \\var h = searchTools("file")[0];
        \\h.name + "|" + h.description + "|" + h.parameters.properties.path.type + "|" + typeof h.result
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("read_file|read a file|string|undefined", result.value);
}

test "codemode syntax errors name the failing line and column" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();

    try std.testing.expectError(error.ScriptError, host.eval("const o = {\n  a: ,\n};"));
    const message = host.lastExceptionMessage() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(
        "SyntaxError: unexpected token in expression: ',' (codemode.js:2:6)",
        message,
    );
}

test "codemode missing globals explain the QuickJS sandbox" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();

    try std.testing.expectError(error.ScriptError, host.eval("require('fs');"));
    const message = host.lastExceptionMessage() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(
        "ReferenceError: require is not defined. " ++
            "QuickJS sandbox: no Node.js APIs (require, setTimeout, process); " ++
            "tools go through tools.call(\"name\", args) or tools.<name>(args)",
        message,
    );
}

test "codemode calling a missing tools method shows the call shape" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();

    try std.testing.expectError(error.ScriptError, host.eval("tools.fetch({});"));
    const message = host.lastExceptionMessage() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(
        "TypeError: not a function. " ++
            "if the callee was a tool, use tools.call(\"name\", args); " ++
            "tools.list() names the callable tools",
        message,
    );
}

test "codemode shape trap on an un-awaited result names await and try/catch" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var fake = FakeBackend{};
    host.setToolBackend(.{ .ctx = &fake, .call = FakeBackend.call });

    try std.testing.expectError(error.ScriptError, host.eval(
        \\const r = tools.call("read_file", "{}");
        \\r.missing.x;
    ));
    const message = host.lastExceptionMessage() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(
        "TypeError: cannot read property 'x' of undefined. " ++
            "tool calls return Promises; await tools.<name>(args) before reading fields; failures reject with Error, so use try/catch",
        message,
    );
}

// ISSUE-43: searchTools is a global; the tools. prefix form must get the
// directed hint, not the generic tools.call advice that misleads here.
test "codemode tools.searchTools misprefix names the global form" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();

    try std.testing.expectError(error.ScriptError, host.eval("tools.searchTools(\"x\");"));
    const message = host.lastExceptionMessage() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(
        "TypeError: not a function. " ++
            "searchTools is a global function; call it without the tools. prefix",
        message,
    );
}

// ISSUE-43: tools.call returns a Promise, so .then on it reaches the resolved
// tool result without the old synchronous-value error.
test "codemode then on a nested result receives the resolved value" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var fake = FakeBackend{};
    host.setToolBackend(.{ .ctx = &fake, .call = FakeBackend.call });

    var result = try host.eval(
        \\var out = "";
        \\await tools.call("read_file", "{}").then(function (value) { out = "then:" + value; });
        \\out
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("then:{\"ok\":true}", result.value);
}

// ISSUE-39 negative: an ordinary undefined read with no nested call in
// this eval must not collect the JSON-string hint.
test "codemode undefined read without a nested call keeps the bare message" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();

    try std.testing.expectError(error.ScriptError, host.eval("var o; o.x;"));
    const message = host.lastExceptionMessage() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(
        "TypeError: cannot read property 'x' of undefined",
        message,
    );
}

// ISSUE-43 negative: a needle in a comment on another line, or a longer
// identifier on the failing line, must not trigger the directed hint.
test "codemode misprefix needle off the failing line keeps the generic shape" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    const generic =
        "TypeError: not a function. " ++
        "if the callee was a tool, use tools.call(\"name\", args); " ++
        "tools.list() names the callable tools";

    try std.testing.expectError(error.ScriptError, host.eval(
        \\// do not write tools.searchTools here
        \\tools.fetch({});
    ));
    const commented = host.lastExceptionMessage() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(generic, commented);

    try std.testing.expectError(error.ScriptError, host.eval("tools.storeX = 1; tools.fetch({});"));
    const boundary = host.lastExceptionMessage() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(generic, boundary);
}

// ISSUE-43 negative: .then on a plain string with no nested call keeps the
// generic advice; the Promise hint is gated on a real tool result.
test "codemode then without a nested call keeps the generic shape" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();

    try std.testing.expectError(error.ScriptError, host.eval("var s = \"x\"; s.then(function(){});"));
    const message = host.lastExceptionMessage() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(
        "TypeError: not a function. " ++
            "if the callee was a tool, use tools.call(\"name\", args); " ++
            "tools.list() names the callable tools",
        message,
    );
}

test "codemode then on an awaited nested result explains Promise placement" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var fake = FakeBackend{};
    host.setToolBackend(.{ .ctx = &fake, .call = FakeBackend.call });

    try std.testing.expectError(error.ScriptError, host.eval(
        \\var r = await tools.call("read_file", "{}");
        \\r.then(function () {});
    ));
    const message = host.lastExceptionMessage() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(
        "TypeError: not a function. " ++
            ".then/.catch belong on the Promise returned by the tool call, before await; " ++
            "the awaited result is not a Promise",
        message,
    );
}

test "codemode tools.call unknown name suggests close tool names" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var fake = FakeBackend{};
    host.setToolBackend(.{ .ctx = &fake, .call = FakeBackend.call });
    host.setToolSchemas(&sample_schemas);

    var result = try host.eval(
        \\try { await tools.call("read_fil", "{}"); "did not throw"; }
        \\catch (e) { e.message; }
    );
    defer result.deinit();
    try std.testing.expectEqualStrings(
        "unknown codemode tool: read_fil. did you mean: read_file, glob_files?. " ++
            "use searchTools(\"read_fil\") to discover tools",
        result.value,
    );
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
}

test "codemode tools.call argument failure carries the field detail" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var fake = FakeBackend{
        .fail_invalid_args = true,
        .arg_detail = "run_command requires field \"command\"; received fields: cmd",
    };
    host.setToolBackend(.{
        .ctx = &fake,
        .call = FakeBackend.call,
        .argument_error = FakeBackend.errorDetail,
    });

    var result = try host.eval(
        \\try { await tools.call("run_command", "{}"); "did not throw"; }
        \\catch (e) { e.message; }
    );
    defer result.deinit();
    try std.testing.expectEqualStrings(
        "codemode tool run_command failed: InvalidToolArguments: " ++
            "run_command requires field \"command\"; received fields: cmd",
        result.value,
    );
}

test "codemode tools.call argument failure without detail stays plain" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var fake = FakeBackend{ .fail_invalid_args = true };
    host.setToolBackend(.{
        .ctx = &fake,
        .call = FakeBackend.call,
        .argument_error = FakeBackend.errorDetail,
    });

    var result = try host.eval(
        \\try { await tools.call("run_command", "{}"); "did not throw"; }
        \\catch (e) { e.message; }
    );
    defer result.deinit();
    try std.testing.expectEqualStrings(
        "codemode tool run_command failed: InvalidToolArguments",
        result.value,
    );
}

test "codemode eval reports the compile stage for unparsable scripts" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();

    try std.testing.expectError(error.ScriptError, host.eval("const x = ;"));
    try std.testing.expectEqual(host_mod.ErrorStage.compile, host.lastExceptionStage());
    // The next eval resets the stage: a script that runs and throws is
    // runtime, and every eval starts counted as one.
    try std.testing.expectError(error.ScriptError, host.eval("throw new Error('boom');"));
    try std.testing.expectEqual(host_mod.ErrorStage.runtime, host.lastExceptionStage());
}

test "codemode throwing an empty string keeps the runtime stage and no text" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();

    try std.testing.expectError(error.ScriptError, host.eval("throw '';"));
    try std.testing.expectEqualStrings("", host.lastExceptionMessage() orelse "<nil>");
    try std.testing.expectEqual(host_mod.ErrorStage.runtime, host.lastExceptionStage());
}

// T-31b (ISSUE-31 A): a SyntaxError whose script still carries a residual
// JSON escape (backslash-quote at code token level) gets one directed line
// telling the model to write the quote directly. The scan only runs after a
// SyntaxError, so a legal escaped string literal that compiles never reaches it.
test "codemode syntax error from a JSON escape leak names the fix" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    // The issue's typical sample after one arguments_json decode: the
    // object key and value still carry backslash-quote at code level.
    try std.testing.expectError(error.ScriptError, host.eval("const o = {command\\\": \\\"ls\\\"};"));
    const message = host.lastExceptionMessage() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.startsWith(u8, message, "SyntaxError:"));
    try std.testing.expect(std.mem.find(u8, message, "JSON escape") != null);
    try std.testing.expect(std.mem.find(u8, message, "write \" directly") != null);
}

test "codemode plain syntax error without an escape leak gets no escape hint" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    try std.testing.expectError(error.ScriptError, host.eval("const o = {\n  a: ,\n};"));
    const message = host.lastExceptionMessage() orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.startsWith(u8, message, "SyntaxError:"));
    try std.testing.expect(std.mem.find(u8, message, "JSON escape") == null);
}

test "codemode legal escaped string literal compiles without an escape hint" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    // A legal JS string literal containing backslash-quote compiles fine; the
    // escape scan never runs because there is no SyntaxError.
    var result = try host.eval("text(\"a\\\"b\");");
    defer result.deinit();
    try std.testing.expectEqualStrings("a\"b", result.text);
    try std.testing.expect(host.lastExceptionMessage() == null);
}

// T-13 (ISSUE-13): store()/load() keep JSON values across codemode calls,
// with pi 1.5.1 semantics (pi-codemode prelude-source.js store/load,
// execute.js readCodemodeStore and the ok-only appendEntry).

test "codemode store/load keep JSON values within one eval" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var result = try host.eval(
        \\store("s", "text"); store("n", 42); store("b", true); store("nil", null);
        \\store("obj", {a: [1, 2, {x: "y"}]});
        \\JSON.stringify([load("s"), load("n"), load("b"), load("nil"), load("obj"), load("missing")])
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("[\"text\",42,true,null,{\"a\":[1,2,{\"x\":\"y\"}]},null]", result.value);
}

test "codemode store(key, undefined) deletes the key" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var result = try host.eval(
        \\store("k", 1); store("k", undefined); typeof load("k")
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("undefined", result.value);
}

test "codemode store/load reject non-string keys like pi" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var result = try host.eval(
        \\try { store(1, 2); "no throw"; } catch (e) { e.name + ": " + e.message; }
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("TypeError: store() key must be a string", result.value);
    var loaded = try host.eval(
        \\try { load(1); "no throw"; } catch (e) { e.name + ": " + e.message; }
    );
    defer loaded.deinit();
    try std.testing.expectEqualStrings("TypeError: load() key must be a string", loaded.value);
}

test "codemode store rejects non-JSON values like pi" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var result = try host.eval(
        \\const a = {}; a.self = a;
        \\const out = [];
        \\for (const v of [a, function () {}, Symbol("s"), 1n]) {
        \\    try { store("k", v); out.push("no throw"); }
        \\    catch (e) { out.push(e.name + "|" + (e.message.indexOf("not JSON-serializable") !== -1)); }
        \\}
        \\out.join(",")
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("TypeError|true,TypeError|true,TypeError|true,TypeError|true", result.value);
}

test "codemode store enforces pi's value and total caps" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var result = try host.eval(
        \\const v = "x".repeat(256 * 1024 - 2);
        \\try { store("big", v + "xx"); "no throw"; }
        \\catch (e) { e.name + "|" + (e.message.indexOf("more than the limit of 262144") !== -1); }
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("RangeError|true", result.value);
    var full = try host.eval(
        \\const w = "x".repeat(256 * 1024 - 2);
        \\store("k0", w); store("k1", w); store("k2", w);
        \\try { store("k3", w); "no throw"; }
        \\catch (e) { e.name + "|" + (e.message.indexOf("store is full") === 0); }
    );
    defer full.deinit();
    try std.testing.expectEqualStrings("RangeError|true", full.value);
    // Deleting a key frees its quota, as pi's storedChars accounting does.
    var freed = try host.eval(
        \\const u = "x".repeat(256 * 1024 - 2);
        \\store("k0", undefined); store("k3", u); typeof load("k3")
    );
    defer freed.deinit();
    try std.testing.expectEqualStrings("string", freed.value);
}

test "codemode store starts from the injected session map and buffers writes" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    host.store_initial = "{\"a\":1}";
    var result = try host.eval(
        \\store("b", 2); load("a")
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("1", result.value);
    const writes = try host.storeWritesJson(std.testing.allocator);
    defer if (writes) |w| std.testing.allocator.free(w);
    try std.testing.expectEqualStrings("{\"set\":{\"b\":2},\"delete\":[]}", writes.?);
    // A fresh eval starts again from the injected map: the previous eval's
    // buffered writes are gone, and an eval without writes reports none.
    var second = try host.eval("typeof load(\"b\")");
    defer second.deinit();
    try std.testing.expectEqualStrings("undefined", second.value);
    const none = try host.storeWritesJson(std.testing.allocator);
    try std.testing.expect(none == null);
}

test "codemode store writes keep the last write per key" {
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var result = try host.eval(
        \\store("x", 1); store("x", 2); store("y", 3); store("y", undefined); store("z", undefined); 0
    );
    defer result.deinit();
    const writes = try host.storeWritesJson(std.testing.allocator);
    defer if (writes) |w| std.testing.allocator.free(w);
    try std.testing.expectEqualStrings("{\"set\":{\"x\":2},\"delete\":[\"y\",\"z\"]}", writes.?);
}

const AsyncFakeBackend = struct {
    mutex: std.Io.Mutex = .init,
    active: usize = 0,
    max_active: usize = 0,

    fn call(_: ?*anyopaque, allocator: std.mem.Allocator, _: bindings.Tool, _: []const u8) anyerror![]u8 {
        return allocator.dupe(u8, "sync");
    }

    fn outcome(
        raw_ctx: ?*anyopaque,
        allocator: std.mem.Allocator,
        _: bindings.Tool,
        args_json: []const u8,
    ) anyerror!bindings.CallOutcome {
        const self: *AsyncFakeBackend = @ptrCast(@alignCast(raw_ctx.?));
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        self.active += 1;
        if (self.active > self.max_active) self.max_active = self.active;
        self.mutex.unlock(io);
        defer {
            self.mutex.lockUncancelable(io);
            self.active -= 1;
            self.mutex.unlock(io);
        }
        io_mod.sleep(250 * std.time.ns_per_ms);
        if (std.mem.find(u8, args_json, "fail") != null) {
            return .{ .ok = false, .err = error.ToolFailed, .detail = try allocator.dupe(u8, "async boom") };
        }
        return .{ .ok = true, .value = try allocator.dupe(u8, args_json) };
    }

    fn concurrent(_: ?*anyopaque, _: bindings.Tool) bool {
        return true;
    }
};

test "codemode promise calls overlap on concurrent worker tasks" {
    var host = Host.init(std.testing.allocator, .{ .timeout_ms = 5000 });
    defer host.deinit();
    var fake = AsyncFakeBackend{};
    host.setToolBackend(.{
        .ctx = &fake,
        .call = AsyncFakeBackend.call,
        .call_outcome = AsyncFakeBackend.outcome,
        .can_run_concurrently = AsyncFakeBackend.concurrent,
    });
    const start = io_mod.milliTimestamp();
    var result = try host.eval(
        \\const results = await Promise.all([tools.read_file({id:1}), tools.read_file({id:2}), tools.read_file({id:3})]);
        \\results.join(",");
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("{\"id\":1},{\"id\":2},{\"id\":3}", result.value);
    const elapsed = io_mod.milliTimestamp() - start;
    // Serial execution would take at least 3 * 250ms; overlap stays well under.
    try std.testing.expect(elapsed < 650);
    try std.testing.expect(fake.max_active >= 2);
}

test "codemode async rejections keep their per-call detail across threads" {
    var host = Host.init(std.testing.allocator, .{ .timeout_ms = 5000 });
    defer host.deinit();
    var fake = AsyncFakeBackend{};
    host.setToolBackend(.{
        .ctx = &fake,
        .call = AsyncFakeBackend.call,
        .call_outcome = AsyncFakeBackend.outcome,
        .can_run_concurrently = AsyncFakeBackend.concurrent,
    });
    var result = try host.eval(
        \\const settled = await Promise.allSettled([
        \\  tools.read_file({ ok: 1 }),
        \\  tools.read_file({ fail: 1 }),
        \\]);
        \\settled[0].status + ":" + settled[0].value + ":" + settled[1].status + ":" + settled[1].reason.message;
    );
    defer result.deinit();
    try std.testing.expectEqualStrings("fulfilled:{\"ok\":1}:rejected:async boom", result.value);
}

test "codemode api namespace proxy and describeNamespace cover MCP style tools" {
    const schemas = [_]bindings.ToolSchema{
        .{
            .name = "mcp__fixture__echo",
            .schema_json = "{\"description\":\"Echo a message back. Extra detail.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"message\":{\"type\":\"string\"}},\"required\":[\"message\"]}}",
            .namespace = "mcp__fixture",
        },
        .{
            .name = "read_file",
            .schema_json = "{\"description\":\"Read a file.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}},\"required\":[\"path\"]}}",
        },
    };
    const face = [_]bindings.Tool{
        .{ .name = "read_file" },
        .{ .name = "mcp__fixture__echo" },
    };
    var host = Host.init(std.testing.allocator, .{});
    defer host.deinit();
    var fake = FakeBackend{};
    host.setToolBackend(.{ .ctx = &fake, .call = FakeBackend.call });
    host.setToolFace(&face);
    host.setToolSchemas(&schemas);

    var result = try host.eval(
        \\const ns = describeNamespace("Fixture");
        \\const sig = api("fixture");
        \\const full = api("mcp__fixture__echo");
        \\const direct = tools.mcp.fixture.echo({ message: "hi" });
        \\const comparable = tools.MCP__Fixture__Echo({ message: "yo" });
        \\const searched = searchTools("echo", { namespace: "fixture" });
        \\const picked = await Promise.all([direct, comparable]);
        \\[
        \\  ns.name,
        \\  ns.tools.join(","),
        \\  sig.indexOf("mcp__fixture__echo") >= 0,
        \\  sig.indexOf("message: string") >= 0,
        \\  full.indexOf("Extra detail.") >= 0,
        \\  picked[0],
        \\  picked[1],
        \\  searched.length,
        \\  searched[0].name,
        \\].join("|");
    );
    defer result.deinit();
    try std.testing.expectEqualStrings(
        "mcp__fixture|mcp__fixture__echo|true|true|true|{\"ok\":true}|{\"ok\":true}|1|mcp__fixture__echo",
        result.value,
    );
}
