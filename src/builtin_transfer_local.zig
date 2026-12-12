//! The actions of the transfer tool that work on this machine's own
//! files: what a path holds, the chunks of a file, the copying and moving of
//! one file to another, and the taking away of a file.
//!
//! They live apart from the tool itself so that the tool's own file holds
//! only the tool: what it is called, what it promises, and what its actions
//! are.
const std = @import("std");
const Io = std.Io;
const json = @import("json_util.zig");
const api = @import("builtin_api.zig");

/// The most bytes one read may return, however many were asked for.
const max_chunk_bytes: i64 = 1048576;
/// The bytes a read returns when the caller named no length.
const default_chunk_bytes: i64 = 262144;
/// The largest file whose SHA-256 a stat will compute.
const max_hash_bytes: u64 = 52428800;

/// What a path holds.
pub fn statPath(ctx: api.Context, args: json.Value) api.Outcome {
    const named = json.getString(args, "path") orelse "";
    const path = api.resolvePath(ctx, named, false) catch |err| {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
    };
    // A path that is not there is not a failure: the answer says so, so a
    // caller can ask about a file it is about to make.
    if (api.statPathOrNull(ctx, path) == null) return statMissing(ctx, path);
    const real = api.resolvePath(ctx, named, true) catch |err| {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
    };
    const stat = api.statPathOrNull(ctx, real) orelse return statMissing(ctx, path);

    var payload: json.J = .object(ctx.a);
    payload.put("ok", .boolean(ctx.a, true));
    payload.put("action", .str(ctx.a, "stat"));
    payload.put("path", .str(ctx.a, real));
    payload.put("exists", .boolean(ctx.a, true));
    payload.put("type", .str(ctx.a, typeName(stat.kind)));
    payload.put("size", .int(ctx.a, @intCast(stat.size)));
    payload.put("mtimeMs", .int(ctx.a, api.millis(stat.mtime)));
    payload.put("mtimeIso", .str(ctx.a, api.isoTime(ctx.a, stat.mtime)));
    // The hash of a large file costs more than it is worth, and a directory
    // has no hash of its own.
    if (stat.kind == .file and stat.size <= max_hash_bytes) {
        const bytes = api.readWholeFile(ctx, real, @intCast(max_hash_bytes + 1)) catch |err| {
            return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
        };
        payload.put("sha256", .str(ctx.a, api.sha256Hex(ctx.a, bytes)));
    }
    return api.okPretty(ctx, payload.v);
}

/// The answer for a path that is not there.
fn statMissing(ctx: api.Context, path: []const u8) api.Outcome {
    var payload: json.J = .object(ctx.a);
    payload.put("ok", .boolean(ctx.a, true));
    payload.put("action", .str(ctx.a, "stat"));
    payload.put("path", .str(ctx.a, path));
    payload.put("exists", .boolean(ctx.a, false));
    return api.okPretty(ctx, payload.v);
}

/// What a path is called in a payload.
fn typeName(kind: Io.File.Kind) []const u8 {
    return switch (kind) {
        .directory => "directory",
        .file => "file",
        else => "other",
    };
}

