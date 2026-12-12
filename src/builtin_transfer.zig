//! Moving files around on this machine: what a path holds, the chunks of a
//! file, the copying and moving of one file to another, and the taking away
//! of a file.
//!
//! The tool sits in the write tier because most of what it does changes the
//! machine. Two of its actions only read, but the dispatch gates a tool as a
//! whole, so a handler never decides whether it may run: it answers with
//! what it found, or with the reason it could not find it.
//!
//! The actions themselves live in two other files: the ones that work on this
//! machine's own files, and the two that talk to a URL. This file holds the
//! tool: what it is called, what it promises, and which action is which.
const std = @import("std");
const Io = std.Io;
const json = @import("json_util.zig");
const api = @import("builtin_api.zig");
const local = @import("builtin_transfer_local.zig");
const url = @import("builtin_transfer_url.zig");

/// The tools this module offers.
pub const tools: []const api.Tool = &.{
    .{
        .name = "transfer_file",
        .title = "Transfer and manage files",
        .description = "Stat, chunks, copy/move/delete, or URL transfer.",
        .tier = .write,
        .schema =
        \\{"type":"object","properties":{"action":{"type":"string","enum":["stat","read_chunk","write_chunk","copy","move","delete","download_url","upload_url"]},"path":{"type":"string","minLength":1},"destination":{"type":"string","minLength":1},"offset":{"type":"integer","minimum":0},"length":{"type":"integer","minimum":1,"maximum":1048576},"dataBase64":{"type":"string"},"truncate":{"type":"boolean"},"eof":{"type":"boolean"},"expectedChunkSha256":{"type":"string"},"expectedFileSha256":{"type":"string"},"overwrite":{"type":"boolean"},"recursive":{"type":"boolean"},"url":{"type":"string","minLength":1},"method":{"type":"string","enum":["PUT","POST"]},"multipartField":{"type":"string","minLength":1},"contentType":{"type":"string"},"headers":{"type":"object","additionalProperties":{"type":"string"}},"timeoutMs":{"type":"integer","minimum":1000,"maximum":120000}},"required":["action","path"],"additionalProperties":false}
        ,
        .call = transferFile,
    },
};

/// The one tool, and the action inside it that was asked for.
fn transferFile(ctx: api.Context, args: json.Value) api.Outcome {
    const action = json.getString(args, "action") orelse "";
    if (std.mem.eql(u8, action, "stat")) return local.statPath(ctx, args);
    if (std.mem.eql(u8, action, "read_chunk")) return local.readChunk(ctx, args);
    if (std.mem.eql(u8, action, "write_chunk")) return local.writeChunk(ctx, args);
    if (std.mem.eql(u8, action, "copy")) return local.transfer(ctx, args, "copy");
    if (std.mem.eql(u8, action, "move")) return local.transfer(ctx, args, "move");
    if (std.mem.eql(u8, action, "delete")) return local.delete(ctx, args);
    if (std.mem.eql(u8, action, "download_url")) return url.download(ctx, args);
    if (std.mem.eql(u8, action, "upload_url")) return url.upload(ctx, args);
    return api.fail(ctx, "Unsupported transfer_file action: {s}", .{action});
}

/// The tool with that name.
fn toolNamed(name: []const u8) *const api.Tool {
    for (tools) |*tool| {
        if (std.mem.eql(u8, tool.name, name)) return tool;
    }
    unreachable;
}

/// The arguments of a call, with the paths filled in.
fn argsFor(a: std.mem.Allocator, comptime format: []const u8, values: anytype) !json.Value {
    return json.parse(a, try std.fmt.allocPrint(a, format, values));
}

/// A directory to work in, under the workspace's own cache.
fn workDir(a: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]const u8 {
    const dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try Io.Dir.cwd().createDirPath(std.testing.io, dir);
    return dir;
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

test "a file, a directory and a path that is not there are told apart" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try workDir(a, &tmp);
    try writeFile(a, dir, "here.txt", "hello");
    try makeDir(a, dir, "sub");

    const ctx: api.Context = .{ .a = a, .io = std.testing.io };
    const stat = toolNamed("transfer_file");

    const file = stat.call(ctx, try argsFor(a, "{{\"action\":\"stat\",\"path\":\"{s}/here.txt\"}}", .{dir}));
    try std.testing.expect(!file.is_error);
    const file_payload = file.structured.?;
    try std.testing.expect(json.getBool(file_payload, "exists").?);
    try std.testing.expectEqualStrings("file", json.getString(file_payload, "type").?);
    try std.testing.expectEqual(@as(i64, 5), json.getInt(file_payload, "size").?);
    try std.testing.expectEqualStrings(
        "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824",
        json.getString(file_payload, "sha256").?,
    );

    // A directory is a directory, and has no hash of its own.
    const directory = stat.call(ctx, try argsFor(a, "{{\"action\":\"stat\",\"path\":\"{s}/sub\"}}", .{dir}));
    const directory_payload = directory.structured.?;
    try std.testing.expectEqualStrings("directory", json.getString(directory_payload, "type").?);
    try std.testing.expect(json.get(directory_payload, "sha256") == null);

    // A path that is not there is not a failure: the answer says it is not.
    const missing = stat.call(ctx, try argsFor(a, "{{\"action\":\"stat\",\"path\":\"{s}/nothing.txt\"}}", .{dir}));
    try std.testing.expect(!missing.is_error);
    try std.testing.expect(!json.getBool(missing.structured.?, "exists").?);
}

