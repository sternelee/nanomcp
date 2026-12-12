//! The file system tools a web agent drives this machine with: what a
//! directory holds, and what a file says.
//!
//! Both tools only read, so both sit in the read tier. The dispatch decides
//! whether that tier is switched on before a handler is reached, which is why
//! nothing here asks whether it is allowed: a handler answers with what it
//! found, or with the reason it could not find it.
const std = @import("std");
const Io = std.Io;
const json = @import("json_util.zig");
const api = @import("builtin_api.zig");

/// The most bytes a read may return, however many were asked for.
const max_bytes_cap: i64 = 1048576;
/// The most lines one read may return, however many were asked for.
const max_lines_cap: i64 = 2000;
/// The lines a read returns when the caller named no range.
const default_line_count: i64 = 400;
/// How large a file may be before it is read by byte range rather than by
/// line: lines are found by holding the whole text, and past this size the
/// holding costs more than the read is worth.
const line_read_limit: u64 = 16777216;

/// The tools this module offers.
pub const tools: []const api.Tool = &.{
    .{
        .name = "list_directory",
        .title = "List directory",
        .description = "List directory entries (depth 1-3).",
        .tier = .read,
        .schema =
        \\{"type":"object","properties":{"path":{"type":"string"},"depth":{"type":"integer","minimum":1,"maximum":3},"includeHidden":{"type":"boolean"}},"additionalProperties":false}
        ,
        .call = listDirectory,
    },
    .{
        .name = "read_file",
        .title = "Read file",
        .description = "Read UTF-8 or base64 file chunks.",
        .tier = .read,
        .schema =
        \\{"type":"object","properties":{"path":{"type":"string","minLength":1},"encoding":{"type":"string","enum":["utf8","base64"]},"maxBytes":{"type":"integer","minimum":1,"maximum":1048576},"offset":{"type":"integer","minimum":0},"limit":{"type":"integer","minimum":1,"maximum":2000},"byteOffset":{"type":"integer","minimum":0},"startLine":{"type":"integer","minimum":1},"endLine":{"type":"integer","minimum":1},"maxLines":{"type":"integer","minimum":1,"maximum":2000},"withLineNumbers":{"type":"boolean"}},"required":["path"],"additionalProperties":false}
        ,
        .call = readFile,
    },
};

/// What a directory holds, and how deep the walk went.
fn listDirectory(ctx: api.Context, args: json.Value) api.Outcome {
    const named = json.getString(args, "path") orelse ".";
    const root = api.resolvePath(ctx, named, true) catch |err| {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
    };
    const depth = clampDepth(json.getInt(args, "depth") orelse 1);
    const hidden = json.getBool(args, "includeHidden") orelse false;

    var walk: Walk = .{
        .ctx = ctx,
        .root = root,
        .depth = depth,
        .include_hidden = hidden,
        .entries = .array(ctx.a),
    };
    walk.read(root, "", 1) catch |err| {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
    };

    var payload: json.J = .object(ctx.a);
    payload.put("root", .str(ctx.a, root));
    payload.put("count", .int(ctx.a, @intCast(walk.count)));
    payload.put("truncated", .boolean(ctx.a, walk.truncated));
    payload.put("entries", .from(ctx.a, walk.entries.v));
    return api.okJson(ctx, payload.v);
}

/// A directory entry as the operating system saw it.
const Item = struct {
    name: []const u8,
    kind: Io.File.Kind,
};

