//! The tools that start programs on this machine: a script through a shell,
//! and a program by the arguments it is given.
//!
//! Both are the gateway's own tools, so they run here, on the machine the
//! gateway runs on, and a web agent can do the work a person would do at a
//! terminal. Which of them may run is a switch the dispatch checks before a
//! handler is reached, which is why nothing here asks whether it is allowed:
//! a handler runs what it was asked to run, and says what came of it.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const json = @import("json_util.zig");
const api = @import("builtin_api.zig");

/// Whether the unsafe tier is on, so a program outside the safe list may run.
/// The dispatch writes this around a call, under a lock of its own.
pub var allow_unsafe: bool = false;

/// The most bytes kept from one of a child's pipes. Past this the rest is
/// dropped rather than refused: a program that writes without end must not
/// fill the gateway's memory, and the answer is cut to a readable size
/// anyway.
const max_capture_bytes: usize = @max(api.max_command_output_chars * 4, 1048576);

/// The window a pipe is read through.
const read_window: usize = 64 * 1024;

/// The code a command that ran too long is reported with, the way a shell
/// reports a command it had to stop.
const timeout_exit_code: i64 = 124;

/// The tools this module offers.
pub const tools: []const api.Tool = &.{
    .{
        .name = "run_shell",
        .title = "Run shell",
        .description = "Run shell script in allowed roots.",
        .tier = .unsafe_shell,
        .schema =
        \\{"type":"object","properties":{"command":{"type":"string","minLength":1},"cwd":{"type":"string"},"workdir":{"type":"string","description":"cwd alias."},"shell":{"type":"string","enum":["auto","pwsh","powershell","cmd","gitbash"]},"timeoutMs":{"type":"integer","minimum":1000,"maximum":120000}},"required":["command"],"additionalProperties":false}
        ,
        .call = runShell,
    },
    .{
        .name = "run_command",
        .title = "Run command",
        .description = "Run executable argv array without shell in allowed roots.",
        .tier = .shell,
        .schema =
        \\{"type":"object","properties":{"command":{"type":"array","items":{"type":"string"},"minItems":1,"description":"Argv array."},"cwd":{"type":"string"},"timeoutMs":{"type":"integer","minimum":1000,"maximum":120000}},"required":["command"],"additionalProperties":false}
        ,
        .call = runCommand,
    },
};

/// Runs a script through a shell.
fn runShell(ctx: api.Context, args: json.Value) api.Outcome {
    const named = json.getString(args, "cwd") orelse json.getString(args, "workdir") orelse ".";
    const work_dir = api.resolvePath(ctx, named, true) catch |err| {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
    };
    const script = json.getString(args, "command") orelse "";

    if (comptime builtin.os.tag == .windows) {
        return api.fail(ctx, "run_shell is not supported on this platform yet.", .{});
    }

    // A named shell is a Windows thing: here the script always runs under the
    // shell the machine has.
    if (json.getString(args, "shell")) |name| {
        if (!std.mem.eql(u8, name, "auto")) {
            return api.fail(ctx, "Shell \"{s}\" is only supported on Windows.", .{name});
        }
    }

    const shell = pickShell(ctx);
    // The script moves to the working directory itself, so it lands there
    // however the shell was started.
    const wrapped = std.fmt.allocPrint(ctx.a, "cd \"$NANOMCP_WORKDIR\" || exit 1\n{s}", .{script}) catch {
        return api.fail(ctx, "the tool failed", .{});
    };

    var env = api.childEnv(ctx, &.{}) catch {
        return api.fail(ctx, "the tool failed", .{});
    };
    // A script that prints anything has to be able to say it in the user's
    // own encoding, and the working directory is named so the script can
    // find it even if it changes directory itself.
    if (env.get("LANG") == null) env.put("LANG", "en_US.UTF-8") catch {};
    env.put("PYTHONIOENCODING", "utf-8") catch {};
    env.put("NANOMCP_WORKDIR", work_dir) catch {};

    const argv = [_][]const u8{ shell, "-lc", wrapped };
    const timeout_ms = effectiveTimeout(args);
    const result = runChild(ctx, &argv, work_dir, &env, timeout_ms) catch |err| {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
    };

    var payload: json.J = .object(ctx.a);
    payload.put("shell", .str(ctx.a, std.fs.path.basename(shell)));
    payload.put("cwd", .str(ctx.a, work_dir));
    payload.put("exitCode", .int(ctx.a, result.exit_code));
    payload.put("timedOut", .boolean(ctx.a, result.timed_out));
    payload.put("stdout", outputJson(ctx, result.stdout));
    payload.put("stderr", outputJson(ctx, result.stderr));
    return api.okJson(ctx, payload.v);
}