/// A part of a file, by byte range.
pub fn readChunk(ctx: api.Context, args: json.Value) api.Outcome {
    const named = json.getString(args, "path") orelse "";
    const path = api.resolvePath(ctx, named, true) catch |err| {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
    };
    const stat = api.statPathOrNull(ctx, path) orelse {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, error.FileNotFound)});
    };
    if (stat.kind != .file) {
        return api.fail(ctx, "Target \"{s}\" is not a regular file.", .{path});
    }
    const size: i64 = @intCast(stat.size);
    const offset = @max(0, json.getInt(args, "offset") orelse 0);
    const length = std.math.clamp(json.getInt(args, "length") orelse default_chunk_bytes, 1, max_chunk_bytes);

    var payload: json.J = .object(ctx.a);
    payload.put("ok", .boolean(ctx.a, true));
    payload.put("action", .str(ctx.a, "read_chunk"));
    payload.put("path", .str(ctx.a, path));
    payload.put("offset", .int(ctx.a, offset));
    payload.put("totalSize", .int(ctx.a, size));
    // An offset past the end is the end of the file, and says so rather than
    // reading nothing without explanation.
    if (offset >= size) {
        payload.put("bytesRead", .int(ctx.a, 0));
        payload.put("nextOffset", .int(ctx.a, size));
        payload.put("eof", .boolean(ctx.a, true));
        payload.put("chunkSha256", .str(ctx.a, api.sha256Hex(ctx.a, "")));
        payload.put("dataBase64", .str(ctx.a, ""));
        return api.okPretty(ctx, payload.v);
    }
    const want: usize = @intCast(@min(size - offset, length));
    const bytes = api.readRange(ctx, path, @intCast(offset), want) catch |err| {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
    };
    const next = offset + @as(i64, @intCast(bytes.len));
    payload.put("bytesRead", .int(ctx.a, @intCast(bytes.len)));
    payload.put("nextOffset", .int(ctx.a, next));
    payload.put("eof", .boolean(ctx.a, next >= size));
    payload.put("chunkSha256", .str(ctx.a, api.sha256Hex(ctx.a, bytes)));
    payload.put("dataBase64", .str(ctx.a, api.base64Encode(ctx.a, bytes)));
    return api.okPretty(ctx, payload.v);
}

/// A part of a file, written at an offset.
pub fn writeChunk(ctx: api.Context, args: json.Value) api.Outcome {
    const encoded = json.getString(args, "dataBase64") orelse {
        return api.fail(ctx, "dataBase64 is required for write_chunk.", .{});
    };
    const named = json.getString(args, "path") orelse "";
    const path = api.resolvePath(ctx, named, false) catch |err| {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
    };
    const bytes = api.base64Decode(ctx.a, encoded) catch |err| {
        return api.fail(ctx, "dataBase64 is not valid base64 ({s}).", .{@errorName(err)});
    };
    const chunk_hash = api.sha256Hex(ctx.a, bytes);
    // The hash is checked before anything is written, so a chunk that is not
    // what was asked for never reaches the disk.
    if (json.getString(args, "expectedChunkSha256")) |expected| {
        if (!std.ascii.eqlIgnoreCase(expected, chunk_hash)) {
            return api.fail(ctx, "Chunk SHA-256 mismatch: expected {s}, got {s}.", .{ expected, chunk_hash });
        }
    }
    api.ensureParent(ctx, path) catch |err| {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
    };

    const exists = api.statPathOrNull(ctx, path) != null;
    const truncate = (json.getBool(args, "truncate") orelse false) or !exists;
    var file: Io.File = undefined;
    if (truncate) {
        file = Io.Dir.cwd().createFile(ctx.io, path, .{ .truncate = true }) catch |err| {
            return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
        };
    } else {
        file = Io.Dir.cwd().openFile(ctx.io, path, .{ .mode = .read_write }) catch |err| {
            return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
        };
    }
    defer file.close(ctx.io);

    const offset = @max(0, json.getInt(args, "offset") orelse 0);
    file.writePositionalAll(ctx.io, bytes, @intCast(offset)) catch |err| {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
    };

    const eof = json.getBool(args, "eof") orelse false;
    const expected_file = json.getString(args, "expectedFileSha256");
    var file_hash: ?[]const u8 = null;
    // The whole file is only hashed when the caller says the file is done or
    // asks for the hash of the whole thing.
    if (eof or expected_file != null) {
        const hash = api.sha256File(ctx, path) catch |err| {
            return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
        };
        file_hash = hash;
        if (expected_file) |expected| {
            if (!std.ascii.eqlIgnoreCase(expected, hash)) {
                return api.fail(ctx, "File SHA-256 mismatch: expected {s}, got {s}.", .{ expected, hash });
            }
        }
    }
    const after = api.statPathOrNull(ctx, path);

    var payload: json.J = .object(ctx.a);
    payload.put("ok", .boolean(ctx.a, true));
    payload.put("action", .str(ctx.a, "write_chunk"));
    payload.put("path", .str(ctx.a, path));
    payload.put("offset", .int(ctx.a, offset));
    payload.put("bytesWritten", .int(ctx.a, @intCast(bytes.len)));
    payload.put("nextOffset", .int(ctx.a, offset + @as(i64, @intCast(bytes.len))));
    payload.put("totalSize", .int(ctx.a, if (after) |s| @intCast(s.size) else 0));
    payload.put("chunkSha256", .str(ctx.a, chunk_hash));
    payload.put("eof", .boolean(ctx.a, eof));
    if (file_hash) |hash| payload.put("fileSha256", .str(ctx.a, hash));
    return api.okPretty(ctx, payload.v);
}