/// The walk over a directory tree, and what it found.
const Walk = struct {
    ctx: api.Context,
    root: []const u8,
    depth: u8,
    include_hidden: bool,
    entries: json.J,
    count: usize = 0,
    truncated: bool = false,

    /// Lists one directory and, below it, the directories it holds.
    fn read(self: *Walk, dir_path: []const u8, rel: []const u8, level: u8) !void {
        var dir = try Io.Dir.openDirAbsolute(self.ctx.io, dir_path, .{ .iterate = true });
        defer dir.close(self.ctx.io);

        var found: std.ArrayList(Item) = .empty;
        var it = dir.iterate();
        while (try it.next(self.ctx.io)) |entry| {
            // The name points into the reader's own buffer, which the next
            // read overwrites, so it is copied before it is kept.
            try found.append(self.ctx.a, .{ .name = try self.ctx.a.dupe(u8, entry.name), .kind = entry.kind });
        }
        // Names are compared as bytes, so the order is the same on every
        // machine and does not shift with the user's locale.
        std.mem.sort(Item, found.items, {}, lessByName);

        for (found.items) |item| {
            if (!self.include_hidden and item.name.len > 0 and item.name[0] == '.') continue;
            // The path a caller sees is relative to the root and always uses
            // a forward slash, whatever separator the machine uses.
            const child_rel = if (rel.len == 0)
                item.name
            else
                try std.fmt.allocPrint(self.ctx.a, "{s}/{s}", .{ rel, item.name });

            var entry: json.J = .object(self.ctx.a);
            entry.put("name", .str(self.ctx.a, item.name));
            entry.put("path", .str(self.ctx.a, child_rel));
            entry.put("type", .str(self.ctx.a, kindName(item.kind)));
            self.entries.add(entry);
            self.count += 1;

            // The listing stops at the cap, and says so: a list that was cut
            // short must not read as though it were the whole tree.
            if (self.count >= api.max_directory_entries) {
                self.truncated = true;
                return;
            }
            // Only a directory is walked into: a link is reported as a link,
            // which keeps the walk from following one back to itself.
            if (item.kind == .directory and level < self.depth) {
                const sub = try std.fs.path.join(self.ctx.a, &.{ self.root, child_rel });
                try self.read(sub, child_rel, level + 1);
                if (self.truncated) return;
            }
        }
    }
};

/// Names in byte order.
fn lessByName(_: void, lhs: Item, rhs: Item) bool {
    return std.mem.lessThan(u8, lhs.name, rhs.name);
}

/// What an entry is called in the payload. Anything that is neither a
/// directory nor a link is called a file, since that is what it is to read.
fn kindName(kind: Io.File.Kind) []const u8 {
    return switch (kind) {
        .directory => "directory",
        .sym_link => "symlink",
        else => "file",
    };
}

/// How deep the walk goes, whatever the caller asked for.
fn clampDepth(depth: i64) u8 {
    return @intCast(std.math.clamp(depth, 1, 3));
}

/// What a file says, by line or by byte.
fn readFile(ctx: api.Context, args: json.Value) api.Outcome {
    const named = json.getString(args, "path") orelse "";
    const file_path = api.resolvePath(ctx, named, true) catch |err| {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
    };
    const encoding = json.getString(args, "encoding") orelse "utf8";
    const base64 = std.mem.eql(u8, encoding, "base64");

    const asked = json.getInt(args, "maxBytes") orelse @as(i64, api.max_read_bytes);
    const byte_limit: usize = @intCast(@min(@min(@max(asked, 1), @as(i64, api.max_read_bytes)), max_bytes_cap));

    const stat = Io.Dir.cwd().statFile(ctx.io, file_path, .{}) catch |err| {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
    };
    if (stat.kind != .file) {
        return api.fail(ctx, "Target \"{s}\" is not a regular file.", .{file_path});
    }
    const size: i64 = @intCast(stat.size);

    if (readsByLine(args, base64)) return readLines(ctx, args, file_path, size, byte_limit);
    return readBytes(ctx, args, file_path, size, byte_limit, base64, encoding);
}

/// Whether a read is by line rather than by byte. Only text is read by line,
/// and only when the caller asked about lines and did not ask for a byte
/// range of its own: in line mode `offset` means a line number.
fn readsByLine(args: json.Value, base64: bool) bool {
    if (base64) return false;
    if (json.get(args, "byteOffset") != null) return false;
    return json.get(args, "startLine") != null or
        json.get(args, "endLine") != null or
        json.get(args, "maxLines") != null or
        json.get(args, "limit") != null or
        json.get(args, "withLineNumbers") != null or
        json.get(args, "offset") != null;
}