test "a chunk is read from an offset, and the tail of a file is empty" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try workDir(a, &tmp);
    try writeFile(a, dir, "bytes.txt", "hello world");

    const ctx: api.Context = .{ .a = a, .io = std.testing.io };
    const read = toolNamed("transfer_file");

    const chunk = read.call(ctx, try argsFor(a, "{{\"action\":\"read_chunk\",\"path\":\"{s}/bytes.txt\",\"offset\":6,\"length\":5}}", .{dir}));
    const chunk_payload = chunk.structured.?;
    try std.testing.expectEqual(@as(i64, 5), json.getInt(chunk_payload, "bytesRead").?);
    try std.testing.expectEqual(@as(i64, 11), json.getInt(chunk_payload, "nextOffset").?);
    try std.testing.expectEqual(@as(i64, 11), json.getInt(chunk_payload, "totalSize").?);
    try std.testing.expect(json.getBool(chunk_payload, "eof").?);
    try std.testing.expectEqualStrings("d29ybGQ=", json.getString(chunk_payload, "dataBase64").?);

    // An offset past the end reads nothing, and says the file is over.
    const past = read.call(ctx, try argsFor(a, "{{\"action\":\"read_chunk\",\"path\":\"{s}/bytes.txt\",\"offset\":50}}", .{dir}));
    const past_payload = past.structured.?;
    try std.testing.expectEqual(@as(i64, 0), json.getInt(past_payload, "bytesRead").?);
    try std.testing.expectEqual(@as(i64, 11), json.getInt(past_payload, "nextOffset").?);
    try std.testing.expect(json.getBool(past_payload, "eof").?);
    try std.testing.expectEqualStrings("", json.getString(past_payload, "dataBase64").?);
}

test "a chunk is written, and its hash is checked before it reaches the disk" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try workDir(a, &tmp);

    const ctx: api.Context = .{ .a = a, .io = std.testing.io };
    const write = toolNamed("transfer_file");
    const data = api.base64Encode(a, "hello");
    const hash = api.sha256Hex(a, "hello");

    const written = write.call(ctx, try argsFor(a, "{{\"action\":\"write_chunk\",\"path\":\"{s}/new.txt\",\"dataBase64\":\"{s}\",\"expectedChunkSha256\":\"{s}\"}}", .{ dir, data, hash }));
    try std.testing.expect(!written.is_error);
    const payload = written.structured.?;
    try std.testing.expectEqual(@as(i64, 5), json.getInt(payload, "bytesWritten").?);
    try std.testing.expectEqual(@as(i64, 5), json.getInt(payload, "totalSize").?);
    try std.testing.expectEqualStrings(hash, json.getString(payload, "chunkSha256").?);
    const bytes = try api.readWholeFile(ctx, try std.fs.path.join(a, &.{ dir, "new.txt" }), 100);
    try std.testing.expectEqualStrings("hello", bytes);

    // A chunk that is not the one that was asked for is refused, and
    // nothing is written.
    const refused = write.call(ctx, try argsFor(a, "{{\"action\":\"write_chunk\",\"path\":\"{s}/other.txt\",\"dataBase64\":\"{s}\",\"expectedChunkSha256\":\"{s}\"}}", .{ dir, data, "0000" }));
    try std.testing.expect(refused.is_error);
    try std.testing.expect(std.mem.indexOf(u8, refused.text, "Chunk SHA-256 mismatch") != null);
    try std.testing.expect(api.statPathOrNull(ctx, try std.fs.path.join(a, &.{ dir, "other.txt" })) == null);
}

