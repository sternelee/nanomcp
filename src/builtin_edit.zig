//! Writing files and changing part of them, for a web agent that works on
//! this machine.
//!
//! Two tools do it: `write_file` puts a whole file down, and `edit_file`
//! changes part of one. Where they may work is not decided here: the
//! dispatch checks the tier before a handler runs, so a tool that refused
//! paths of its own would only be a slower way of saying no.
const std = @import("std");
const json = @import("json_util.zig");
const api = @import("builtin_api.zig");
const diff = @import("builtin_edit_diff.zig");

/// How large a file may be before `edit_file` refuses to change it. The file
/// is held whole in memory to be changed, so the limit is about how much
/// memory one call may take.
const max_edit_bytes: u64 = 16777216;

pub const tools: []const api.Tool = &.{
    .{
        .name = "write_file",
        .title = "Write file",
        .description = "Create, overwrite, or append UTF-8/base64 content to a file.",
        .tier = .write,
        .schema =
        \\{"type":"object","properties":{
        \\ "path":{"type":"string","minLength":1},
        \\ "content":{"type":"string"},
        \\ "encoding":{"type":"string","enum":["utf8","base64"]},
        \\ "mode":{"type":"string","enum":["create","overwrite","append"]}},
        \\ "required":["path","content"],"additionalProperties":false}
        ,
        .call = writeFile,
    },
    .{
        .name = "edit_file",
        .title = "Edit file (partial replace)",
        .description = "Apply old_string, edits[], or line-range edits.",
        .tier = .write,
        .schema =
        \\{"type":"object","properties":{
        \\ "path":{"type":"string","minLength":1},
        \\ "old_string":{"type":"string"},
        \\ "new_string":{"type":"string"},
        \\ "replace_all":{"type":"boolean"},
        \\ "expected_replacements":{"type":"integer","minimum":1},
        \\ "edits":{"type":"array","minItems":1,"maxItems":50,"items":{"type":"object","properties":{
        \\   "old_string":{"type":"string","minLength":1},
        \\   "new_string":{"type":"string"},
        \\   "replace_all":{"type":"boolean"},
        \\   "expected_replacements":{"type":"integer","minimum":1}},
        \\   "required":["old_string","new_string"],"additionalProperties":false}},
        \\ "startLine":{"type":"integer","minimum":1},
        \\ "endLine":{"type":"integer","minimum":0},
        \\ "content":{"type":"string"},
        \\ "dryRun":{"type":"boolean"}},
        \\ "required":["path"],"additionalProperties":false}
        ,
        .call = editFile,
    },
};

/// Puts a file down: new, replaced, or added to.
fn writeFile(ctx: api.Context, args: json.Value) api.Outcome {
    const path = json.getString(args, "path") orelse "";
    const mode_name = json.getString(args, "mode") orelse "overwrite";
    const encoding = json.getString(args, "encoding") orelse "utf8";
    const is_base64 = std.mem.eql(u8, encoding, "base64");

    const file_path = api.resolvePath(ctx, path, false) catch |err| {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
    };
    const content = json.getString(args, "content") orelse "";
    const bytes = if (is_base64) api.base64Decode(ctx.a, content) catch |err| {
        return api.fail(ctx, "The content is not valid base64 ({s}).", .{@errorName(err)});
    } else content;

    const mode: api.WriteMode = if (std.mem.eql(u8, mode_name, "create"))
        .create
    else if (std.mem.eql(u8, mode_name, "append"))
        .append
    else
        .overwrite;
    api.writeWholeFile(ctx, file_path, bytes, mode) catch |err| {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
    };

    const total_size = if (api.statPathOrNull(ctx, file_path)) |stat| stat.size else 0;
    var payload: json.J = .object(ctx.a);
    payload.put("path", .str(ctx.a, file_path));
    payload.put("mode", .str(ctx.a, mode_name));
    payload.put("encoding", .str(ctx.a, encoding));
    payload.put("bytesWritten", .int(ctx.a, @intCast(bytes.len)));
    payload.put("totalSize", .int(ctx.a, @intCast(total_size)));
    payload.put("sha256", .str(ctx.a, api.sha256Hex(ctx.a, bytes)));
    return api.okJson(ctx, payload.v);
}

/// One change an agent asked for.
const Edit = struct {
    old: []const u8,
    new: []const u8,
    replace_all: bool,
    expected: ?i64,
};