/// The lines of a file, from the first one asked for to the last.
fn readLines(ctx: api.Context, args: json.Value, file_path: []const u8, size: i64, byte_limit: usize) api.Outcome {
    if (@as(u64, @intCast(size)) > line_read_limit) {
        return api.fail(ctx, "File size ({d} bytes) exceeds line-range read limit (16777216 bytes). Use byteOffset or transfer_file read_chunk instead.", .{size});
    }
    const raw = api.readWholeFile(ctx, file_path, @intCast(line_read_limit + 1)) catch |err| {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
    };
    if (!std.unicode.utf8ValidateSlice(raw)) {
        return api.fail(ctx, "File \"{s}\" is not valid UTF-8. Read it with encoding \"base64\" instead.", .{file_path});
    }
    const text = normalizeNewlines(ctx.a, raw) catch return api.fail(ctx, "the tool failed", .{});

    var lines: std.ArrayList([]const u8) = .empty;
    var split = std.mem.splitScalar(u8, text, '\n');
    while (split.next()) |line| {
        lines.append(ctx.a, line) catch return api.fail(ctx, "the tool failed", .{});
    }
    // A text that ended with a newline has one empty piece after the last
    // line, which is the end of the file rather than a line of its own.
    if (text.len > 0 and text[text.len - 1] == '\n') _ = lines.pop();
    const total_lines: i64 = @intCast(lines.items.len);

    // A start past the end of the file reads nothing, so it is clamped before
    // any arithmetic: a caller may name a number no i64 can hold, and adding
    // to it would overflow rather than read nothing.
    const start_line = @min(total_lines + 1, @max(1, json.getInt(args, "startLine") orelse json.getInt(args, "offset") orelse 1));
    const wanted_lines = json.getInt(args, "limit") orelse json.getInt(args, "maxLines");
    // The cap is what the caller asked for, but never more than a read may
    // return, so a large ask cannot flood the answer.
    const line_cap = @min(max_lines_cap, @max(1, wanted_lines orelse max_lines_cap));
    const default_end = @min(total_lines, json.getInt(args, "endLine") orelse (start_line + @min(wanted_lines orelse default_line_count, max_lines_cap) - 1));
    const wanted_end = @min(total_lines, @max(start_line - 1, default_end));
    const end_line = @min(wanted_end, start_line + line_cap - 1);
    const numbered = json.getBool(args, "withLineNumbers") orelse
        (json.get(args, "offset") != null or json.get(args, "limit") != null);

    var content: std.ArrayList(u8) = .empty;
    var lines_read: i64 = 0;
    var last_line = start_line - 1;
    var number = start_line;
    while (number <= end_line) : (number += 1) {
        const body = lines.items[@intCast(number - 1)];
        const piece = if (numbered)
            std.fmt.allocPrint(ctx.a, "{d}: {s}", .{ number, body }) catch return api.fail(ctx, "the tool failed", .{})
        else
            body;
        const separator: usize = if (lines_read == 0) 0 else 1;
        // The first line is always taken, even when it is longer than the
        // limit: an answer that says nothing is worse than a long one.
        if (lines_read > 0 and content.items.len + separator + piece.len > byte_limit) break;
        if (separator == 1) content.append(ctx.a, '\n') catch return api.fail(ctx, "the tool failed", .{});
        content.appendSlice(ctx.a, piece) catch return api.fail(ctx, "the tool failed", .{});
        lines_read += 1;
        last_line = number;
    }
    const cut_short = lines_read > 0 and last_line < end_line;
    const eof = last_line >= total_lines;

    var payload: json.J = .object(ctx.a);
    payload.put("path", .str(ctx.a, file_path));
    payload.put("encoding", .str(ctx.a, "utf8"));
    payload.put("size", .int(ctx.a, size));
    payload.put("totalLines", .int(ctx.a, total_lines));
    payload.put("startLine", .int(ctx.a, if (total_lines == 0) 0 else @min(start_line, total_lines)));
    payload.put("endLine", .int(ctx.a, if (total_lines == 0) 0 else @max(0, last_line)));
    payload.put("linesRead", .int(ctx.a, lines_read));
    payload.put("bytesRead", .int(ctx.a, @intCast(content.items.len)));
    payload.put("eof", .boolean(ctx.a, eof));
    payload.put("truncated", .boolean(ctx.a, cut_short or last_line < total_lines));
    payload.put("content", .str(ctx.a, content.items));

    // The text is the file's own words, not a document about them: the
    // payload carries the fields, and the text carries what was read.
    return .{ .text = content.items, .structured = payload.v };
}

