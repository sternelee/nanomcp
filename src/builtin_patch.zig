//! Applying a patch: the tool that writes several files at once, or none of
//! them.
//!
//! A patch is read whole, every operation is worked out against the files as
//! the patch leaves them, and only when all of them have worked out is
//! anything written to the disk. A patch that fails while it is being worked
//! out leaves the machine as it was, because half a patch is worse than none
//! of it. Once it starts writing, the files are written one after another:
//! a disk that fills up or a file that cannot be written then leaves the
//! ones before it changed.
const std = @import("std");
const Io = std.Io;
const json = @import("json_util.zig");
const api = @import("builtin_api.zig");
const patch_parse = @import("builtin_patch_parse.zig");

/// How big a file a patch may read.
const max_patch_bytes: usize = 8 * 1024 * 1024;

pub const tools: []const api.Tool = &.{
    .{
        .name = "apply_patch",
        .title = "Apply patch",
        .description = "Apply a multi-file '*** Begin Patch' or unified diff patch; nothing is written unless all of it works out.",
        .tier = .write,
        .schema =
        \\{"type":"object","properties":{"patch":{"type":"string","minLength":1},
        \\ "cwd":{"type":"string"},"dryRun":{"type":"boolean"}},
        \\ "required":["patch"],"additionalProperties":false}
        ,
        .call = applyPatch,
    },
};

/// One path a patch has given a content to, or taken away.
const Staged = struct {
    /// Where the file is on the disk.
    path: []const u8,
    /// The content the file has, or null when the patch removed it.
    content: ?[]const u8,
};

fn applyPatch(ctx: api.Context, args: json.Value) api.Outcome {
    var message: []const u8 = "";
    return run(ctx, args, &message) catch |err| switch (err) {
        error.InvalidPatch => api.fail(ctx, "{s}", .{message}),
        error.OutOfMemory => api.fail(ctx, "The patch was too large to apply.", .{}),
    };
}

/// The work of applying a patch. Why a patch was refused is in the message.
fn run(ctx: api.Context, args: json.Value, message: *[]const u8) !api.Outcome {
    const a = ctx.a;
    const text = json.getString(args, "patch") orelse return refuse(message, "A patch is needed.");
    const dry_run = json.getBool(args, "dryRun") orelse false;
    const parsed = try patch_parse.parse(a, text, message);

    // The directory the paths of the patch are relative to, when the caller
    // names one.
    var base: ?[]const u8 = null;
    if (json.getString(args, "cwd")) |dir| base = try target(ctx, dir, null, true, message);

    var staged: std.ArrayList(Staged) = .empty;
    var files: json.J = .array(a);
    var added: usize = 0;
    var updated: usize = 0;
    var moved: usize = 0;
    var deleted: usize = 0;

    for (parsed.ops) |op| {
        // A file that is added need not be there yet; the others must be,
        // unless the patch put them there itself.
        var path = try target(ctx, op.path, base, false, message);
        if (op.kind != .add and stagedFind(staged.items, path) == null) {
            path = try target(ctx, op.path, base, true, message);
        }
        switch (op.kind) {
            .add => {
                try staged.append(a, .{ .path = path, .content = try joinContent(a, op.content, true) });
                files.add(fileJson(a, "add", path, null, 0, op.content.len, 0));
                added += 1;
            },
            .delete => {
                if (try currentContent(ctx, staged.items, path, message) == null) {
                    return refuse(message, try std.fmt.allocPrint(a, "File \"{s}\" was already deleted by an earlier patch operation.", .{path}));
                }
                try staged.append(a, .{ .path = path, .content = null });
                files.add(fileJson(a, "delete", path, null, 0, 0, 0));
                deleted += 1;
            },
            .update => {
                const content = try currentContent(ctx, staged.items, path, message);
                if (content == null) {
                    return refuse(message, try std.fmt.allocPrint(a, "File \"{s}\" was already deleted by an earlier patch operation.", .{path}));
                }
                const applied = try applyHunks(a, path, content.?, op.hunks, message);
                if (op.move_to) |move_to| {
                    // A move writes the file somewhere else and takes it away
                    // from where it was. A move to where the file already is
                    // would write it and then take it away again, and the
                    // file would be gone.
                    const move_path = try target(ctx, move_to, base, false, message);
                    if (std.mem.eql(u8, move_path, path)) {
                        return refuse(message, try std.fmt.allocPrint(a, "Move to target is the same path as \"{s}\".", .{path}));
                    }
                    try staged.append(a, .{ .path = move_path, .content = applied.content });
                    try staged.append(a, .{ .path = path, .content = null });
                    files.add(fileJson(a, "move", path, move_path, op.hunks.len, applied.added, applied.removed));
                    moved += 1;
                } else {
                    try staged.append(a, .{ .path = path, .content = applied.content });
                    files.add(fileJson(a, "update", path, null, op.hunks.len, applied.added, applied.removed));
                    updated += 1;
                }
            },
        }
    }

    // Nothing is written until every operation has worked out.
    if (!dry_run) {
        for (staged.items) |one| {
            if (one.content) |content| {
                api.writeWholeFile(ctx, one.path, content, .overwrite) catch |err| {
                    return failed(a, message, err);
                };
            } else {
                Io.Dir.cwd().deleteFile(ctx.io, one.path) catch |err| switch (err) {
                    error.FileNotFound => {},
                    else => return failed(a, message, err),
                };
            }
        }
    }

    var summary: json.J = .object(a);
    summary.put("added", .int(a, @intCast(added)));
    summary.put("updated", .int(a, @intCast(updated)));
    summary.put("moved", .int(a, @intCast(moved)));
    summary.put("deleted", .int(a, @intCast(deleted)));
    var payload: json.J = .object(a);
    payload.put("ok", .boolean(a, true));
    payload.put("dryRun", .boolean(a, dry_run));
    payload.put("format", .str(a, if (parsed.format == .codex) "codex" else "unified"));
    payload.put("summary", summary);
    payload.put("files", files);
    return api.okJson(ctx, payload.v);
}