/// Where a needle was found in a text.
const Occurrence = struct { start: usize, end: usize };

/// Changes part of a file: a piece of text, a list of pieces, or a range of
/// lines.
fn editFile(ctx: api.Context, args: json.Value) api.Outcome {
    const path = json.getString(args, "path") orelse "";
    const file_path = api.resolvePath(ctx, path, true) catch |err| {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
    };
    const stat = api.statPathOrNull(ctx, file_path) orelse {
        return api.fail(ctx, "No such file or directory.", .{});
    };
    if (stat.kind != .file) {
        return api.fail(ctx, "Target \"{s}\" is not a regular file.", .{file_path});
    }
    if (stat.size > max_edit_bytes) {
        return api.fail(ctx, "File size ({d} bytes) exceeds edit_file limit ({d} bytes).", .{ stat.size, max_edit_bytes });
    }
    // The limit is exclusive: a file of exactly the limit is read, so the
    // check above and the read below agree on what the limit means.
    const original = api.readWholeFile(ctx, file_path, @intCast(max_edit_bytes + 1)) catch |err| {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
    };
    // The line breaks the file uses are the ones a needle has to use too, or
    // a needle written with plain LFs would never match a CRLF file.
    const eol = if (std.mem.indexOf(u8, original, "\r\n") != null) "\r\n" else "\n";
    const lines_before = diff.countLines(original);

    var new_text: []const u8 = original;
    var edits_applied: usize = 0;
    var replacements: usize = 0;

    if (json.getInt(args, "startLine")) |start_line| {
        const content = json.getString(args, "content") orelse {
            return api.fail(ctx, "content is required when using startLine/endLine replacement.", .{});
        };
        const lines = diff.lines(ctx.a, diff.withEol(ctx.a, original, "\n"));
        const new_lines = diff.lines(ctx.a, diff.withEol(ctx.a, content, "\n"));
        if (start_line < 1 or start_line > @as(i64, @intCast(lines.len + 1))) {
            return api.fail(ctx, "startLine ({d}) is out of range (1..{d}).", .{ start_line, lines.len + 1 });
        }
        const end_line = json.getInt(args, "endLine") orelse start_line;
        if (end_line > @as(i64, @intCast(lines.len))) {
            return api.fail(ctx, "endLine ({d}) exceeds total lines ({d}).", .{ end_line, lines.len });
        }
        const count: usize = if (end_line >= start_line) @intCast(end_line - start_line + 1) else 0;
        const first: usize = @intCast(start_line - 1);
        var kept: std.ArrayList([]const u8) = .empty;
        for (lines[0..first]) |line| kept.append(ctx.a, line) catch {};
        for (new_lines) |line| kept.append(ctx.a, line) catch {};
        for (lines[@min(first + count, lines.len)..]) |line| kept.append(ctx.a, line) catch {};
        new_text = diff.join(ctx.a, kept.items, eol, original);
        edits_applied = 1;
        replacements = 1;
    } else {
        const edits = collectEdits(ctx.a, args);
        if (edits.len == 0) {
            return api.fail(ctx, "Provide old_string/new_string, edits[], or startLine/content.", .{});
        }
        var buffer = original;
        for (edits, 0..) |edit, index| {
            const number = index + 1;
            const needle = diff.withEol(ctx.a, edit.old, eol);
            const replacement = diff.withEol(ctx.a, edit.new, eol);
            if (needle.len == 0) {
                return api.fail(ctx, "Edit #{d} has an empty old_string.", .{number});
            }
            const found = findAll(ctx.a, buffer, needle);
            if (found.len == 0) {
                return api.fail(ctx, "Edit #{d}: old_string not found in \"{s}\".", .{ number, file_path });
            }
            const places = occurrenceLines(ctx.a, buffer, found);
            if (edit.expected) |expected| {
                if (expected != @as(i64, @intCast(found.len))) {
                    return api.fail(ctx, "Edit #{d}: expected {d} occurrence(s), found {d} (lines: {s}).", .{ number, expected, found.len, places });
                }
            } else if (!edit.replace_all and found.len > 1) {
                return api.fail(ctx, "Edit #{d}: old_string matched {d} times (lines: {s}). Provide more context or set replace_all: true.", .{ number, found.len, places });
            }
            // Every occurrence is replaced when the caller says so, or when
            // it says how many it expects and that is more than one.
            const every = edit.replace_all or (edit.expected != null and edit.expected.? > 1);
            var out: std.ArrayList(u8) = .empty;
            var cursor: usize = 0;
            for (found, 0..) |place, place_index| {
                if (!every and place_index > 0) break;
                out.appendSlice(ctx.a, buffer[cursor..place.start]) catch {};
                out.appendSlice(ctx.a, replacement) catch {};
                cursor = place.end;
            }
            out.appendSlice(ctx.a, buffer[cursor..]) catch {};
            buffer = out.items;
            replacements += if (every) found.len else 1;
        }
        new_text = buffer;
        edits_applied = edits.len;
    }

    const dry_run = json.getBool(args, "dryRun") orelse false;
    if (!dry_run) {
        api.writeWholeFile(ctx, file_path, new_text, .overwrite) catch |err| {
            return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
        };
    }

    const lines_after = diff.countLines(new_text);
    const difference = diff.unified(ctx.a, file_path, original, new_text) catch "";
    var payload: json.J = .object(ctx.a);
    payload.put("ok", .boolean(ctx.a, true));
    payload.put("path", .str(ctx.a, file_path));
    payload.put("dryRun", .boolean(ctx.a, dry_run));
    payload.put("editsApplied", .int(ctx.a, @intCast(edits_applied)));
    payload.put("replacements", .int(ctx.a, @intCast(replacements)));
    payload.put("totalLinesBefore", .int(ctx.a, @intCast(lines_before)));
    payload.put("totalLinesAfter", .int(ctx.a, @intCast(lines_after)));
    payload.put("diff", .str(ctx.a, difference));
    // The diff is what an agent wants to read; the document is what a client
    // that reads the answer as data wants.
    const text = if (difference.len > 0) difference else (json.J.from(ctx.a, payload.v).dump() catch "the tool failed");
    return .{ .text = text, .structured = payload.v };
}