/// The bytes of a file, from an offset onwards.
fn readBytes(
    ctx: api.Context,
    args: json.Value,
    file_path: []const u8,
    size: i64,
    byte_limit: usize,
    base64: bool,
    encoding: []const u8,
) api.Outcome {
    const byte_offset = @max(0, json.getInt(args, "byteOffset") orelse json.getInt(args, "offset") orelse 0);

    var payload: json.J = .object(ctx.a);
    payload.put("path", .str(ctx.a, file_path));
    payload.put("encoding", .str(ctx.a, encoding));
    payload.put("size", .int(ctx.a, size));

    if (byte_offset >= size) {
        payload.put("byteOffset", .int(ctx.a, byte_offset));
        payload.put("bytesRead", .int(ctx.a, 0));
        payload.put("nextOffset", .int(ctx.a, size));
        payload.put("eof", .boolean(ctx.a, true));
        payload.put("truncated", .boolean(ctx.a, false));
        payload.put("content", .str(ctx.a, ""));
        return .{ .text = "", .structured = payload.v };
    }

    const want: usize = @intCast(@min(size - byte_offset, @as(i64, @intCast(byte_limit))));
    const bytes = api.readRange(ctx, file_path, @intCast(byte_offset), want) catch |err| {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
    };
    const content: []const u8 = if (base64)
        api.base64Encode(ctx.a, bytes)
    else blk: {
        if (!std.unicode.utf8ValidateSlice(bytes)) {
            return api.fail(ctx, "File \"{s}\" is not valid UTF-8. Read it with encoding \"base64\" instead.", .{file_path});
        }
        break :blk @as([]const u8, bytes);
    };
    const bytes_read: i64 = @intCast(bytes.len);
    const next_offset = byte_offset + bytes_read;
    const eof = next_offset >= size;

    payload.put("byteOffset", .int(ctx.a, byte_offset));
    payload.put("bytesRead", .int(ctx.a, bytes_read));
    payload.put("nextOffset", .int(ctx.a, next_offset));
    payload.put("eof", .boolean(ctx.a, eof));
    payload.put("truncated", .boolean(ctx.a, !eof));
    payload.put("content", .str(ctx.a, content));
    return .{ .text = content, .structured = payload.v };
}

/// The text of a file with the windows line endings folded into one break.
fn normalizeNewlines(a: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < bytes.len) {
        if (bytes[i] == '\r' and i + 1 < bytes.len and bytes[i + 1] == '\n') {
            try out.append(a, '\n');
            i += 2;
            continue;
        }
        try out.append(a, bytes[i]);
        i += 1;
    }
    return out.items;
}

/// The tool with that name.
fn toolNamed(name: []const u8) *const api.Tool {
    for (tools) |*tool| {
        if (std.mem.eql(u8, tool.name, name)) return tool;
    }
    unreachable;
}

/// The entry a listing gave for that path.
fn entryNamed(payload: json.Value, path: []const u8) ?json.Value {
    const entries = json.getArray(payload, "entries") orelse return null;
    for (entries.items) |item| {
        const given = json.getString(item, "path") orelse continue;
        if (std.mem.eql(u8, given, path)) return item;
    }
    return null;
}

/// A file with the given text, under a directory.
fn writeFile(a: std.mem.Allocator, dir: []const u8, name: []const u8, text: []const u8) !void {
    var file = try Io.Dir.cwd().createFile(std.testing.io, try std.fs.path.join(a, &.{ dir, name }), .{ .truncate = true });
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, text);
}

/// A directory under a directory.
fn makeDir(a: std.mem.Allocator, dir: []const u8, name: []const u8) !void {
    try Io.Dir.cwd().createDirPath(std.testing.io, try std.fs.path.join(a, &.{ dir, name }));
}

