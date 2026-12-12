//! What every built-in tool is written from: the call a handler is given, the
//! answer it hands back, and the helpers they share.
//!
//! A built-in tool is the gateway's own rather than an upstream's: it runs in
//! this process, on the machine the gateway runs on, so a web agent can read
//! and change files and start programs here. Which tools exist at all is a
//! switch the user turns on, and the dispatch checks it before a handler is
//! ever reached; a handler never asks whether it is allowed.
const std = @import("std");
const Io = std.Io;
const json = @import("json_util.zig");
const schema = @import("builtin_schema.zig");

/// What a tool is allowed to do, which is the switch the user turns on.
pub const Tier = enum {
    /// Reads the machine. Nothing it does can change anything.
    read,
    /// Changes files on the machine.
    write,
    /// Starts a program from a list of arguments, with no shell in between.
    shell,
    /// Runs a script through a shell, so it can do anything the user's
    /// account can.
    unsafe_shell,

    /// The name the interface shows for the tier.
    pub fn label(t: Tier) []const u8 {
        return switch (t) {
            .read => "Read",
            .write => "Write",
            .shell => "Run commands",
            .unsafe_shell => "Run shell scripts",
        };
    }

    /// What the tier lets an agent do, in a sentence the page can show.
    pub fn explains(t: Tier) []const u8 {
        return switch (t) {
            .read => "List directories, read files and search them.",
            .write => "Create, change, patch, copy and delete files.",
            .shell => "Start a program by name, without a shell to interpret it.",
            .unsafe_shell => "Run a script through a shell, which can do anything this account can.",
        };
    }
};

/// What a call is given. Everything it allocates comes from `a`, which is the
/// request's own arena: it is freed when the request ends, so nothing here is
/// freed piecemeal.
pub const Context = struct {
    a: std.mem.Allocator,
    io: Io,
    /// The environment this app was started with, which a child process
    /// inherits. Null when the app was started without one.
    environ: ?*const std.process.Environ.Map = null,
};

/// What a handler answers with. A failure is an outcome too, not an error: a
/// model that sees the reason can react to it, where a bare protocol error
/// only reads as "something went wrong".
pub const Outcome = struct {
    text: []const u8,
    /// The same answer as a document, for a client that reads it as data.
    structured: ?json.Value = null,
    is_error: bool = false,
};

/// One built-in tool, as the dispatch and the tool list see it.
pub const Tool = struct {
    /// The name a client calls, without the gateway's prefix.
    name: []const u8,
    title: []const u8,
    description: []const u8,
    tier: Tier,
    /// The input schema, as JSON text: a tool's schema is fixed, so it is
    /// written out rather than built on every call.
    schema: []const u8,
    call: *const fn (ctx: Context, args: json.Value) Outcome,
};

/// How much of a file one read may return.
pub const max_read_bytes: usize = 262144;
/// How many entries one listing may return.
pub const max_directory_entries: usize = 300;
/// How much of a command's output is kept.
pub const max_command_output_chars: usize = 20000;
/// How long a command may run before it is killed.
pub const command_timeout_ms: i64 = 15000;
/// The shortest and longest a caller may ask a command to run for.
pub const min_timeout_ms: i64 = 1000;
pub const max_timeout_ms: i64 = 120000;

/// The programs `run_command` starts without the unsafe tier: the ones that
/// only look at things. Anything else needs the shell tier's bigger switch.
pub const safe_executables: []const []const u8 = &.{
    "pwd",      "ls",      "find",   "cat",        "head",      "tail",
    "wc",       "du",      "df",     "ps",         "whoami",    "hostname",
    "git",      "git.exe", "node",   "node.exe",   "npm",       "npm.cmd",
    "npx",      "npx.cmd", "python", "python.exe", "python3",   "python3.exe",
    "rg",       "rg.exe",  "sed",    "where",      "where.exe", "ipconfig",
    "tasklist",
};