/// The changes a call asks for: the list it gave, or the one its old_string
/// stands for.
fn collectEdits(a: std.mem.Allocator, args: json.Value) []Edit {
    var out: std.ArrayList(Edit) = .empty;
    if (json.getArray(args, "edits")) |items| {
        for (items.items) |item| {
            out.append(a, .{
                .old = json.getString(item, "old_string") orelse "",
                .new = json.getString(item, "new_string") orelse "",
                .replace_all = json.getBool(item, "replace_all") orelse false,
                .expected = json.getInt(item, "expected_replacements"),
            }) catch break;
        }
        return out.items;
    }
    if (json.getString(args, "old_string")) |old| {
        out.append(a, .{
            .old = old,
            .new = json.getString(args, "new_string") orelse "",
            .replace_all = json.getBool(args, "replace_all") orelse false,
            .expected = json.getInt(args, "expected_replacements"),
        }) catch {};
    }
    return out.items;
}

/// Every place a needle is in a text.
fn findAll(a: std.mem.Allocator, text: []const u8, needle: []const u8) []Occurrence {
    var out: std.ArrayList(Occurrence) = .empty;
    if (needle.len == 0) return out.items;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, needle)) |at| {
        out.append(a, .{ .start = at, .end = at + needle.len }) catch break;
        from = at + needle.len;
    }
    return out.items;
}

/// The lines the first few places are on, as the text a caller reads.
fn occurrenceLines(a: std.mem.Allocator, text: []const u8, found: []const Occurrence) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (found[0..@min(found.len, 5)]) |place| {
        if (out.items.len > 0) out.append(a, ',') catch {};
        out.print(a, "{d}", .{lineNumberAt(text, place.start)}) catch {};
    }
    return out.items;
}

/// The line a place in a text is on.
fn lineNumberAt(text: []const u8, offset: usize) usize {
    var line: usize = 1;
    for (text[0..offset]) |ch| {
        if (ch == '\n') line += 1;
    }
    return line;
}

/// A file to work on, in a directory of its own.
const Sandbox = struct {
    path: []const u8,
    tmp: std.testing.TmpDir,

    fn init(a: std.mem.Allocator) !Sandbox {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
        try std.Io.Dir.cwd().createDirPath(std.testing.io, dir);
        return .{ .path = try std.fs.path.join(a, &.{ dir, "note.txt" }), .tmp = tmp };
    }

    fn deinit(self: *Sandbox) void {
        self.tmp.cleanup();
    }

    /// Puts a file down for the test to change.
    fn put(self: *Sandbox, ctx: api.Context, content: []const u8) !void {
        try api.writeWholeFile(ctx, self.path, content, .overwrite);
    }
};