test "a directory is listed by name, to the depth that was asked for" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try Io.Dir.cwd().createDirPath(std.testing.io, dir);

    try writeFile(a, dir, "b.txt", "b");
    try writeFile(a, dir, "a.txt", "a");
    try writeFile(a, dir, ".hidden.txt", "h");
    try makeDir(a, dir, "sub");
    try writeFile(a, dir, "sub/inner.txt", "i");
    try makeDir(a, dir, "sub/deep");
    try writeFile(a, dir, "sub/deep/deepest.txt", "d");

    const ctx: api.Context = .{ .a = a, .io = std.testing.io };
    const list = toolNamed("list_directory");

    // Depth one is what is in the directory itself: nothing hidden, and
    // nothing from the directories it holds.
    const shallow = list.call(ctx, try json.parse(a, try std.fmt.allocPrint(a, "{{\"path\":\"{s}\"}}", .{dir})));
    try std.testing.expect(!shallow.is_error);
    const shallow_payload = shallow.structured.?;
    try std.testing.expectEqual(@as(i64, 3), json.getInt(shallow_payload, "count").?);
    try std.testing.expect(!json.getBool(shallow_payload, "truncated").?);
    try std.testing.expect(std.fs.path.isAbsolute(json.getString(shallow_payload, "root").?));
    try std.testing.expect(entryNamed(shallow_payload, "a.txt") != null);
    try std.testing.expect(entryNamed(shallow_payload, "sub") != null);
    try std.testing.expect(entryNamed(shallow_payload, ".hidden.txt") == null);
    try std.testing.expect(entryNamed(shallow_payload, "sub/inner.txt") == null);
    // A directory is called a directory, and a file a file.
    try std.testing.expectEqualStrings("directory", json.getString(entryNamed(shallow_payload, "sub").?, "type").?);
    try std.testing.expectEqualStrings("file", json.getString(entryNamed(shallow_payload, "a.txt").?, "type").?);

    // Two deep shows what the directories hold as well: the entries of the
    // root are the first depth, and what they hold is the second.
    const deeper = list.call(ctx, try json.parse(a, try std.fmt.allocPrint(a, "{{\"path\":\"{s}\",\"depth\":2}}", .{dir})));
    const deeper_payload = deeper.structured.?;
    try std.testing.expectEqual(@as(i64, 5), json.getInt(deeper_payload, "count").?);
    try std.testing.expect(entryNamed(deeper_payload, "sub/inner.txt") != null);
    try std.testing.expect(entryNamed(deeper_payload, "sub/deep/deepest.txt") == null);

    // Three deep reaches the deepest file.
    const deepest = list.call(ctx, try json.parse(a, try std.fmt.allocPrint(a, "{{\"path\":\"{s}\",\"depth\":3}}", .{dir})));
    const deepest_payload = deepest.structured.?;
    try std.testing.expectEqual(@as(i64, 6), json.getInt(deepest_payload, "count").?);
    try std.testing.expect(entryNamed(deepest_payload, "sub/deep/deepest.txt") != null);

    // A hidden name is left out unless it is asked for.
    const hidden = list.call(ctx, try json.parse(a, try std.fmt.allocPrint(a, "{{\"path\":\"{s}\",\"includeHidden\":true}}", .{dir})));
    const hidden_payload = hidden.structured.?;
    try std.testing.expectEqual(@as(i64, 4), json.getInt(hidden_payload, "count").?);
    try std.testing.expect(entryNamed(hidden_payload, ".hidden.txt") != null);
}

test "a listing stops at the cap and says that it did" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try Io.Dir.cwd().createDirPath(std.testing.io, dir);

    var i: usize = 0;
    while (i < api.max_directory_entries + 5) : (i += 1) {
        try writeFile(a, dir, try std.fmt.allocPrint(a, "f{d:0>3}", .{i}), "");
    }

    const ctx: api.Context = .{ .a = a, .io = std.testing.io };
    const outcome = toolNamed("list_directory").call(ctx, try json.parse(a, try std.fmt.allocPrint(a, "{{\"path\":\"{s}\"}}", .{dir})));
    const payload = outcome.structured.?;
    try std.testing.expectEqual(@as(i64, @intCast(api.max_directory_entries)), json.getInt(payload, "count").?);
    try std.testing.expect(json.getBool(payload, "truncated").?);
}