/// The path an operation names, as an absolute one: the base directory the
/// caller named, when there is one and the path is not absolute already.
fn target(ctx: api.Context, path: []const u8, base: ?[]const u8, must_exist: bool, message: *[]const u8) ![]const u8 {
    var joined = path;
    if (base) |dir| {
        if (!std.fs.path.isAbsolute(path)) joined = try std.fs.path.join(ctx.a, &.{ dir, path });
    }
    return api.resolvePath(ctx, joined, must_exist) catch |err| {
        return failed(ctx.a, message, err);
    };
}

/// The reason an operation failed, in words a model can act on.
fn failed(a: std.mem.Allocator, message: *[]const u8, err: anyerror) error{InvalidPatch} {
    message.* = api.describeError(a, err);
    return error.InvalidPatch;
}

/// Refuses a patch, with the reason it was refused.
fn refuse(message: *[]const u8, text: []const u8) error{InvalidPatch} {
    message.* = text;
    return error.InvalidPatch;
}

/// What the patch did to a path, if it did anything.
fn stagedFind(staged: []const Staged, path: []const u8) ?Staged {
    var found: ?Staged = null;
    for (staged) |one| {
        if (std.mem.eql(u8, one.path, path)) found = one;
    }
    return found;
}

/// The content a file has now: what the patch has already given it, or what
/// is on the disk. Null when an earlier operation took the file away.
fn currentContent(ctx: api.Context, staged: []const Staged, path: []const u8, message: *[]const u8) !?[]const u8 {
    if (stagedFind(staged, path)) |one| {
        if (one.content) |content| return content;
        return null;
    }
    return api.readWholeFile(ctx, path, max_patch_bytes) catch |err| {
        return failed(ctx.a, message, err);
    };
}

/// One file of the answer.
fn fileJson(a: std.mem.Allocator, action: []const u8, path: []const u8, move_to: ?[]const u8, hunks: usize, added: usize, removed: usize) json.J {
    var file: json.J = .object(a);
    file.put("action", .str(a, action));
    file.put("path", .str(a, path));
    if (move_to) |to| file.put("moveTo", .str(a, to));
    file.put("hunksApplied", .int(a, @intCast(hunks)));
    file.put("linesAdded", .int(a, @intCast(added)));
    file.put("linesRemoved", .int(a, @intCast(removed)));
    return file;
}