test "a file is written, added to, and not written over when it is there" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const ctx: api.Context = .{ .a = a, .io = std.testing.io };

    var box = try Sandbox.init(a);
    defer box.deinit();

    // A file that is not there yet is written.
    var args: json.J = .object(a);
    args.put("path", .str(a, box.path));
    args.put("content", .str(a, "hello\n"));
    const written = tools[0].call(ctx, args.v);
    try std.testing.expect(!written.is_error);
    const payload = written.structured.?;
    try std.testing.expect(std.fs.path.isAbsolute(json.getString(payload, "path").?));
    try std.testing.expectEqualStrings("overwrite", json.getString(payload, "mode").?);
    try std.testing.expectEqualStrings("utf8", json.getString(payload, "encoding").?);
    try std.testing.expectEqual(@as(i64, 6), json.getInt(payload, "bytesWritten").?);
    try std.testing.expectEqual(@as(i64, 6), json.getInt(payload, "totalSize").?);
    try std.testing.expectEqualStrings(api.sha256Hex(a, "hello\n"), json.getString(payload, "sha256").?);
    try std.testing.expectEqualStrings("hello\n", try api.readWholeFile(ctx, box.path, 1024));

    // A file that is there is added to.
    var more: json.J = .object(a);
    more.put("path", .str(a, box.path));
    more.put("content", .str(a, "more\n"));
    more.put("mode", .str(a, "append"));
    const appended = tools[0].call(ctx, more.v);
    try std.testing.expect(!appended.is_error);
    try std.testing.expectEqualStrings("append", json.getString(appended.structured.?, "mode").?);
    try std.testing.expectEqual(@as(i64, 11), json.getInt(appended.structured.?, "totalSize").?);
    try std.testing.expectEqualStrings("hello\nmore\n", try api.readWholeFile(ctx, box.path, 1024));

    // A file that is created is not created twice.
    var create: json.J = .object(a);
    create.put("path", .str(a, box.path));
    create.put("content", .str(a, "again\n"));
    create.put("mode", .str(a, "create"));
    const refused = tools[0].call(ctx, create.v);
    try std.testing.expect(refused.is_error);
    try std.testing.expect(std.mem.indexOf(u8, refused.text, "already exists") != null);
    // The file that was there is still there.
    try std.testing.expectEqualStrings("hello\nmore\n", try api.readWholeFile(ctx, box.path, 1024));

    // A file that is not there yet is created.
    const other = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &box.tmp.sub_path, "other.txt" });
    var made: json.J = .object(a);
    made.put("path", .str(a, other));
    made.put("content", .str(a, "new\n"));
    made.put("mode", .str(a, "create"));
    const created = tools[0].call(ctx, made.v);
    try std.testing.expect(!created.is_error);
    try std.testing.expectEqualStrings("new\n", try api.readWholeFile(ctx, other, 1024));
}

test "content can be written as base64" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const ctx: api.Context = .{ .a = a, .io = std.testing.io };

    var box = try Sandbox.init(a);
    defer box.deinit();

    var args: json.J = .object(a);
    args.put("path", .str(a, box.path));
    args.put("content", .str(a, "aGVsbG8gd29ybGQ=\n"));
    args.put("encoding", .str(a, "base64"));
    const written = tools[0].call(ctx, args.v);
    try std.testing.expect(!written.is_error);
    try std.testing.expectEqualStrings("base64", json.getString(written.structured.?, "encoding").?);
    try std.testing.expectEqual(@as(i64, 11), json.getInt(written.structured.?, "bytesWritten").?);
    try std.testing.expectEqualStrings("hello world", try api.readWholeFile(ctx, box.path, 1024));
}