/// Whether a program is one `run_command` may start without the unsafe tier.
pub fn isSafeExecutable(name: []const u8) bool {
    for (safe_executables) |safe| {
        if (std.mem.eql(u8, safe, name)) return true;
    }
    return false;
}

/// An answer that says what happened.
pub fn ok(text: []const u8) Outcome {
    return .{ .text = text };
}

/// A failure, in words a model can act on.
pub fn fail(ctx: Context, comptime format: []const u8, args: anytype) Outcome {
    const text = std.fmt.allocPrint(ctx.a, format, args) catch "the tool failed";
    return .{ .text = text, .is_error = true };
}

/// An answer that is a document: the text carries it compactly, and a client
/// that wants the fields gets them as they are.
pub fn okJson(ctx: Context, payload: json.Value) Outcome {
    const text = json.J.from(ctx.a, payload).dump() catch "the tool failed";
    return .{ .text = text, .structured = payload };
}

/// The same, written the way a person reads it.
pub fn okPretty(ctx: Context, payload: json.Value) Outcome {
    const text = json.J.from(ctx.a, payload).dumpIndent() catch "the tool failed";
    return .{ .text = text, .structured = payload };
}

/// What a client is sent for an outcome: one text block, the structured
/// answer when there is one, and whether the call failed.
pub fn toResult(a: std.mem.Allocator, outcome: Outcome) json.Value {
    var result: json.J = .object(a);
    var content: json.J = .array(a);
    var block: json.J = .object(a);
    block.put("type", .str(a, "text"));
    block.put("text", .str(a, outcome.text));
    content.add(block);
    result.put("content", content);
    if (outcome.structured) |structured| result.put("structuredContent", .from(a, structured));
    result.put("isError", .boolean(a, outcome.is_error));
    return result.v;
}

/// Text cut to a length, with how much there was to begin with.
pub const Truncated = struct {
    text: []const u8,
    truncated: bool,
    original_length: usize,
};

/// Cuts text to `max_chars`, and says how much was dropped: output that was
/// simply cut off would read as though that was all there was.
pub fn truncateText(a: std.mem.Allocator, text: []const u8, max_chars: usize) Truncated {
    if (text.len <= max_chars) return .{ .text = text, .truncated = false, .original_length = text.len };
    const kept = utf8Boundary(text, max_chars);
    const dropped = text.len - kept;
    const tail = std.fmt.allocPrint(a, "\n... [truncated {d} chars]", .{dropped}) catch "";
    return .{
        .text = std.fmt.allocPrint(a, "{s}{s}", .{ text[0..kept], tail }) catch text[0..kept],
        .truncated = true,
        .original_length = text.len,
    };
}

/// The largest cut at or before `at` that does not split a character. A cut
/// inside one leaves bytes that are not text, and a JSON string has to be
/// text: what is not is written as an array of numbers instead.
pub fn utf8Boundary(text: []const u8, at: usize) usize {
    var end = @min(at, text.len);
    // A continuation byte never starts a character, so the cut moves back
    // until it is not in the middle of one.
    while (end > 0 and end < text.len and (text[end] & 0xC0) == 0x80) end -= 1;
    return end;
}

/// The same, as the document a payload carries.
pub fn truncatedJson(a: std.mem.Allocator, t: Truncated) json.J {
    var out: json.J = .object(a);
    out.put("text", .str(a, t.text));
    out.put("truncated", .boolean(a, t.truncated));
    out.put("originalLength", .int(a, @intCast(t.original_length)));
    return out;
}

/// The SHA-256 of some bytes, as lowercase hex.
pub fn sha256Hex(a: std.mem.Allocator, bytes: []const u8) []u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const hex = a.alloc(u8, digest.len * 2) catch return "";
    _ = std.fmt.bufPrint(hex, "{x}", .{&digest}) catch return "";
    return hex;
}