/// Applies the hunks of a patch to the content of a file, and says how many
/// lines they added and took away.
fn applyHunks(a: std.mem.Allocator, path: []const u8, content: []const u8, hunks: []const patch_parse.Hunk, message: *[]const u8) !struct { content: []const u8, added: usize, removed: usize } {
    const split = try splitContent(a, content);
    var lines = split.lines;
    var added: usize = 0;
    var removed: usize = 0;
    // Where the next hunk starts looking: just past what the last one put
    // in, so two hunks that expect the same lines land where the patch meant
    // them to rather than both at the first place they fit.
    var cursor: usize = 0;
    for (hunks, 0..) |hunk, index| {
        const old = try oldLines(a, hunk);
        const at = locate(lines, hunk, old, cursor) orelse {
            const want = if (old.len > 0) old[0] else "";
            return refuse(message, try std.fmt.allocPrint(a, "Failed to match hunk #{d} in \"{s}\". Expected context starting with: {s}", .{ index + 1, path, want }));
        };
        var out: std.ArrayList([]const u8) = .empty;
        try out.appendSlice(a, lines[0..at]);
        var kept: usize = 0;
        for (hunk.lines) |one| {
            if (one.kind != .remove) {
                try out.append(a, one.text);
                kept += 1;
            }
            if (one.kind == .add) added += 1;
            if (one.kind == .remove) removed += 1;
        }
        try out.appendSlice(a, lines[at + old.len ..]);
        lines = try out.toOwnedSlice(a);
        cursor = at + kept;
    }
    return .{ .content = try joinContent(a, lines, split.ends), .added = added, .removed = removed };
}

/// The lines of a file a hunk expects to find: the ones it leaves as they
/// are and the ones it takes away.
fn oldLines(a: std.mem.Allocator, hunk: patch_parse.Hunk) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (hunk.lines) |one| {
        if (one.kind != .add) try out.append(a, one.text);
    }
    return out.toOwnedSlice(a);
}

/// Where a hunk goes in a file: the line it starts at.
///
/// The line number in a header is a hint rather than an order, because a
/// patch is often written against a file that has moved on since. The place
/// is looked for from the hint forward and then from the start of the file,
/// exactly first and near enough second, which is what a person applying the
/// same patch by hand would do.
fn locate(lines: []const []const u8, hunk: patch_parse.Hunk, old: []const []const u8, cursor: usize) ?usize {
    var from = cursor;
    if (hunk.old_start) |start| {
        const takes_nothing = if (hunk.old_len) |len| len == 0 else false;
        if (takes_nothing) {
            // A hunk that takes nothing away names the line it goes after,
            // so what it adds lands past that line rather than before it.
            from = @min(start, lines.len);
        } else if (start > 0) {
            from = start - 1;
        }
    } else if (hunk.anchor.len > 0) {
        // A header that names a place in the file rather than a line number
        // is looked for from where the last hunk left off, so a text that
        // appears more than once finds the one the patch meant.
        if (findSequence(lines, &.{hunk.anchor}, cursor, true, false)) |index| from = index;
    }
    return findSequence(lines, old, from, false, hunk.end_of_file) orelse
        findSequence(lines, old, from, true, hunk.end_of_file);
}

/// Where a run of lines sits in a file: from `from` forward, and then from
/// the start, so that a hint that is past the place still finds it. A run
/// that expects nothing goes where the hint says, or at the very end when
/// the caller says it belongs there.
fn findSequence(lines: []const []const u8, needle: []const []const u8, from: usize, fuzzy: bool, prefer_end: bool) ?usize {
    if (needle.len == 0) return if (prefer_end) lines.len else @min(from, lines.len);
    if (needle.len > lines.len) return null;
    const last = lines.len - needle.len;
    // A hunk that says it belongs at the end of the file is tried there
    // first: the same lines often appear earlier as well.
    if (prefer_end and matchesAt(lines, last, needle, fuzzy)) return last;
    const start = @min(from, last);
    var at = start;
    while (at <= last) : (at += 1) {
        if (matchesAt(lines, at, needle, fuzzy)) return at;
    }
    at = 0;
    while (at < start) : (at += 1) {
        if (matchesAt(lines, at, needle, fuzzy)) return at;
    }
    return null;
}

/// Whether the lines of a file at a place are the ones that were expected.
fn matchesAt(lines: []const []const u8, at: usize, needle: []const []const u8, fuzzy: bool) bool {
    for (needle, 0..) |want, index| {
        if (at + index >= lines.len) return false;
        const have = lines[at + index];
        const left = if (fuzzy) std.mem.trimEnd(u8, have, " \t\r") else have;
        const right = if (fuzzy) std.mem.trimEnd(u8, want, " \t\r") else want;
        if (!std.mem.eql(u8, left, right)) return false;
    }
    return true;
}