test "a piece of a file is replaced" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const ctx: api.Context = .{ .a = a, .io = std.testing.io };

    var box = try Sandbox.init(a);
    defer box.deinit();
    try box.put(ctx, "one\ntwo\nthree\n");

    var args: json.J = .object(a);
    args.put("path", .str(a, box.path));
    args.put("old_string", .str(a, "two"));
    args.put("new_string", .str(a, "two and a half"));
    const edited = tools[1].call(ctx, args.v);
    try std.testing.expect(!edited.is_error);
    try std.testing.expectEqualStrings("one\ntwo and a half\nthree\n", try api.readWholeFile(ctx, box.path, 1024));

    const payload = edited.structured.?;
    try std.testing.expectEqual(@as(i64, 1), json.getInt(payload, "editsApplied").?);
    try std.testing.expectEqual(@as(i64, 1), json.getInt(payload, "replacements").?);
    try std.testing.expectEqual(@as(i64, 4), json.getInt(payload, "totalLinesBefore").?);
    try std.testing.expectEqual(@as(i64, 4), json.getInt(payload, "totalLinesAfter").?);
    // The answer is the diff, and it says which line went.
    try std.testing.expect(std.mem.indexOf(u8, edited.text, "-two\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, edited.text, "+two and a half\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, json.getString(payload, "diff").?, "@@") != null);
}

test "a match that is not sure is refused, and replace_all accepts it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const ctx: api.Context = .{ .a = a, .io = std.testing.io };

    var box = try Sandbox.init(a);
    defer box.deinit();
    try box.put(ctx, "a\na\nb\n");

    var args: json.J = .object(a);
    args.put("path", .str(a, box.path));
    args.put("old_string", .str(a, "a"));
    args.put("new_string", .str(a, "c"));
    const refused = tools[1].call(ctx, args.v);
    try std.testing.expect(refused.is_error);
    try std.testing.expect(std.mem.indexOf(u8, refused.text, "matched 2 times") != null);
    // The lines the two matches are on are named, so the caller can be more
    // exact.
    try std.testing.expect(std.mem.indexOf(u8, refused.text, "lines: 1,2") != null);
    // Nothing was changed.
    try std.testing.expectEqualStrings("a\na\nb\n", try api.readWholeFile(ctx, box.path, 1024));

    var every: json.J = .object(a);
    every.put("path", .str(a, box.path));
    every.put("old_string", .str(a, "a"));
    every.put("new_string", .str(a, "c"));
    every.put("replace_all", .boolean(a, true));
    const edited = tools[1].call(ctx, every.v);
    try std.testing.expect(!edited.is_error);
    try std.testing.expectEqualStrings("c\nc\nb\n", try api.readWholeFile(ctx, box.path, 1024));
    try std.testing.expectEqual(@as(i64, 2), json.getInt(edited.structured.?, "replacements").?);
}

test "the number of replacements can be stated" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const ctx: api.Context = .{ .a = a, .io = std.testing.io };

    var box = try Sandbox.init(a);
    defer box.deinit();
    try box.put(ctx, "x\nx\n");

    // Two are expected, and two are there.
    var args: json.J = .object(a);
    args.put("path", .str(a, box.path));
    args.put("old_string", .str(a, "x"));
    args.put("new_string", .str(a, "y"));
    args.put("expected_replacements", .int(a, 2));
    const edited = tools[1].call(ctx, args.v);
    try std.testing.expect(!edited.is_error);
    try std.testing.expectEqualStrings("y\ny\n", try api.readWholeFile(ctx, box.path, 1024));
    try std.testing.expectEqual(@as(i64, 2), json.getInt(edited.structured.?, "replacements").?);

    // One is expected, and there are two.
    var wrong: json.J = .object(a);
    wrong.put("path", .str(a, box.path));
    wrong.put("old_string", .str(a, "y"));
    wrong.put("new_string", .str(a, "z"));
    wrong.put("expected_replacements", .int(a, 1));
    const refused = tools[1].call(ctx, wrong.v);
    try std.testing.expect(refused.is_error);
    try std.testing.expect(std.mem.indexOf(u8, refused.text, "expected 1 occurrence(s), found 2 (lines: 1,2)") != null);
    try std.testing.expectEqualStrings("y\ny\n", try api.readWholeFile(ctx, box.path, 1024));
}