/// A file, or a directory, put somewhere else.
pub fn transfer(ctx: api.Context, args: json.Value, action: []const u8) api.Outcome {
    const named = json.getString(args, "path") orelse "";
    const destination_named = json.getString(args, "destination") orelse {
        return api.fail(ctx, "destination is required for {s}.", .{action});
    };
    const source = api.resolvePath(ctx, named, true) catch |err| {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
    };
    const destination = api.resolvePath(ctx, destination_named, false) catch |err| {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
    };
    const source_stat = api.statPathOrNull(ctx, source) orelse {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, error.FileNotFound)});
    };
    const is_directory = source_stat.kind == .directory;
    const recursive = json.getBool(args, "recursive") orelse false;
    // A directory is only copied when the caller says so: a copy that was not
    // asked for can be a great deal more than the caller meant.
    if (is_directory and std.mem.eql(u8, action, "copy") and !recursive) {
        return api.fail(ctx, "Source \"{s}\" is a directory. Set recursive: true to copy directories.", .{source});
    }
    // A path cannot be put where it already is: a move would take away the
    // only copy there is, and a copy would write over the very bytes it is
    // still reading. Both paths are resolved, so a link that points at the
    // source is caught here too.
    if (std.mem.eql(u8, source, destination)) {
        return api.fail(ctx, "Source and destination are the same path (\"{s}\").", .{source});
    }
    const overwrite = json.getBool(args, "overwrite") orelse false;
    const destination_exists = api.statPathOrNull(ctx, destination) != null;
    if (destination_exists and !overwrite) {
        return api.fail(ctx, "Destination \"{s}\" already exists. Set overwrite: true to replace it.", .{destination});
    }
    api.ensureParent(ctx, destination) catch |err| {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
    };

    if (std.mem.eql(u8, action, "copy")) {
        if (is_directory) {
            copyTree(ctx, source, destination) catch |err| {
                return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
            };
        } else {
            Io.Dir.copyFileAbsolute(source, destination, ctx.io, .{ .replace = true }) catch |err| {
                return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
            };
        }
    } else {
        movePath(ctx, source, destination, is_directory, overwrite and destination_exists) catch |err| {
            return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
        };
    }

    var payload: json.J = .object(ctx.a);
    payload.put("ok", .boolean(ctx.a, true));
    payload.put("action", .str(ctx.a, action));
    payload.put("source", .str(ctx.a, source));
    payload.put("destination", .str(ctx.a, destination));
    payload.put("type", .str(ctx.a, if (is_directory) "directory" else "file"));
    payload.put("size", .int(ctx.a, pathSize(ctx, destination)));
    return api.okPretty(ctx, payload.v);
}

/// Puts a path where it was asked to go, and takes it away from where it
/// was.
///
/// A rename replaces what is at the destination in one step, so it is tried
/// first and nothing is taken away before it: a move that failed would
/// otherwise leave the caller with neither the source nor what was there.
/// What is at the destination is only taken away when the file system
/// cannot replace it — a directory that is not empty, or a file where a
/// directory is wanted — and then only because the caller said it could be.
fn movePath(ctx: api.Context, source: []const u8, destination: []const u8, is_directory: bool, replace: bool) !void {
    if (Io.Dir.renameAbsolute(source, destination, ctx.io)) |_| {
        return;
    } else |err| switch (err) {
        error.CrossDevice => {},
        // Only a file system that cannot replace what is there is a reason
        // to take it away first. Every other failure — a directory that may
        // not be written to, a full disk, a source that has gone — would come
        // back just the same on the second try, and the caller would be left
        // with neither the source nor what was there.
        error.DirNotEmpty, error.IsDir, error.NotDir => {
            if (!replace) return err;
            try Io.Dir.cwd().deleteTree(ctx.io, destination);
            try Io.Dir.renameAbsolute(source, destination, ctx.io);
            return;
        },
        else => return err,
    }
    // Two file systems cannot be renamed across, so the bytes are copied and
    // the source taken away afterwards: it is only taken away once the copy
    // has landed, so a copy that fails leaves the source where it was.
    // A file replaces what is there in one step of its own; a directory is
    // copied entry by entry, so what was there is taken away first when the
    // caller said it could be.
    if (replace and is_directory) try Io.Dir.cwd().deleteTree(ctx.io, destination);
    if (is_directory) {
        try copyTree(ctx, source, destination);
    } else {
        try Io.Dir.copyFileAbsolute(source, destination, ctx.io, .{ .replace = true });
    }
    try Io.Dir.cwd().deleteTree(ctx.io, source);
}