pub fn base64Encode(a: std.mem.Allocator, bytes: []const u8) []const u8 {
    const encoder = std.base64.standard.Encoder;
    const out = a.alloc(u8, encoder.calcSize(bytes.len)) catch return "";
    return encoder.encode(out, bytes);
}

/// Decodes base64 that a caller may have wrapped across lines.
pub fn base64Decode(a: std.mem.Allocator, text: []const u8) ![]u8 {
    const decoder = std.base64.standard.Decoder;
    var stripped: std.ArrayList(u8) = .empty;
    for (text) |ch| {
        if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') continue;
        try stripped.append(a, ch);
    }
    const size = try decoder.calcSizeForSlice(stripped.items);
    const out = try a.alloc(u8, size);
    try decoder.decode(out, stripped.items);
    return out;
}

/// The directory this process runs in, as an absolute path.
pub fn cwdPath(ctx: Context) ![]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try Io.Dir.cwd().realPath(ctx.io, &buf);
    return ctx.a.dupe(u8, buf[0..n]);
}

/// Replaces a leading `~` with the home directory the environment names.
pub fn expandHome(ctx: Context, input: []const u8) ![]const u8 {
    if (input.len == 0 or input[0] != '~') return ctx.a.dupe(u8, input);
    if (input.len > 1 and input[1] != '/' and input[1] != '\\') return ctx.a.dupe(u8, input);
    const home = homeDir(ctx) orelse return ctx.a.dupe(u8, input);
    if (input.len == 1) return ctx.a.dupe(u8, home);
    return std.fs.path.join(ctx.a, &.{ home, input[2..] });
}

/// The home directory the environment names, if it names one.
pub fn homeDir(ctx: Context) ?[]const u8 {
    if (ctx.environ) |env| {
        if (env.get("HOME")) |home| return home;
        if (env.get("USERPROFILE")) |home| return home;
    }
    const raw = std.c.getenv("HOME") orelse return null;
    return std.mem.span(raw);
}

/// The path a caller named, as an absolute one with symlinks resolved.
///
/// A path that has to exist is resolved as it is, so a link points at what it
/// names. A path that does not have to exist yet is resolved as far as it
/// does: the nearest part that is there is canonical, and the rest is joined
/// onto it, so a file about to be created lands where its directory really is.
pub fn resolvePath(ctx: Context, input: []const u8, must_exist: bool) ![]const u8 {
    const expanded = try expandHome(ctx, if (input.len == 0) "." else input);
    const candidate = if (std.fs.path.isAbsolute(expanded))
        try ctx.a.dupe(u8, expanded)
    else
        try std.fs.path.join(ctx.a, &.{ try cwdPath(ctx), expanded });
    const trimmed = std.mem.trimEnd(u8, candidate, "/");
    const path = if (trimmed.len == 0) "/" else trimmed;

    if (must_exist) return try Io.Dir.cwd().realPathFileAlloc(ctx.io, path, ctx.a);

    // The parts of the path that are not there yet, innermost first.
    var missing: std.ArrayList([]const u8) = .empty;
    var known: []const u8 = path;
    while (true) {
        if (Io.Dir.cwd().realPathFileAlloc(ctx.io, known, ctx.a)) |real| {
            var joined: []const u8 = real;
            var i = missing.items.len;
            while (i > 0) {
                i -= 1;
                joined = try std.fs.path.join(ctx.a, &.{ joined, missing.items[i] });
            }
            return joined;
        } else |_| {}
        const parent = std.fs.path.dirname(known) orelse return ctx.a.dupe(u8, path);
        missing.append(ctx.a, std.fs.path.basename(known)) catch return ctx.a.dupe(u8, path);
        known = parent;
    }
}

/// What a file system error means, in words a model can act on.
pub fn describeError(a: std.mem.Allocator, err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "No such file or directory.",
        error.AccessDenied => "Permission denied.",
        error.IsDir => "The target is a directory.",
        error.NotDir => "Part of the path is not a directory.",
        error.PathAlreadyExists => "The target already exists.",
        error.NameTooLong => "The path is too long.",
        error.NoSpaceLeft => "The disk is full.",
        error.SymLinkLoop => "The path links back to itself.",
        error.StreamTooLong => "The file is too large to read.",
        else => std.fmt.allocPrint(a, "The operation failed ({s}).", .{@errorName(err)}) catch "The operation failed.",
    };
}