/// Runs a program by the arguments it is given, with no shell to interpret
/// them.
fn runCommand(ctx: api.Context, args: json.Value) api.Outcome {
    const items = json.getArray(args, "command") orelse json.Array.init(ctx.a);
    const argv = ctx.a.alloc([]const u8, items.items.len) catch {
        return api.fail(ctx, "the tool failed", .{});
    };
    for (items.items, 0..) |item, i| {
        argv[i] = switch (item) {
            .string => |text| text,
            else => "",
        };
    }

    // A program outside the safe list may do anything this account can, so
    // it needs the tier that says so.
    if (argv.len > 0 and !api.isSafeExecutable(argv[0]) and !allow_unsafe) {
        return api.fail(ctx, "Executable \"{s}\" is not in the safe list. Enable the shell-script tier for trusted sessions.", .{argv[0]});
    }

    const work_dir = api.resolvePath(ctx, json.getString(args, "cwd") orelse ".", true) catch |err| {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
    };
    var env = api.childEnv(ctx, &.{}) catch {
        return api.fail(ctx, "the tool failed", .{});
    };

    const timeout_ms = effectiveTimeout(args);
    const result = runChild(ctx, argv, work_dir, &env, timeout_ms) catch |err| {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
    };

    var payload: json.J = .object(ctx.a);
    payload.put("command", .strings(ctx.a, argv));
    payload.put("cwd", .str(ctx.a, work_dir));
    payload.put("exitCode", .int(ctx.a, result.exit_code));
    payload.put("stdout", outputJson(ctx, result.stdout));
    payload.put("stderr", outputJson(ctx, result.stderr));
    return api.okJson(ctx, payload.v);
}

/// The shell a script runs under: the first of the usual ones that is there,
/// so a machine without bash still runs a script.
fn pickShell(ctx: api.Context) []const u8 {
    const candidates = [_][]const u8{ "/bin/bash", "/usr/bin/bash", "/bin/zsh", "/bin/sh" };
    for (candidates) |path| {
        if (Io.Dir.accessAbsolute(ctx.io, path, .{})) |_| {
            return path;
        } else |_| {}
    }
    return "sh";
}

/// How long a command may run: what the caller asked for, within the bounds
/// the gateway allows.
fn effectiveTimeout(args: json.Value) i64 {
    const asked = json.getInt(args, "timeoutMs") orelse api.command_timeout_ms;
    return std.math.clamp(asked, api.min_timeout_ms, api.max_timeout_ms);
}

/// What a command wrote, as the payload carries it.
fn outputJson(ctx: api.Context, text: []const u8) json.J {
    return api.truncatedJson(ctx.a, api.truncateText(ctx.a, text, api.max_command_output_chars));
}

/// What a child left behind: how it ended, and what it said.
const ChildResult = struct {
    exit_code: i64,
    timed_out: bool,
    stdout: []const u8,
    stderr: []const u8,
};

/// Runs a child with both of its pipes read while it runs, and stops it when
/// it takes longer than it is allowed to.
fn runChild(
    ctx: api.Context,
    argv: []const []const u8,
    work_dir: []const u8,
    env: *std.process.Environ.Map,
    timeout_ms: i64,
) !ChildResult {
    var child = try std.process.spawn(ctx.io, .{
        .argv = argv,
        .cwd = .{ .path = work_dir },
        .environ_map = env,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        // A bare name is looked for on PATH, so a program the user has
        // installed can be started by its name.
        .expand_arg0 = .expand,
        // The child leads a group of its own, so a timeout can take down
        // what it started as well, and not only the process itself.
        .pgid = 0,
    });
    const target = child.id.?;

    var stdout_capture: Capture = .{ .bytes = try ctx.a.alloc(u8, max_capture_bytes) };
    var stderr_capture: Capture = .{ .bytes = try ctx.a.alloc(u8, max_capture_bytes) };
    const out_window = try ctx.a.alloc(u8, read_window);
    const err_window = try ctx.a.alloc(u8, read_window);
    const out_scratch = try ctx.a.alloc(u8, read_window);
    const err_scratch = try ctx.a.alloc(u8, read_window);

    // The pipes are read on threads of their own: a child that fills one
    // while the other is being read would otherwise wait for ever.
    const out_thread = std.Thread.spawn(.{}, drainPipe, .{ child.stdout.?, ctx.io, out_window, out_scratch, &stdout_capture }) catch {
        child.kill(ctx.io);
        return error.OutOfMemory;
    };
    const err_thread = std.Thread.spawn(.{}, drainPipe, .{ child.stderr.?, ctx.io, err_window, err_scratch, &stderr_capture }) catch {
        child.kill(ctx.io);
        out_thread.join();
        return error.OutOfMemory;
    };

    var watchdog: Watchdog = .{ .io = ctx.io, .target = target, .timeout_ms = timeout_ms };
    // Without a watchdog a command that never ends would never be stopped,
    // so a thread that cannot be started stops the command now rather than
    // leaving it running with nothing to watch it.
    watchdog.arm() catch {
        child.kill(ctx.io);
        out_thread.join();
        err_thread.join();
        return error.OutOfMemory;
    };

    // The pipes are read to their end before the child is waited for:
    // waiting for a child closes them, and what it wrote would be lost.
    out_thread.join();
    err_thread.join();

    const term = child.wait(ctx.io) catch |err| {
        _ = watchdog.finish();
        return err;
    };
    const fired = watchdog.finish();

    // A child that was stopped for taking too long is reported as such, and
    // not as an exit of its own.
    const timed_out = fired and term != .exited;
    const exit_code: i64 = if (timed_out)
        timeout_exit_code
    else switch (term) {
        .exited => |code| code,
        else => 1,
    };

    var stderr_text = stderr_capture.text();
    if (timed_out and stderr_text.len == 0) {
        stderr_text = std.fmt.allocPrint(ctx.a, "Command timed out after {d}ms.", .{timeout_ms}) catch stderr_text;
    }

    return .{
        .exit_code = exit_code,
        .timed_out = timed_out,
        .stdout = stdout_capture.text(),
        .stderr = stderr_text,
    };
}