test "a range of lines is replaced" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const ctx: api.Context = .{ .a = a, .io = std.testing.io };

    var box = try Sandbox.init(a);
    defer box.deinit();
    try box.put(ctx, "one\ntwo\nthree\n");

    var args: json.J = .object(a);
    args.put("path", .str(a, box.path));
    args.put("startLine", .int(a, 2));
    args.put("endLine", .int(a, 2));
    args.put("content", .str(a, "TWO\nAND A HALF"));
    const edited = tools[1].call(ctx, args.v);
    try std.testing.expect(!edited.is_error);
    try std.testing.expectEqualStrings("one\nTWO\nAND A HALF\nthree\n", try api.readWholeFile(ctx, box.path, 1024));
    try std.testing.expectEqual(@as(i64, 1), json.getInt(edited.structured.?, "editsApplied").?);
    try std.testing.expectEqual(@as(i64, 1), json.getInt(edited.structured.?, "replacements").?);

    // A range that is not in the file is refused, and a range with no
    // content is refused too.
    var past: json.J = .object(a);
    past.put("path", .str(a, box.path));
    past.put("startLine", .int(a, 9));
    past.put("content", .str(a, "x"));
    try std.testing.expect(tools[1].call(ctx, past.v).is_error);

    var empty: json.J = .object(a);
    empty.put("path", .str(a, box.path));
    empty.put("startLine", .int(a, 1));
    try std.testing.expect(tools[1].call(ctx, empty.v).is_error);
}

test "a dry run changes nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const ctx: api.Context = .{ .a = a, .io = std.testing.io };

    var box = try Sandbox.init(a);
    defer box.deinit();
    try box.put(ctx, "one\ntwo\n");

    var args: json.J = .object(a);
    args.put("path", .str(a, box.path));
    args.put("old_string", .str(a, "two"));
    args.put("new_string", .str(a, "TWO"));
    args.put("dryRun", .boolean(a, true));
    const edited = tools[1].call(ctx, args.v);
    try std.testing.expect(!edited.is_error);
    try std.testing.expect(json.getBool(edited.structured.?, "dryRun").?);
    // The file is as it was, and the diff still says what would have changed.
    try std.testing.expectEqualStrings("one\ntwo\n", try api.readWholeFile(ctx, box.path, 1024));
    try std.testing.expect(std.mem.indexOf(u8, json.getString(edited.structured.?, "diff").?, "+TWO\n") != null);
}

test "a list of changes is applied in turn" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const ctx: api.Context = .{ .a = a, .io = std.testing.io };

    var box = try Sandbox.init(a);
    defer box.deinit();
    try box.put(ctx, "one\ntwo\nthree\n");

    var list: json.J = .array(a);
    var first: json.J = .object(a);
    first.put("old_string", .str(a, "one"));
    first.put("new_string", .str(a, "1"));
    list.add(first);
    var second: json.J = .object(a);
    second.put("old_string", .str(a, "three"));
    second.put("new_string", .str(a, "3"));
    list.add(second);

    var args: json.J = .object(a);
    args.put("path", .str(a, box.path));
    args.put("edits", list);
    const edited = tools[1].call(ctx, args.v);
    try std.testing.expect(!edited.is_error);
    try std.testing.expectEqualStrings("1\ntwo\n3\n", try api.readWholeFile(ctx, box.path, 1024));
    try std.testing.expectEqual(@as(i64, 2), json.getInt(edited.structured.?, "editsApplied").?);
    try std.testing.expectEqual(@as(i64, 2), json.getInt(edited.structured.?, "replacements").?);
}

test "both tools are described by a schema that can be checked" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try std.testing.expectEqualStrings("write_file", tools[0].name);
    try std.testing.expectEqual(api.Tier.write, tools[0].tier);
    try std.testing.expectEqualStrings("edit_file", tools[1].name);
    try std.testing.expectEqual(api.Tier.write, tools[1].tier);

    const write_schema = try json.parse(a, tools[0].schema);
    try std.testing.expect(api.validateArgs(write_schema, try json.parse(a, "{\"path\":\"x\",\"content\":\"y\"}")));
    // A field the schema does not name is refused.
    try std.testing.expect(!api.validateArgs(write_schema, try json.parse(a, "{\"path\":\"x\",\"other\":1}")));

    const edit_schema = try json.parse(a, tools[1].schema);
    try std.testing.expect(api.validateArgs(edit_schema, try json.parse(a, "{\"path\":\"x\",\"old_string\":\"a\",\"new_string\":\"b\"}")));
    try std.testing.expect(!api.validateArgs(edit_schema, try json.parse(a, "{\"path\":\"x\",\"other\":1}")));
    // A call that says nothing about what to change is refused as well.
    try std.testing.expect(!api.validateArgs(edit_schema, try json.parse(a, "{}")));
}