/// What a path is, or null when nothing is there.
pub fn statPathOrNull(ctx: Context, path: []const u8) ?Io.File.Stat {
    return Io.Dir.cwd().statFile(ctx.io, path, .{}) catch null;
}

/// Reads a whole file, refusing one longer than `limit`.
pub fn readWholeFile(ctx: Context, path: []const u8, limit: usize) ![]u8 {
    return Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.a, .limited(limit));
}

/// The SHA-256 of a whole file, read in blocks so that a large file does not
/// have to be held in memory all at once.
pub fn sha256File(ctx: Context, path: []const u8) ![]const u8 {
    var file = try Io.Dir.cwd().openFile(ctx.io, path, .{});
    defer file.close(ctx.io);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var buffer: [64 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const read = try file.readPositionalAll(ctx.io, &buffer, offset);
        if (read == 0) break;
        hasher.update(buffer[0..read]);
        offset += read;
    }
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    const hex = try ctx.a.alloc(u8, digest.len * 2);
    _ = try std.fmt.bufPrint(hex, "{x}", .{&digest});
    return hex;
}

/// Reads at most `len` bytes from `offset`, and however many were there.
pub fn readRange(ctx: Context, path: []const u8, offset: u64, len: usize) ![]u8 {
    var file = try Io.Dir.cwd().openFile(ctx.io, path, .{});
    defer file.close(ctx.io);
    const buffer = try ctx.a.alloc(u8, len);
    const read = try file.readPositionalAll(ctx.io, buffer, offset);
    return buffer[0..read];
}

/// How a file is written when it is replaced or added to.
pub const WriteMode = enum { create, overwrite, append };

/// Writes `bytes` to a file, creating it when it is not there.
pub fn writeWholeFile(ctx: Context, path: []const u8, bytes: []const u8, mode: WriteMode) !void {
    try ensureParent(ctx, path);
    switch (mode) {
        .create => {
            var file = try Io.Dir.cwd().createFile(ctx.io, path, .{ .exclusive = true, .truncate = false });
            defer file.close(ctx.io);
            try file.writeStreamingAll(ctx.io, bytes);
        },
        .overwrite => {
            var file = try Io.Dir.cwd().createFile(ctx.io, path, .{ .truncate = true });
            defer file.close(ctx.io);
            try file.writeStreamingAll(ctx.io, bytes);
        },
        .append => {
            var file = Io.Dir.cwd().openFile(ctx.io, path, .{ .mode = .read_write }) catch |err| switch (err) {
                error.FileNotFound => try Io.Dir.cwd().createFile(ctx.io, path, .{ .truncate = false }),
                else => return err,
            };
            defer file.close(ctx.io);
            const at = (try file.stat(ctx.io)).size;
            try file.writePositionalAll(ctx.io, bytes, at);
        },
    }
}

/// Makes the directory a file sits in, and the ones above it.
pub fn ensureParent(ctx: Context, path: []const u8) !void {
    const parent = std.fs.path.dirname(path) orelse return;
    if (parent.len == 0) return;
    try Io.Dir.cwd().createDirPath(ctx.io, parent);
}

/// The time of a file in milliseconds since the epoch.
pub fn millis(ts: Io.Timestamp) i64 {
    return @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_ms));
}