/// What a child wrote to one of its pipes: the first bytes of it.
const Capture = struct {
    bytes: []u8,
    len: usize = 0,

    fn add(self: *Capture, chunk: []const u8) void {
        const room = self.bytes.len - self.len;
        const taken = @min(room, chunk.len);
        @memcpy(self.bytes[self.len..][0..taken], chunk[0..taken]);
        self.len += taken;
    }

    fn text(self: *const Capture) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// Reads a pipe to its end, keeping what the child said.
fn drainPipe(file: Io.File, io: Io, window: []u8, scratch: []u8, capture: *Capture) void {
    var reader = file.readerStreaming(io, window);
    while (true) {
        const read = reader.interface.readSliceShort(scratch) catch break;
        if (read == 0) break;
        capture.add(scratch[0..read]);
    }
}

/// Watches a child and stops it when it takes longer than it is allowed to.
/// The child is stopped by its own id, so the thread that waits for it does
/// not have to share its bookkeeping with this one.
const Watchdog = struct {
    io: Io,
    mu: Io.Mutex = .init,
    cond: Io.Condition = .init,
    done: bool = false,
    fired: bool = false,
    target: std.process.Child.Id,
    timeout_ms: i64,
    thread: ?std.Thread = null,

    fn arm(w: *Watchdog) !void {
        w.thread = try std.Thread.spawn(.{}, run, .{w});
    }

    fn run(w: *Watchdog) void {
        const started = Io.Timestamp.now(w.io, .awake);
        const at: Io.Timeout = .{ .deadline = .{
            .raw = .{ .nanoseconds = started.nanoseconds + @as(i96, w.timeout_ms) * std.time.ns_per_ms },
            .clock = .awake,
        } };
        w.mu.lockUncancelable(w.io);
        defer w.mu.unlock(w.io);
        while (!w.done) {
            w.cond.waitTimeout(w.io, &w.mu, at) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => return,
            };
            if (w.done) return;
            w.fired = stopChild(w.target);
            return;
        }
    }

    /// Stops the watch; true when it fired, so the caller can report a
    /// timeout rather than an exit.
    fn finish(w: *Watchdog) bool {
        const thread = w.thread orelse return false;
        w.mu.lockUncancelable(w.io);
        w.done = true;
        w.cond.broadcast(w.io);
        w.mu.unlock(w.io);
        thread.join();
        return w.fired;
    }
};

/// Stops a child and everything it started, without touching the child's
/// own bookkeeping: the thread that waits for it may be doing so at the
/// same time.
fn stopChild(target: std.process.Child.Id) bool {
    if (comptime builtin.os.tag == .windows) {
        // Windows has no group to signal, so the child itself is stopped.
        _ = std.os.windows.ntdll.NtTerminateProcess(target, @fromBackingInt(@as(u32, 1)));
        return true;
    }
    if (target <= 0) return false;
    // The negative id is the whole group: a script that started something
    // else takes it down with it.
    if (std.posix.kill(-target, std.posix.SIG.KILL)) |_| {
        return true;
    } else |_| {}
    std.posix.kill(target, std.posix.SIG.KILL) catch return false;
    return true;
}