/// The lines of a file's content, and whether it ends with a newline.
fn splitContent(a: std.mem.Allocator, content: []const u8) !struct { lines: [][]const u8, ends: bool } {
    if (content.len == 0) return .{ .lines = &.{}, .ends = false };
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, content, '\n');
    var last: []const u8 = "";
    while (it.next()) |line| {
        try out.append(a, line);
        last = line;
    }
    const ends = last.len == 0;
    if (ends) _ = out.pop();
    return .{ .lines = try out.toOwnedSlice(a), .ends = ends };
}

/// The lines of a file, put back together.
fn joinContent(a: std.mem.Allocator, lines: []const []const u8, ends: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (lines, 0..) |line, index| {
        if (index > 0) try out.append(a, '\n');
        try out.appendSlice(a, line);
    }
    if (ends and lines.len > 0) try out.append(a, '\n');
    return out.toOwnedSlice(a);
}

/// The workspace a test writes in.
const Sandbox = struct {
    arena: *std.heap.ArenaAllocator,
    ctx: api.Context,
    dir: []const u8,
    note: []const u8,
    tmp: std.testing.TmpDir,

    fn init() !Sandbox {
        // The arena stays where it is: the allocator points at it.
        const arena = try std.testing.allocator.create(std.heap.ArenaAllocator);
        errdefer std.testing.allocator.destroy(arena);
        arena.* = .init(std.testing.allocator);
        const a = arena.allocator();
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
        try Io.Dir.cwd().createDirPath(std.testing.io, dir);
        const ctx: api.Context = .{ .a = a, .io = std.testing.io };
        const note = try std.fs.path.join(a, &.{ dir, "note.txt" });
        try api.writeWholeFile(ctx, note, "one\ntwo\nthree\n", .overwrite);
        return .{ .arena = arena, .ctx = ctx, .dir = dir, .note = note, .tmp = tmp };
    }

    fn deinit(self: *Sandbox) void {
        self.tmp.cleanup();
        self.arena.deinit();
        std.testing.allocator.destroy(self.arena);
    }

    /// The path of a file in the workspace.
    fn path(self: Sandbox, name: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena.allocator(), &.{ self.dir, name });
    }
};

/// Calls the tool the way a caller would.
fn call(ctx: api.Context, patch_text: []const u8, cwd: []const u8, dry_run: bool) !api.Outcome {
    var args: json.J = .object(ctx.a);
    args.put("patch", .str(ctx.a, patch_text));
    args.put("cwd", .str(ctx.a, cwd));
    if (dry_run) args.put("dryRun", .boolean(ctx.a, true));
    return tools[0].call(ctx, args.v);
}

/// The text of a file, for a test to look at.
fn readText(ctx: api.Context, path: []const u8) ![]const u8 {
    return api.readWholeFile(ctx, path, max_patch_bytes);
}

test "a Codex patch adds a file and changes another" {
    var box = try Sandbox.init();
    defer box.deinit();

    const outcome = try call(box.ctx, "*** Begin Patch\n*** Add File: added.txt\n+first\n+second\n*** Update File: note.txt\n@@\n one\n-two\n+second\n three\n*** End Patch", box.dir, false);
    try std.testing.expect(!outcome.is_error);
    try std.testing.expectEqualStrings("first\nsecond\n", try readText(box.ctx, try box.path("added.txt")));
    try std.testing.expectEqualStrings("one\nsecond\nthree\n", try readText(box.ctx, box.note));
    const summary = json.get(outcome.structured.?, "summary").?;
    try std.testing.expectEqual(@as(i64, 1), json.getInt(summary, "added").?);
}

test "a unified diff changes a file" {
    var box = try Sandbox.init();
    defer box.deinit();

    const outcome = try call(box.ctx, "--- a/note.txt\n+++ b/note.txt\n@@ -1,3 +1,3 @@\n one\n-two\n+second\n three", box.dir, false);
    try std.testing.expect(!outcome.is_error);
    try std.testing.expectEqualStrings("one\nsecond\nthree\n", try readText(box.ctx, box.note));
    try std.testing.expectEqualStrings("unified", json.getString(outcome.structured.?, "format").?);
}