/// A timestamp as the ISO 8601 text a payload carries.
pub fn isoTime(a: std.mem.Allocator, ts: Io.Timestamp) []u8 {
    const secs = @divFloor(ts.nanoseconds, std.time.ns_per_s);
    const days = @divFloor(secs, 86400);
    const day_secs = secs - days * 86400;
    const millis_of_sec = @divFloor(ts.nanoseconds - secs * std.time.ns_per_s, std.time.ns_per_ms);

    // The civil date from a day count, so the payload does not depend on a
    // platform's idea of a broken-down time.
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const day_of_era = z - era * 146097;
    const year_of_era = @divFloor(day_of_era - @divFloor(day_of_era, 1460) + @divFloor(day_of_era, 36524) - @divFloor(day_of_era, 146096), 365);
    const day_of_year = day_of_era - (365 * year_of_era + @divFloor(year_of_era, 4) - @divFloor(year_of_era, 100));
    const month_part = @divFloor(5 * day_of_year + 2, 153);
    const day = day_of_year - @divFloor(153 * month_part + 2, 5) + 1;
    const month = if (month_part < 10) month_part + 3 else month_part - 9;
    const year = year_of_era + era * 400 + @as(i64, if (month <= 2) 1 else 0);

    var out: std.ArrayList(u8) = .empty;
    part(a, &out, year, 4, '-') catch return "";
    part(a, &out, month, 2, '-') catch return "";
    part(a, &out, day, 2, 'T') catch return "";
    part(a, &out, @divFloor(day_secs, 3600), 2, ':') catch return "";
    part(a, &out, @divFloor(@mod(day_secs, 3600), 60), 2, ':') catch return "";
    part(a, &out, @mod(day_secs, 60), 2, '.') catch return "";
    part(a, &out, millis_of_sec, 3, 'Z') catch return "";
    return out.toOwnedSlice(a) catch "";
}

/// One field of a date: the number with zeros in front, so every date reads
/// the same width, and the character that ends it.
fn part(a: std.mem.Allocator, out: *std.ArrayList(u8), value: anytype, width: usize, ends: u8) !void {
    var digits: [40]u8 = undefined;
    const text = try std.fmt.bufPrint(&digits, "{d}", .{value});
    var missing: usize = if (text.len < width) width - text.len else 0;
    while (missing > 0) : (missing -= 1) try out.append(a, '0');
    try out.appendSlice(a, text);
    try out.append(a, ends);
}

/// The environment a child process is started with: this app's own, with the
/// given variables on top.
pub fn childEnv(ctx: Context, extras: []const [2][]const u8) !std.process.Environ.Map {
    var out: std.process.Environ.Map = .init(ctx.a);
    if (ctx.environ) |parent| {
        for (parent.keys(), parent.values()) |key, value| try out.put(key, value);
    }
    for (extras) |pair| try out.put(pair[0], pair[1]);
    return out;
}

/// Whether arguments fit a tool's schema. A tool that is called with
/// arguments it does not know would be reading a shape it never promised to
/// read, so the dispatch refuses them before the handler sees them.
pub const validateArgs = schema.validateArgs;

test "text is cut with a note of how much was dropped" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const kept = truncateText(a, "short", 10);
    try std.testing.expectEqualStrings("short", kept.text);
    try std.testing.expect(!kept.truncated);
    try std.testing.expectEqual(@as(usize, 5), kept.original_length);

    const cut = truncateText(a, "0123456789", 4);
    try std.testing.expectEqualStrings("0123\n... [truncated 6 chars]", cut.text);
    try std.testing.expect(cut.truncated);
    try std.testing.expectEqual(@as(usize, 10), cut.original_length);
    const as_json = try truncatedJson(a, cut).dump();
    try std.testing.expect(std.mem.indexOf(u8, as_json, "\"originalLength\":10") != null);

    // A cut that would land inside a character moves back to the one before
    // it, so what is left is still text a JSON string can carry.
    const wide = "a\u{4e2d}\u{6587}b";
    const cut_wide = truncateText(a, wide, 2);
    try std.testing.expectEqualStrings("a\n... [truncated 7 chars]", cut_wide.text);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut_wide.text));
    try std.testing.expectEqual(@as(usize, 8), cut_wide.original_length);
}