/// The tool with that name.
fn toolNamed(name: []const u8) *const api.Tool {
    for (tools) |*tool| {
        if (std.mem.eql(u8, tool.name, name)) return tool;
    }
    unreachable;
}
/// A file with the given text, under a directory.
fn writeFile(a: std.mem.Allocator, dir: []const u8, name: []const u8, text: []const u8) !void {
    var file = try Io.Dir.cwd().createFile(std.testing.io, try std.fs.path.join(a, &.{ dir, name }), .{ .truncate = true });
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, text);
}

/// The arguments of a call, built rather than written out, so a path with
/// a quote in it is still said correctly.
fn callArgs(a: std.mem.Allocator, argv: []const []const u8) json.J {
    var params: json.J = .object(a);
    params.put("command", .strings(a, argv));
    return params;
}

test "a command is run without a shell, and what it said is kept" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try Io.Dir.cwd().createDirPath(std.testing.io, dir);

    const ctx: api.Context = .{ .a = a, .io = std.testing.io };
    const work_dir = try api.resolvePath(ctx, dir, true);
    try writeFile(a, work_dir, "hello.txt", "hello world\n");

    // The file is named as the child sees it: the command runs in the
    // directory that was asked for.
    var params = callArgs(a, &.{ "cat", "hello.txt" });
    params.put("cwd", .str(a, work_dir));

    const outcome = toolNamed("run_command").call(ctx, params.v);
    try std.testing.expect(!outcome.is_error);
    const payload = outcome.structured.?;
    try std.testing.expectEqual(@as(i64, 0), json.getInt(payload, "exitCode").?);
    try std.testing.expectEqualStrings(work_dir, json.getString(payload, "cwd").?);

    const stdout = json.get(payload, "stdout").?;
    try std.testing.expectEqualStrings("hello world\n", json.getString(stdout, "text").?);
    try std.testing.expect(!json.getBool(stdout, "truncated").?);
    try std.testing.expectEqual(@as(i64, 12), json.getInt(stdout, "originalLength").?);
    const stderr = json.get(payload, "stderr").?;
    try std.testing.expectEqualStrings("", json.getString(stderr, "text").?);

    // The command is reported as it was given.
    const argv = json.getArray(payload, "command").?;
    try std.testing.expectEqual(@as(usize, 2), argv.items.len);
    try std.testing.expectEqualStrings("cat", argv.items[0].string);
    try std.testing.expectEqualStrings("hello.txt", argv.items[1].string);
}

test "a program outside the safe list is refused until the unsafe tier is on" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const ctx: api.Context = .{ .a = a, .io = std.testing.io };
    const run = toolNamed("run_command");
    const params = callArgs(a, &.{ "/bin/echo", "hi" });

    // Without the tier, a program that is not on the safe list may not run.
    const refused = run.call(ctx, params.v);
    try std.testing.expect(refused.is_error);
    try std.testing.expect(std.mem.indexOf(u8, refused.text, "is not in the safe list") != null);

    // With it, the same program runs.
    allow_unsafe = true;
    defer allow_unsafe = false;
    const allowed = run.call(ctx, params.v);
    try std.testing.expect(!allowed.is_error);
    const payload = allowed.structured.?;
    try std.testing.expectEqual(@as(i64, 0), json.getInt(payload, "exitCode").?);
    try std.testing.expectEqualStrings("hi\n", json.getString(json.get(payload, "stdout").?, "text").?);
}

test "a program that is not there is refused in words the caller can act on" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const ctx: api.Context = .{ .a = a, .io = std.testing.io };
    // A name on the safe list that is not installed here: the program is
    // looked for, and there is nothing to run.
    const params = callArgs(a, &.{"tasklist"});
    const outcome = toolNamed("run_command").call(ctx, params.v);
    try std.testing.expect(outcome.is_error);
    try std.testing.expectEqualStrings("No such file or directory.", outcome.text);
}

test "a command that takes too long is stopped, and said so" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    allow_unsafe = true;
    defer allow_unsafe = false;

    const ctx: api.Context = .{ .a = a, .io = std.testing.io };
    var params = callArgs(a, &.{ "sleep", "30" });
    params.put("timeoutMs", .int(a, 1000));

    const outcome = toolNamed("run_command").call(ctx, params.v);
    try std.testing.expect(!outcome.is_error);
    const payload = outcome.structured.?;
    // A command that was stopped is reported as the one that timed out.
    try std.testing.expectEqual(@as(i64, 124), json.getInt(payload, "exitCode").?);
    const stderr = json.get(payload, "stderr").?;
    try std.testing.expect(std.mem.indexOf(u8, json.getString(stderr, "text").?, "Command timed out after 1000ms.") != null);
}