test "a move puts a file somewhere else" {
    var box = try Sandbox.init();
    defer box.deinit();

    const outcome = try call(box.ctx, "*** Begin Patch\n*** Update File: note.txt\n*** Move to: moved.txt\n@@\n one\n-two\n+second\n three\n*** End Patch", box.dir, false);
    try std.testing.expect(!outcome.is_error);
    try std.testing.expectEqualStrings("one\nsecond\nthree\n", try readText(box.ctx, try box.path("moved.txt")));
    try std.testing.expectError(error.FileNotFound, readText(box.ctx, box.note));
    const files = json.getArray(outcome.structured.?, "files").?;
    try std.testing.expectEqualStrings("move", json.getString(files.items[0], "action").?);
}

test "a dry run leaves the machine alone" {
    var box = try Sandbox.init();
    defer box.deinit();

    const outcome = try call(box.ctx, "*** Begin Patch\n*** Add File: added.txt\n+first\n*** Update File: note.txt\n@@\n-two\n+second\n*** End Patch", box.dir, true);
    try std.testing.expect(!outcome.is_error);
    try std.testing.expect(json.getBool(outcome.structured.?, "dryRun").?);
    try std.testing.expectError(error.FileNotFound, readText(box.ctx, try box.path("added.txt")));
    try std.testing.expectEqualStrings("one\ntwo\nthree\n", try readText(box.ctx, box.note));
}

test "a patch that fails writes nothing" {
    var box = try Sandbox.init();
    defer box.deinit();

    const outcome = try call(box.ctx, "*** Begin Patch\n*** Add File: added.txt\n+first\n*** Update File: note.txt\n@@\n nothing like this\n*** End Patch", box.dir, false);
    try std.testing.expect(outcome.is_error);
    try std.testing.expectError(error.FileNotFound, readText(box.ctx, try box.path("added.txt")));
    try std.testing.expectEqualStrings("one\ntwo\nthree\n", try readText(box.ctx, box.note));
}

test "a hunk that does not match says what it expected" {
    var box = try Sandbox.init();
    defer box.deinit();

    const outcome = try call(box.ctx, "*** Begin Patch\n*** Update File: note.txt\n@@\n-nothing\n+something\n*** End Patch", box.dir, false);
    try std.testing.expect(outcome.is_error);
    try std.testing.expect(std.mem.indexOf(u8, outcome.text, "Failed to match hunk #1 in \"") != null);
    try std.testing.expect(std.mem.indexOf(u8, outcome.text, "Expected context starting with: nothing") != null);
}

test "a hunk that only adds lines goes where its header says" {
    var box = try Sandbox.init();
    defer box.deinit();

    // A hunk with nothing but added lines has nothing to match, so the line
    // number in its header is where it goes. A number past the end of the
    // file must put the lines at the end rather than take the file apart.
    const outcome = try call(box.ctx, "*** Begin Patch\n*** Update File: note.txt\n@@ -99,0 +100,1 @@\n+last\n*** End Patch", box.dir, false);
    try std.testing.expect(!outcome.is_error);
    try std.testing.expectEqualStrings("one\ntwo\nthree\nlast\n", try readText(box.ctx, box.note));
}

test "a second hunk starts looking where the first one left off" {
    var box = try Sandbox.init();
    defer box.deinit();
    const twice = try box.path("twice.txt");
    try api.writeWholeFile(box.ctx, twice, "a\nb\na\nb\n", .overwrite);

    // Both hunks expect the same line, and the second one is meant for the
    // copy that is left after the first: a search that always started at the
    // top of the file would put both in the same place.
    const outcome = try call(box.ctx, "*** Begin Patch\n*** Update File: twice.txt\n@@\n a\n+X\n@@\n a\n+Y\n*** End Patch", box.dir, false);
    try std.testing.expect(!outcome.is_error);
    try std.testing.expectEqualStrings("a\nX\nb\na\nY\nb\n", try readText(box.ctx, twice));
}

test "a line of a hunk that starts with --- does not end the file's hunks" {
    var box = try Sandbox.init();
    defer box.deinit();
    const dashes = try box.path("dashes.txt");
    try api.writeWholeFile(box.ctx, dashes, "keep\n-- old\n", .overwrite);

    // A line that a hunk takes away starts with "--- " as well, and the one
    // it puts in its place starts with "+++ ": what tells them from the
    // header of a file is the number of lines the hunk's own header promised.
    const outcome = try call(box.ctx, "--- a/dashes.txt\n+++ b/dashes.txt\n@@ -1,2 +1,2 @@\n keep\n--- old\n+++ new", box.dir, false);
    try std.testing.expect(!outcome.is_error);
    try std.testing.expectEqualStrings("keep\n++ new\n", try readText(box.ctx, dashes));
}