test "a file is copied, and a directory only with recursive" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try workDir(a, &tmp);
    try writeFile(a, dir, "one.txt", "one");
    try makeDir(a, dir, "tree");
    try writeFile(a, dir, "tree/inner.txt", "inner");

    const ctx: api.Context = .{ .a = a, .io = std.testing.io };
    const copy = toolNamed("transfer_file");

    const copied = copy.call(ctx, try argsFor(a, "{{\"action\":\"copy\",\"path\":\"{s}/one.txt\",\"destination\":\"{s}/two.txt\"}}", .{ dir, dir }));
    try std.testing.expect(!copied.is_error);
    const payload = copied.structured.?;
    try std.testing.expectEqualStrings("file", json.getString(payload, "type").?);
    try std.testing.expectEqual(@as(i64, 3), json.getInt(payload, "size").?);
    const bytes = try api.readWholeFile(ctx, try std.fs.path.join(a, &.{ dir, "two.txt" }), 100);
    try std.testing.expectEqualStrings("one", bytes);

    // A directory is not copied unless the caller says so.
    const refused = copy.call(ctx, try argsFor(a, "{{\"action\":\"copy\",\"path\":\"{s}/tree\",\"destination\":\"{s}/tree2\"}}", .{ dir, dir }));
    try std.testing.expect(refused.is_error);
    try std.testing.expect(std.mem.indexOf(u8, refused.text, "recursive") != null);

    // With it, the whole tree comes along.
    const tree = copy.call(ctx, try argsFor(a, "{{\"action\":\"copy\",\"path\":\"{s}/tree\",\"destination\":\"{s}/tree2\",\"recursive\":true}}", .{ dir, dir }));
    try std.testing.expect(!tree.is_error);
    try std.testing.expectEqualStrings("directory", json.getString(tree.structured.?, "type").?);
    const inner = try api.readWholeFile(ctx, try std.fs.path.join(a, &.{ dir, "tree2", "inner.txt" }), 100);
    try std.testing.expectEqualStrings("inner", inner);
}

test "a file is moved" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try workDir(a, &tmp);
    try writeFile(a, dir, "one.txt", "one");

    const ctx: api.Context = .{ .a = a, .io = std.testing.io };
    const moved = toolNamed("transfer_file").call(ctx, try argsFor(a, "{{\"action\":\"move\",\"path\":\"{s}/one.txt\",\"destination\":\"{s}/moved.txt\"}}", .{ dir, dir }));
    try std.testing.expect(!moved.is_error);
    try std.testing.expectEqualStrings("file", json.getString(moved.structured.?, "type").?);
    try std.testing.expect(api.statPathOrNull(ctx, try std.fs.path.join(a, &.{ dir, "one.txt" })) == null);
    const bytes = try api.readWholeFile(ctx, try std.fs.path.join(a, &.{ dir, "moved.txt" }), 100);
    try std.testing.expectEqualStrings("one", bytes);
}

test "a path cannot be put where it already is" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try workDir(a, &tmp);
    try writeFile(a, dir, "one.txt", "one");

    const ctx: api.Context = .{ .a = a, .io = std.testing.io };
    const tool = toolNamed("transfer_file");
    const file = try std.fs.path.join(a, &.{ dir, "one.txt" });

    // A move onto itself, with the permission to replace what is there: the
    // file has to survive a call that would otherwise take it away.
    const moved = tool.call(ctx, try argsFor(a, "{{\"action\":\"move\",\"path\":\"{s}\",\"destination\":\"{s}\",\"overwrite\":true}}", .{ file, file }));
    try std.testing.expect(moved.is_error);
    try std.testing.expect(std.mem.indexOf(u8, moved.text, "same path") != null);
    try std.testing.expectEqualStrings("one", try api.readWholeFile(ctx, file, 100));

    // And a copy onto itself is refused as well.
    const copied = tool.call(ctx, try argsFor(a, "{{\"action\":\"copy\",\"path\":\"{s}\",\"destination\":\"{s}\",\"overwrite\":true}}", .{ file, file }));
    try std.testing.expect(copied.is_error);
    try std.testing.expectEqualStrings("one", try api.readWholeFile(ctx, file, 100));
}