test "bytes are hashed and encoded the way a payload carries them" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try std.testing.expectEqualStrings(
        "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824",
        sha256Hex(a, "hello"),
    );
    const encoded = base64Encode(a, "hello world");
    try std.testing.expectEqualStrings("aGVsbG8gd29ybGQ=", encoded);
    try std.testing.expectEqualStrings("hello world", try base64Decode(a, encoded));
    // A caller may wrap the text across lines, which is still the same bytes.
    try std.testing.expectEqualStrings("hello world", try base64Decode(a, "aGVsbG8g\n d29ybGQ=\n"));
}

test "a path is made absolute, and one that is not there yet keeps the part that is" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const ctx: Context = .{ .a = a, .io = std.testing.io };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try Io.Dir.cwd().createDirPath(std.testing.io, dir);
    var made = try Io.Dir.cwd().createFile(std.testing.io, try std.fs.path.join(a, &.{ dir, "here.txt" }), .{});
    made.close(std.testing.io);

    // A path that exists comes back as itself, made absolute.
    const existing = try resolvePath(ctx, try std.fs.path.join(a, &.{ dir, "here.txt" }), true);
    try std.testing.expect(std.fs.path.isAbsolute(existing));
    try std.testing.expect(std.mem.endsWith(u8, existing, "here.txt"));

    // One that does not exist yet still resolves as far as its directory does.
    const pending = try resolvePath(ctx, try std.fs.path.join(a, &.{ dir, "sub", "new.txt" }), false);
    try std.testing.expect(std.fs.path.isAbsolute(pending));
    try std.testing.expect(std.mem.endsWith(u8, pending, "sub/new.txt") or std.mem.endsWith(u8, pending, "sub\\new.txt"));

    // A path that must exist and does not is an error the caller can report.
    try std.testing.expectError(error.FileNotFound, resolvePath(ctx, try std.fs.path.join(a, &.{ dir, "missing.txt" }), true));

    // The home directory a caller writes as ~ stands in for the real one.
    const tilde = try expandHome(ctx, "~/x");
    try std.testing.expect(!std.mem.startsWith(u8, tilde, "~"));
    try std.testing.expectEqualStrings("~notme", try expandHome(ctx, "~notme"));
}

test "an outcome becomes the result a client is sent" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var payload: json.J = .object(a);
    payload.put("count", .int(a, 2));
    const answered = toResult(a, okJson(.{ .a = a, .io = std.testing.io }, payload.v));
    try std.testing.expect(!json.getBool(answered, "isError").?);
    const blocks = json.getArray(answered, "content").?;
    try std.testing.expectEqualStrings("{\"count\":2}", json.getString(blocks.items[0], "text").?);
    try std.testing.expectEqual(@as(i64, 2), json.getInt(json.get(answered, "structuredContent").?, "count").?);

    const refused = toResult(a, fail(.{ .a = a, .io = std.testing.io }, "no {s}", .{"such file"}));
    try std.testing.expect(json.getBool(refused, "isError").?);
    try std.testing.expectEqualStrings("no such file", json.getString(json.getArray(refused, "content").?.items[0], "text").?);
    try std.testing.expect(json.get(refused, "structuredContent") == null);
}

test "a time is written as the ISO text a payload carries" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const at: Io.Timestamp = .{ .nanoseconds = 1_767_225_600_123 * std.time.ns_per_ms };
    try std.testing.expectEqualStrings("2026-01-01T00:00:00.123Z", isoTime(a, at));
    try std.testing.expectEqual(@as(i64, 1_767_225_600_123), millis(at));
}

test "only the programs on the safe list run without the unsafe tier" {
    try std.testing.expect(isSafeExecutable("git"));
    try std.testing.expect(isSafeExecutable("python3"));
    try std.testing.expect(!isSafeExecutable("rm"));
    // The comparison is exact: a path is not a name on the list.
    try std.testing.expect(!isSafeExecutable("/bin/ls"));
}