/// A file, or a directory, taken away.
pub fn delete(ctx: api.Context, args: json.Value) api.Outcome {
    const named = json.getString(args, "path") orelse "";
    const path = api.resolvePath(ctx, named, true) catch |err| {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
    };
    const stat = api.statPathOrNull(ctx, path) orelse {
        return api.fail(ctx, "{s}", .{api.describeError(ctx.a, error.FileNotFound)});
    };
    const is_directory = stat.kind == .directory;
    if (is_directory and !(json.getBool(args, "recursive") orelse false)) {
        return api.fail(ctx, "Target \"{s}\" is a directory. Set recursive: true to delete it.", .{path});
    }
    if (is_directory) {
        Io.Dir.cwd().deleteTree(ctx.io, path) catch |err| {
            return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
        };
    } else {
        Io.Dir.cwd().deleteFile(ctx.io, path) catch |err| {
            return api.fail(ctx, "{s}", .{api.describeError(ctx.a, err)});
        };
    }

    var payload: json.J = .object(ctx.a);
    payload.put("ok", .boolean(ctx.a, true));
    payload.put("action", .str(ctx.a, "delete"));
    payload.put("path", .str(ctx.a, path));
    payload.put("deletedType", .str(ctx.a, if (is_directory) "directory" else "file"));
    return api.okPretty(ctx, payload.v);
}

/// Copies a directory and everything in it, because the file system has no
/// one call that does it.
fn copyTree(ctx: api.Context, source: []const u8, destination: []const u8) !void {
    try Io.Dir.cwd().createDirPath(ctx.io, destination);
    var dir = try Io.Dir.openDirAbsolute(ctx.io, source, .{ .iterate = true });
    defer dir.close(ctx.io);
    var it = dir.iterate();
    while (try it.next(ctx.io)) |entry| {
        // The name points into the reader's own buffer, which the next read
        // overwrites, so it is joined into a new path straight away.
        const from = try std.fs.path.join(ctx.a, &.{ source, entry.name });
        const to = try std.fs.path.join(ctx.a, &.{ destination, entry.name });
        // Only a real directory is walked into: a link is copied as what it
        // points at, so a link that points back cannot make this walk forever.
        if (entry.kind == .directory) {
            try copyTree(ctx, from, to);
        } else {
            try Io.Dir.copyFileAbsolute(from, to, ctx.io, .{ .replace = true });
        }
    }
}

/// The bytes a path holds: the size of a file, and the total of every file
/// under a directory.
fn pathSize(ctx: api.Context, path: []const u8) i64 {
    const stat = api.statPathOrNull(ctx, path) orelse return 0;
    if (stat.kind != .directory) return @intCast(stat.size);
    var total: i64 = 0;
    var dir = Io.Dir.openDirAbsolute(ctx.io, path, .{ .iterate = true }) catch return 0;
    defer dir.close(ctx.io);
    var it = dir.iterate();
    while (it.next(ctx.io) catch null) |entry| {
        const child = std.fs.path.join(ctx.a, &.{ path, entry.name }) catch continue;
        if (entry.kind == .directory) {
            total += pathSize(ctx, child);
        } else {
            const child_stat = api.statPathOrNull(ctx, child) orelse continue;
            if (child_stat.kind == .file) total += @intCast(child_stat.size);
        }
    }
    return total;
}