test "a script runs under a shell, and what it said is kept" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const ctx: api.Context = .{ .a = a, .io = std.testing.io };
    var params: json.J = .object(a);
    params.put("command", .str(a, "printf out; printf err >&2; exit 3"));

    const outcome = toolNamed("run_shell").call(ctx, params.v);
    try std.testing.expect(!outcome.is_error);
    const payload = outcome.structured.?;
    // The code the script ended with is the code it was given.
    try std.testing.expectEqual(@as(i64, 3), json.getInt(payload, "exitCode").?);
    try std.testing.expect(!json.getBool(payload, "timedOut").?);
    try std.testing.expect(std.mem.indexOf(u8, json.getString(json.get(payload, "stdout").?, "text").?, "out") != null);
    try std.testing.expect(std.mem.indexOf(u8, json.getString(json.get(payload, "stderr").?, "text").?, "err") != null);
    // The shell that ran it is named, so a caller can tell what it was.
    try std.testing.expect(std.mem.indexOf(u8, json.getString(payload, "shell").?, "sh") != null);
}

test "a named shell is refused here, where the shell is the machine's" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const ctx: api.Context = .{ .a = a, .io = std.testing.io };
    var params: json.J = .object(a);
    params.put("command", .str(a, "ls"));
    params.put("shell", .str(a, "pwsh"));

    const outcome = toolNamed("run_shell").call(ctx, params.v);
    try std.testing.expect(outcome.is_error);
    try std.testing.expectEqualStrings("Shell \"pwsh\" is only supported on Windows.", outcome.text);
}

test "both tools describe themselves with a schema that refuses what it does not name" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try std.testing.expectEqual(@as(usize, 2), tools.len);
    try std.testing.expectEqualStrings("Run shell script in allowed roots.", toolNamed("run_shell").description);
    try std.testing.expectEqualStrings("Run executable argv array without shell in allowed roots.", toolNamed("run_command").description);
    try std.testing.expectEqual(api.Tier.unsafe_shell, toolNamed("run_shell").tier);
    try std.testing.expectEqual(api.Tier.shell, toolNamed("run_command").tier);

    const shell_schema = try json.parse(a, toolNamed("run_shell").schema);
    // A call the schema promises is taken.
    try std.testing.expect(api.validateArgs(shell_schema, try json.parse(a, "{\"command\":\"ls\"}")));
    // One that names a field the schema does not is refused, and so is one
    // without the command to run.
    try std.testing.expect(!api.validateArgs(shell_schema, try json.parse(a, "{\"command\":\"ls\",\"other\":1}")));
    try std.testing.expect(!api.validateArgs(shell_schema, try json.parse(a, "{}")));

    const command_schema = try json.parse(a, toolNamed("run_command").schema);
    try std.testing.expect(api.validateArgs(command_schema, try json.parse(a, "{\"command\":[\"ls\"]}")));
    try std.testing.expect(!api.validateArgs(command_schema, try json.parse(a, "{\"command\":[\"ls\"],\"other\":1}")));
    try std.testing.expect(!api.validateArgs(command_schema, try json.parse(a, "{\"command\":[]}")));
}
test "a command that writes more than the cap is cut, not refused" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try Io.Dir.cwd().createDirPath(std.testing.io, dir);

    const ctx: api.Context = .{ .a = a, .io = std.testing.io };
    const work_dir = try api.resolvePath(ctx, dir, true);

    // More than a pipe holds, so the child waits for the gateway to read:
    // the output has to be drained while it runs, or this never ends.
    const big = try a.alloc(u8, 2 * 1024 * 1024);
    @memset(big, 'x');
    try writeFile(a, work_dir, "big.txt", big);

    var params = callArgs(a, &.{ "cat", "big.txt" });
    params.put("cwd", .str(a, work_dir));

    const outcome = toolNamed("run_command").call(ctx, params.v);
    try std.testing.expect(!outcome.is_error);
    const payload = outcome.structured.?;
    try std.testing.expectEqual(@as(i64, 0), json.getInt(payload, "exitCode").?);

    // What came back is cut to a readable size, and says how much there was.
    const stdout = json.get(payload, "stdout").?;
    try std.testing.expect(json.getBool(stdout, "truncated").?);
    try std.testing.expect(json.getInt(stdout, "originalLength").? > api.max_command_output_chars);
    try std.testing.expect(json.getString(stdout, "text").?.len < api.max_command_output_chars * 2);
}