test "a file is read by line, and numbered when a range was asked for" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try Io.Dir.cwd().createDirPath(std.testing.io, dir);
    try writeFile(a, dir, "lines.txt", "one\ntwo\nthree\nfour\nfive\n");

    const ctx: api.Context = .{ .a = a, .io = std.testing.io };
    const read = toolNamed("read_file");

    // A plain range of lines comes back as the lines themselves.
    const plain = read.call(ctx, try json.parse(a, try std.fmt.allocPrint(a, "{{\"path\":\"{s}/lines.txt\",\"startLine\":2,\"endLine\":3}}", .{dir})));
    const plain_payload = plain.structured.?;
    try std.testing.expectEqualStrings("two\nthree", plain.text);
    try std.testing.expectEqual(@as(i64, 5), json.getInt(plain_payload, "totalLines").?);
    try std.testing.expectEqual(@as(i64, 2), json.getInt(plain_payload, "linesRead").?);
    try std.testing.expectEqual(@as(i64, 2), json.getInt(plain_payload, "startLine").?);
    try std.testing.expectEqual(@as(i64, 3), json.getInt(plain_payload, "endLine").?);
    try std.testing.expect(!json.getBool(plain_payload, "eof").?);
    try std.testing.expect(json.getBool(plain_payload, "truncated").?);

    // An offset is a line number in this mode, and a range asked for this
    // way is numbered.
    const numbered = read.call(ctx, try json.parse(a, try std.fmt.allocPrint(a, "{{\"path\":\"{s}/lines.txt\",\"offset\":2,\"limit\":2}}", .{dir})));
    const numbered_payload = numbered.structured.?;
    try std.testing.expectEqualStrings("2: two\n3: three", numbered.text);
    try std.testing.expectEqual(@as(i64, 2), json.getInt(numbered_payload, "linesRead").?);

    // The number of lines asked for caps the range.
    const capped = read.call(ctx, try json.parse(a, try std.fmt.allocPrint(a, "{{\"path\":\"{s}/lines.txt\",\"maxLines\":2,\"withLineNumbers\":true}}", .{dir})));
    try std.testing.expectEqualStrings("1: one\n2: two", capped.text);

    // The byte limit cuts the lines short, and the answer says so.
    const short = read.call(ctx, try json.parse(a, try std.fmt.allocPrint(a, "{{\"path\":\"{s}/lines.txt\",\"startLine\":1,\"maxBytes\":5}}", .{dir})));
    const short_payload = short.structured.?;
    try std.testing.expectEqualStrings("one", short.text);
    try std.testing.expectEqual(@as(i64, 1), json.getInt(short_payload, "linesRead").?);
    try std.testing.expect(json.getBool(short_payload, "truncated").?);
    try std.testing.expect(!json.getBool(short_payload, "eof").?);
}

test "a file is read by byte, from an offset, as text or as base64" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try Io.Dir.cwd().createDirPath(std.testing.io, dir);
    try writeFile(a, dir, "bytes.txt", "hello world");

    const ctx: api.Context = .{ .a = a, .io = std.testing.io };
    const read = toolNamed("read_file");

    // A byte offset reads from that offset onwards.
    const tail = read.call(ctx, try json.parse(a, try std.fmt.allocPrint(a, "{{\"path\":\"{s}/bytes.txt\",\"byteOffset\":6}}", .{dir})));
    const tail_payload = tail.structured.?;
    try std.testing.expectEqualStrings("world", tail.text);
    try std.testing.expectEqual(@as(i64, 5), json.getInt(tail_payload, "bytesRead").?);
    try std.testing.expectEqual(@as(i64, 11), json.getInt(tail_payload, "nextOffset").?);
    try std.testing.expect(json.getBool(tail_payload, "eof").?);
    try std.testing.expect(!json.getBool(tail_payload, "truncated").?);

    // An offset past the end reads nothing, and says the file is over.
    const past = read.call(ctx, try json.parse(a, try std.fmt.allocPrint(a, "{{\"path\":\"{s}/bytes.txt\",\"byteOffset\":50}}", .{dir})));
    const past_payload = past.structured.?;
    try std.testing.expectEqualStrings("", past.text);
    try std.testing.expectEqual(@as(i64, 0), json.getInt(past_payload, "bytesRead").?);
    try std.testing.expectEqual(@as(i64, 11), json.getInt(past_payload, "nextOffset").?);
    try std.testing.expect(json.getBool(past_payload, "eof").?);

    // Base64 is the way to read bytes that are not text.
    const encoded = read.call(ctx, try json.parse(a, try std.fmt.allocPrint(a, "{{\"path\":\"{s}/bytes.txt\",\"encoding\":\"base64\"}}", .{dir})));
    const encoded_payload = encoded.structured.?;
    try std.testing.expectEqualStrings("aGVsbG8gd29ybGQ=", encoded.text);
    try std.testing.expectEqualStrings("base64", json.getString(encoded_payload, "encoding").?);
    try std.testing.expectEqual(@as(i64, 11), json.getInt(encoded_payload, "bytesRead").?);
}