test "a unified diff of two files changes both" {
    var box = try Sandbox.init();
    defer box.deinit();
    const other = try box.path("other.txt");
    try api.writeWholeFile(box.ctx, other, "x\n", .overwrite);

    // The body of a hunk is read to exactly the lines its header promises,
    // so the next file of the diff is a file of its own rather than more
    // lines of the first one.
    const outcome = try call(box.ctx, "--- a/note.txt\n+++ b/note.txt\n@@ -1,3 +1,3 @@\n one\n-two\n+second\n three\n" ++
        "--- a/other.txt\n+++ b/other.txt\n@@ -1,1 +1,1 @@\n-x\n+y", box.dir, false);
    try std.testing.expect(!outcome.is_error);
    try std.testing.expectEqualStrings("one\nsecond\nthree\n", try readText(box.ctx, box.note));
    try std.testing.expectEqualStrings("y\n", try readText(box.ctx, other));
    const files = json.getArray(outcome.structured.?, "files").?;
    try std.testing.expectEqual(@as(usize, 2), files.items.len);
}

test "a hunk that only adds lines goes after the line its header names" {
    var box = try Sandbox.init();
    defer box.deinit();

    // A hunk that takes nothing away names the line it goes after, so what
    // it adds lands past that line rather than before it.
    const at_end = try call(box.ctx, "--- a/note.txt\n+++ b/note.txt\n@@ -3,0 +4,1 @@\n+four", box.dir, false);
    try std.testing.expect(!at_end.is_error);
    try std.testing.expectEqualStrings("one\ntwo\nthree\nfour\n", try readText(box.ctx, box.note));

    const middle = try box.path("middle.txt");
    try api.writeWholeFile(box.ctx, middle, "a\nb\nc\n", .overwrite);
    const in_middle = try call(box.ctx, "--- a/middle.txt\n+++ b/middle.txt\n@@ -1,0 +2,1 @@\n+new", box.dir, false);
    try std.testing.expect(!in_middle.is_error);
    try std.testing.expectEqualStrings("a\nnew\nb\nc\n", try readText(box.ctx, middle));
}

test "a move to where the file already is leaves the file alone" {
    var box = try Sandbox.init();
    defer box.deinit();

    // Writing the file and then taking it away would leave nothing behind,
    // so a move to its own path is refused instead.
    const outcome = try call(box.ctx, "*** Begin Patch\n*** Update File: note.txt\n*** Move to: note.txt\n@@\n one\n-two\n+second\n three\n*** End Patch", box.dir, false);
    try std.testing.expect(outcome.is_error);
    try std.testing.expectEqualStrings("one\ntwo\nthree\n", try readText(box.ctx, box.note));
}

test "a hunk header with a line number too large to hold is refused" {
    var box = try Sandbox.init();
    defer box.deinit();

    // The number comes from the caller, and one that does not fit is not the
    // line of any file: it is refused rather than read.
    const outcome = try call(box.ctx, "--- a/note.txt\n+++ b/note.txt\n@@ -99999999999999999999,1 +1,1 @@\n-one\n+uno", box.dir, false);
    try std.testing.expect(outcome.is_error);
    try std.testing.expectEqualStrings("one\ntwo\nthree\n", try readText(box.ctx, box.note));
}

test "the tool's schema says what it takes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try std.testing.expectEqualStrings("apply_patch", tools[0].name);
    try std.testing.expectEqual(api.Tier.write, tools[0].tier);
    const schema = try json.parse(a, tools[0].schema);
    try std.testing.expect(api.validateArgs(schema, try json.parse(a, "{\"patch\":\"x\"}")));
    try std.testing.expect(api.validateArgs(schema, try json.parse(a, "{\"patch\":\"x\",\"cwd\":\"/tmp\",\"dryRun\":true}")));
    // A field the schema does not name is refused, and so is a call with no
    // patch at all.
    try std.testing.expect(!api.validateArgs(schema, try json.parse(a, "{\"patch\":\"x\",\"other\":1}")));
    try std.testing.expect(!api.validateArgs(schema, try json.parse(a, "{}")));
}