test "a move over what is there replaces it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try workDir(a, &tmp);
    try writeFile(a, dir, "from.txt", "new");
    try writeFile(a, dir, "to.txt", "old");

    const ctx: api.Context = .{ .a = a, .io = std.testing.io };
    const from = try std.fs.path.join(a, &.{ dir, "from.txt" });
    const to = try std.fs.path.join(a, &.{ dir, "to.txt" });

    // Without the permission, what is there is left alone.
    const refused = toolNamed("transfer_file").call(ctx, try argsFor(a, "{{\"action\":\"move\",\"path\":\"{s}\",\"destination\":\"{s}\"}}", .{ from, to }));
    try std.testing.expect(refused.is_error);
    try std.testing.expectEqualStrings("old", try api.readWholeFile(ctx, to, 100));
    try std.testing.expectEqualStrings("new", try api.readWholeFile(ctx, from, 100));

    // With it, the destination is the source's and the source is gone.
    const moved = toolNamed("transfer_file").call(ctx, try argsFor(a, "{{\"action\":\"move\",\"path\":\"{s}\",\"destination\":\"{s}\",\"overwrite\":true}}", .{ from, to }));
    try std.testing.expect(!moved.is_error);
    try std.testing.expectEqualStrings("new", try api.readWholeFile(ctx, to, 100));
    try std.testing.expect(api.statPathOrNull(ctx, from) == null);
}

test "a move that cannot be made leaves what is there alone" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try workDir(a, &tmp);
    try makeDir(a, dir, "from");
    try makeDir(a, dir, "to");
    try writeFile(a, dir, "from/note.txt", "new");
    try writeFile(a, dir, "to/there.txt", "old");

    const ctx: api.Context = .{ .a = a, .io = std.testing.io };
    const from_dir = try std.fs.path.join(a, &.{ dir, "from" });
    const from = try std.fs.path.join(a, &.{ dir, "from", "note.txt" });
    const to = try std.fs.path.join(a, &.{ dir, "to", "there.txt" });

    // The directory the source sits in may not be written to, so the rename
    // fails for a reason that has nothing to do with what is at the
    // destination. That destination could still be replaced, and the caller
    // said it could be: it must not be taken away for a move that never
    // happened.
    const read_only: Io.Dir.Permissions = @fromBackingInt(@intCast(0o555));
    const writable: Io.Dir.Permissions = @fromBackingInt(@intCast(0o755));
    try Io.Dir.cwd().setFilePermissions(std.testing.io, from_dir, read_only, .{});
    defer Io.Dir.cwd().setFilePermissions(std.testing.io, from_dir, writable, .{}) catch {};

    const refused = toolNamed("transfer_file").call(ctx, try argsFor(a, "{{\"action\":\"move\",\"path\":\"{s}\",\"destination\":\"{s}\",\"overwrite\":true}}", .{ from, to }));
    try std.testing.expect(refused.is_error);
    // Both are still there, and both still say what they said.
    try std.testing.expectEqualStrings("old", try api.readWholeFile(ctx, to, 100));
    try std.testing.expectEqualStrings("new", try api.readWholeFile(ctx, from, 100));
}

test "a file is deleted, and a directory is not without recursive" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try workDir(a, &tmp);
    try writeFile(a, dir, "one.txt", "one");
    try makeDir(a, dir, "sub");

    const ctx: api.Context = .{ .a = a, .io = std.testing.io };
    const remove = toolNamed("transfer_file");

    const refused = remove.call(ctx, try argsFor(a, "{{\"action\":\"delete\",\"path\":\"{s}/sub\"}}", .{dir}));
    try std.testing.expect(refused.is_error);
    try std.testing.expect(std.mem.indexOf(u8, refused.text, "recursive") != null);

    const deleted = remove.call(ctx, try argsFor(a, "{{\"action\":\"delete\",\"path\":\"{s}/one.txt\"}}", .{dir}));
    try std.testing.expect(!deleted.is_error);
    try std.testing.expectEqualStrings("file", json.getString(deleted.structured.?, "deletedType").?);
    try std.testing.expect(api.statPathOrNull(ctx, try std.fs.path.join(a, &.{ dir, "one.txt" })) == null);
}

test "the schema is read, and it refuses what it does not name" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try std.testing.expectEqual(@as(usize, 1), tools.len);
    try std.testing.expectEqualStrings("Stat, chunks, copy/move/delete, or URL transfer.", toolNamed("transfer_file").description);
    try std.testing.expectEqual(api.Tier.write, toolNamed("transfer_file").tier);
    const schema = try json.parse(a, toolNamed("transfer_file").schema);
    // A call the schema promises is taken.
    try std.testing.expect(api.validateArgs(schema, try json.parse(a, "{\"action\":\"stat\",\"path\":\"x\"}")));
    // One that names a field the schema does not is refused.
    try std.testing.expect(!api.validateArgs(schema, try json.parse(a, "{\"action\":\"stat\",\"path\":\"x\",\"other\":1}")));
    // A path has to be named, and an action has to be one of the eight.
    try std.testing.expect(!api.validateArgs(schema, try json.parse(a, "{\"action\":\"stat\"}")));
    try std.testing.expect(!api.validateArgs(schema, try json.parse(a, "{\"action\":\"fly\",\"path\":\"x\"}")));
}