test "a line number past the end of the file reads nothing, and does not fall over" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try Io.Dir.cwd().createDirPath(std.testing.io, dir);
    try writeFile(a, dir, "three.txt", "one\ntwo\nthree\n");
    const file = try std.fs.path.join(a, &.{ dir, "three.txt" });

    const ctx: api.Context = .{ .a = a, .io = std.testing.io };
    const read = toolNamed("read_file");

    // A number no arithmetic on it can hold: it is clamped before anything
    // is added to it, so the read says there is nothing rather than taking
    // the whole process down with it.
    const far = read.call(ctx, try json.parse(a, try std.fmt.allocPrint(a, "{{\"path\":\"{s}\",\"startLine\":9223372036854775807,\"limit\":100}}", .{file})));
    try std.testing.expect(!far.is_error);
    const far_payload = far.structured.?;
    try std.testing.expectEqual(@as(i64, 0), json.getInt(far_payload, "linesRead").?);
    try std.testing.expectEqualStrings("", json.getString(far_payload, "content").?);
    try std.testing.expectEqual(@as(i64, 3), json.getInt(far_payload, "totalLines").?);

    // The same with an end line no arithmetic can hold.
    const wide = read.call(ctx, try json.parse(a, try std.fmt.allocPrint(a, "{{\"path\":\"{s}\",\"endLine\":9223372036854775807}}", .{file})));
    try std.testing.expect(!wide.is_error);
    try std.testing.expectEqualStrings("one\ntwo\nthree", wide.text);
}

test "a target that is not a regular file is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try Io.Dir.cwd().createDirPath(std.testing.io, dir);
    try makeDir(a, dir, "sub");

    const ctx: api.Context = .{ .a = a, .io = std.testing.io };
    const outcome = toolNamed("read_file").call(ctx, try json.parse(a, try std.fmt.allocPrint(a, "{{\"path\":\"{s}/sub\"}}", .{dir})));
    try std.testing.expect(outcome.is_error);
    try std.testing.expect(std.mem.indexOf(u8, outcome.text, "is not a regular file") != null);

    // A path that is not there is refused in words the caller can act on.
    const missing = toolNamed("read_file").call(ctx, try json.parse(a, try std.fmt.allocPrint(a, "{{\"path\":\"{s}/nothing.txt\"}}", .{dir})));
    try std.testing.expect(missing.is_error);
    try std.testing.expectEqualStrings("No such file or directory.", missing.text);
}

test "both tools describe themselves with a schema that refuses what it does not name" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try std.testing.expectEqual(@as(usize, 2), tools.len);
    try std.testing.expectEqualStrings("List directory entries (depth 1-3).", toolNamed("list_directory").description);
    try std.testing.expectEqualStrings("Read UTF-8 or base64 file chunks.", toolNamed("read_file").description);

    for (tools) |tool| {
        try std.testing.expectEqual(api.Tier.read, tool.tier);
        const schema = try json.parse(a, tool.schema);
        // A call the schema promises is taken.
        try std.testing.expect(api.validateArgs(schema, try json.parse(a, "{\"path\":\"x\"}")));
        // One that names a field the schema does not is refused.
        try std.testing.expect(!api.validateArgs(schema, try json.parse(a, "{\"path\":\"x\",\"other\":1}")));
    }

    // A file cannot be read without being named.
    const read_schema = try json.parse(a, toolNamed("read_file").schema);
    try std.testing.expect(!api.validateArgs(read_schema, try json.parse(a, "{}")));
    // A directory may be listed without being named, but not with a depth
    // the schema does not promise.
    const list_schema = try json.parse(a, toolNamed("list_directory").schema);
    try std.testing.expect(api.validateArgs(list_schema, try json.parse(a, "{}")));
    try std.testing.expect(!api.validateArgs(list_schema, try json.parse(a, "{\"depth\":9}")));
}
