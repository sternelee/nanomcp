//! Searching for files, and for what is inside them.
//!
//! The tool walks the tree below a root, so what it reports is what is on
//! the disk now: there is no index to keep in step with it, and the engine
//! it reports is therefore always "walk".
//!
//! A name is matched by a pattern that is either plain text or a glob. Plain
//! text is a case-insensitive piece of the name or of the path below the
//! root. A glob is matched over the whole of one of them: a star is any run
//! of characters but a slash, a double star any run at all, a double star
//! before a slash any number of folders, and a question mark one character.
//! A glob that names a path is matched against the path below the root, and
//! one that does not against the name or the path.
//!
//! A query is plain text: this build has no regular expression matcher, so
//! a call that asks for one is refused rather than answered wrongly.
//!
//! Times are read as an ISO date or date-time, as a date on its own (the
//! whole day, from its start or to its end), or as a duration back from now
//! (7d, 24h, 30m, 2w, 3mo, 1y); see builtin_search_time.zig.
const std = @import("std");
const Io = std.Io;
const json = @import("json_util.zig");
const api = @import("builtin_api.zig");
const pat = @import("builtin_search_match.zig");
const when = @import("builtin_search_time.zig");

/// The tool's schema, as JSON text: a tool's schema is fixed, so it is
/// written out rather than built on every call.
const schema_text =
    \\{"type":"object","properties":{
    \\"path":{"type":"string"},"pattern":{"type":"string"},"query":{"type":"string"},
    \\"isRegex":{"type":"boolean"},"caseSensitive":{"type":"boolean"},"includeHidden":{"type":"boolean"},
    \\"maxResults":{"type":"integer","minimum":1,"maximum":200},
    \\"extensions":{"type":"array","items":{"type":"string"}},
    \\"fileType":{"type":"string","enum":["file","dir","any"]},
    \\"modifiedAfter":{"type":"string"},"modifiedBefore":{"type":"string"},
    \\"createdAfter":{"type":"string"},"createdBefore":{"type":"string"},
    \\"maxDepth":{"type":"integer","minimum":1},
    \\"sortBy":{"type":"string","enum":["relevance","mtime","ctime","size","name"]},
    \\"sortOrder":{"type":"string","enum":["asc","desc"]}},
    \\"additionalProperties":false}
;

pub const tools: []const api.Tool = &.{
    .{
        .name = "search_files",
        .title = "Search files and content",
        .description = "Indexed file/content search.",
        .tier = .read,
        .schema = schema_text,
        .call = searchFiles,
    },
};

/// How much of a file one content search reads.
const max_content_bytes: u64 = 2 * 1024 * 1024;
/// How long a line of a match may be before it is cut.
const max_line_chars: usize = 300;
/// How many matches are kept before the walk stops.
const max_candidates: usize = 20000;
/// The directories that are not worth walking into.
const noisy_directories = [_][]const u8{ "node_modules", ".git", "dist", "build", ".next", "__pycache__" };
/// What kind of thing the caller wants to find.
const FileType = enum { file, dir, any };
/// The order the answers come back in.
const SortBy = enum { relevance, mtime, ctime, size, name };
const SortOrder = enum { asc, desc };

/// What a call asked for, once its arguments have been read.
const Options = struct {
    root: []const u8 = "",
    pattern: []const u8 = "",
    query: []const u8 = "",
    case_sensitive: bool = false,
    include_hidden: bool = false,
    max_results: usize = 50,
    extensions: []const []const u8 = &.{},
    file_type: FileType = .file,
    /// The time filters: after, before, created after, created before.
    times: [4]?i64 = .{ null, null, null, null },
    max_depth: ?usize = null,
    sort_by: SortBy = .name,
    sort_order: SortOrder = .asc,
    /// Whether the pattern holds a wildcard, so it is a glob and not a name.
    glob: bool = false,
};

/// What reading the arguments gave: the options, or why the call is refused.
const Normalized = union(enum) { ok: Options, refused: []const u8 };

/// The tool itself.
fn searchFiles(ctx: api.Context, args: json.Value) api.Outcome {
    var opts = switch (normalize(ctx, args)) {
        .refused => |why| return api.fail(ctx, "{s}", .{why}),
        .ok => |o| o,
    };
    if (json.getBool(args, "isRegex") orelse false) {
        return api.fail(ctx, "isRegex is not supported in this build; search with a plain text query instead.", .{});
    }
    const asked = json.getString(args, "path") orelse ".";
    opts.root = api.resolvePath(ctx, asked, true) catch |err| {
        return api.fail(ctx, "Cannot search \"{s}\": {s}", .{ asked, api.describeError(ctx.a, err) });
    };

    var found: Findings = .{};
    const dir = Io.Dir.openDirAbsolute(ctx.io, opts.root, .{ .iterate = true }) catch |err| {
        return api.fail(ctx, "Cannot search \"{s}\": {s}", .{ opts.root, api.describeError(ctx.a, err) });
    };
    defer dir.close(ctx.io);
    visit(ctx, &opts, dir, opts.root, "", 1, &found);

    // The answers are ordered, and only as many of them as were asked for.
    sortCandidates(found.candidates.items, opts.sort_by, opts.sort_order);
    const total = found.candidates.items.len;
    const keep = @min(total, opts.max_results);
    // Only when there were more matches than were asked for: a search that
    // happened to find exactly as many as it was allowed is not cut short.
    if (total > opts.max_results) found.truncated = true;
    return api.okJson(ctx, payload(ctx, &opts, &found, keep).v);
}

/// Reads the arguments of a call into the options the walk uses.
fn normalize(ctx: api.Context, args: json.Value) Normalized {
    const a = ctx.a;
    var o: Options = .{};
    o.pattern = trim(json.getString(args, "pattern") orelse "");
    o.query = trim(json.getString(args, "query") orelse "");
    o.case_sensitive = json.getBool(args, "caseSensitive") orelse false;
    o.include_hidden = json.getBool(args, "includeHidden") orelse false;
    o.glob = std.mem.indexOfAny(u8, o.pattern, "*?") != null;
    o.max_results = @intCast(std.math.clamp(json.getInt(args, "maxResults") orelse 50, 1, 200));
    o.extensions = readExtensions(a, args);
    o.file_type = std.meta.stringToEnum(FileType, json.getString(args, "fileType") orelse "file") orelse .file;
    o.max_depth = if (json.getInt(args, "maxDepth")) |d| @intCast(@max(d, 1)) else null;
    o.sort_by = std.meta.stringToEnum(SortBy, json.getString(args, "sortBy") orelse "name") orelse .name;
    // A name is read in order; anything else is read with the best first.
    o.sort_order = std.meta.stringToEnum(SortOrder, json.getString(args, "sortOrder") orelse "") orelse
        (if (o.sort_by == .name) SortOrder.asc else SortOrder.desc);

    const time_names = [_][]const u8{ "modifiedAfter", "modifiedBefore", "createdAfter", "createdBefore" };
    for (time_names, 0..) |name, i| {
        const text = json.getString(args, name) orelse continue;
        // The odd ones are the upper bounds: the end of a day, not its start.
        const bound = when.parseBound(ctx, text, i % 2 == 1) orelse {
            return .{ .refused = std.fmt.allocPrint(
                a,
                "Invalid time filter \"{s}\": \"{s}\". Use ISO date (e.g. 2026-01-15) or relative duration (e.g. 7d, 24h, 30m).",
                .{ name, text },
            ) catch "The time filter cannot be read." };
        };
        o.times[i] = bound;
    }

    // A search with nothing to search for is not a search.
    const has_time = o.times[0] != null or o.times[1] != null or o.times[2] != null or o.times[3] != null;
    const criteria = o.pattern.len > 0 or o.query.len > 0 or o.extensions.len > 0 or
        json.getString(args, "fileType") != null or has_time or o.max_depth != null or
        json.getString(args, "sortBy") != null;
    if (!criteria) {
        return .{ .refused = "Provide at least one search or filter criterion (pattern, query, extensions, fileType, time range, maxDepth, or sortBy)." };
    }
    if (o.file_type == .dir and o.query.len > 0) {
        return .{ .refused = "Cannot combine fileType=\"dir\" with content query." };
    }
    return .{ .ok = o };
}

/// The extensions a caller named, each of them as the letters after the dot.
fn readExtensions(a: std.mem.Allocator, args: json.Value) []const []const u8 {
    var exts: std.ArrayList([]const u8) = .empty;
    const list = json.getArray(args, "extensions") orelse return exts.items;
    for (list.items) |item| {
        if (item != .string) continue;
        const trimmed = trim(item.string);
        // A path is not an extension, and neither is nothing.
        if (trimmed.len == 0 or std.mem.indexOfScalar(u8, trimmed, '/') != null or
            std.mem.indexOfScalar(u8, trimmed, '\\') != null) continue;
        const lower = std.ascii.allocLowerString(a, trimmed) catch continue;
        var ext = lower;
        if (ext.len > 0 and ext[0] == '*') ext = ext[1..];
        if (ext.len > 0 and ext[0] == '.') ext = ext[1..];
        if (ext.len == 0) continue;
        var seen = false;
        for (exts.items) |have| {
            if (std.mem.eql(u8, have, ext)) seen = true;
        }
        if (!seen) exts.append(a, ext) catch {};
    }
    return exts.items;
}

/// The times and the size of a file.
const Times = struct { mtime: i64, birthtime: i64, size: u64 };

/// One match.
const Candidate = struct {
    rel: []const u8,
    abs: []const u8,
    times: Times,
    is_dir: bool,
    depth: usize,
    /// The line a content match was on.
    line: ?usize = null,
    /// The text of the line a content match found.
    text: ?[]const u8 = null,
    /// How well the name fits the pattern, for a search by relevance.
    score: f64 = 0,
};

/// What the walk found.
const Findings = struct {
    candidates: std.ArrayList(Candidate) = .empty,
    files_scanned: usize = 0,
    /// The files that were looked at but not searched: too large to read,
    /// not readable at all, or not text. A caller that wonders why a file
    /// it knows about is missing from the answers can see why here.
    files_skipped: usize = 0,
    truncated: bool = false,
};

/// Visits one directory, and the ones below it.
fn visit(ctx: api.Context, opts: *const Options, dir: Io.Dir, dir_abs: []const u8, prefix: []const u8, depth: usize, found: *Findings) void {
    const a = ctx.a;
    // The names are sorted so that what is found comes back in a steady order.
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(ctx.io) catch null) |entry| {
        const name = a.dupe(u8, entry.name) catch return;
        names.append(a, name) catch return;
    }
    std.mem.sort([]const u8, names.items, NoContext{}, lessByName);

    for (names.items) |name| {
        if (found.truncated) return;
        if (!opts.include_hidden and name.len > 0 and name[0] == '.') continue;
        const rel = if (prefix.len == 0) a.dupe(u8, name) catch return else std.fmt.allocPrint(a, "{s}/{s}", .{ prefix, name }) catch return;
        const abs = std.fs.path.join(a, &.{ dir_abs, name }) catch return;
        const stat = Io.Dir.cwd().statFile(ctx.io, abs, .{}) catch continue;

        if (stat.kind == .directory) {
            if (!opts.include_hidden and isNoisy(name)) continue;
            // A directory is a match only when the caller asked for folders
            // or for anything at all, and it holds no text for a query to
            // be looked for in.
            if (opts.file_type != .file and opts.query.len == 0 and
                opts.extensions.len == 0 and matchesName(opts, rel, name))
            {
                addCandidate(ctx, opts, found, .{ .rel = rel, .abs = abs, .times = timesOf(stat), .is_dir = true, .depth = depth });
            }
            // The directory is still walked, so that what is in it is found.
            if (opts.max_depth) |limit| {
                if (depth + 1 > limit) continue;
            }
            const sub = Io.Dir.openDirAbsolute(ctx.io, abs, .{ .iterate = true }) catch continue;
            defer sub.close(ctx.io);
            visit(ctx, opts, sub, abs, rel, depth + 1, found);
            continue;
        }

        // Only a plain file has content that can be looked at.
        if (stat.kind != .file) continue;
        if (opts.extensions.len > 0 and !extensionMatches(name, opts.extensions)) continue;
        if (!matchesName(opts, rel, name)) continue;
        found.files_scanned += 1;
        if (opts.query.len != 0) {
            scanFile(ctx, opts, found, abs, rel, stat, depth);
        } else if (opts.file_type != .dir) {
            addCandidate(ctx, opts, found, .{ .rel = rel, .abs = abs, .times = timesOf(stat), .is_dir = false, .depth = depth });
        }
    }
}

/// The times and the size of a file, as a match holds them.
fn timesOf(stat: Io.File.Stat) Times {
    return .{
        .mtime = api.millis(stat.mtime),
        // std has no birth time to give here, so the time the file was last
        // changed is what is reported.
        .birthtime = api.millis(stat.ctime),
        .size = stat.size,
    };
}

/// Reads a file and keeps the lines that match.
fn scanFile(ctx: api.Context, opts: *const Options, found: *Findings, abs: []const u8, rel: []const u8, stat: Io.File.Stat, depth: usize) void {
    if (stat.size > max_content_bytes) {
        found.files_skipped += 1;
        return;
    }
    // The bytes of a file are let go as soon as that file has been read: the
    // walk keeps every line it found, and a tree of large files would
    // otherwise stay in memory for as long as the search runs. The request's
    // own arena cannot give memory back, so this one is not asked to.
    const bytes = Io.Dir.cwd().readFileAlloc(ctx.io, abs, std.heap.page_allocator, .limited(max_content_bytes)) catch {
        found.files_skipped += 1;
        return;
    };
    defer std.heap.page_allocator.free(bytes);
    // A file with a zero byte in it is not text.
    if (std.mem.indexOfScalar(u8, bytes, 0) != null) {
        found.files_skipped += 1;
        return;
    }
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var number: usize = 0;
    while (lines.next()) |raw| {
        number += 1;
        // The line ending is the same line either way.
        const line = if (raw.len > 0 and raw[raw.len - 1] == '\r') raw[0 .. raw.len - 1] else raw;
        if (!matchesText(opts, line)) continue;
        var cand: Candidate = .{ .rel = rel, .abs = abs, .times = timesOf(stat), .is_dir = false, .depth = depth };
        cand.line = number;
        // The text is copied out of the file's own bytes, which are let go
        // when this function returns.
        cand.text = copyLine(ctx.a, line) orelse return;
        addCandidate(ctx, opts, found, cand);
        if (found.truncated) return;
    }
}

/// The text of a line as an answer carries it: cut so that a long one does
/// not fill the answer, and copied out of the file's own bytes. A cut that
/// lands inside a character would leave bytes that are not text, and a JSON
/// string has to be text.
fn copyLine(a: std.mem.Allocator, line: []const u8) ?[]const u8 {
    const cut = line.len > max_line_chars;
    const kept = if (cut) line[0..api.utf8Boundary(line, max_line_chars)] else line;
    const out = a.alloc(u8, kept.len + @as(usize, @intFromBool(cut)) * 3) catch return null;
    @memcpy(out[0..kept.len], kept);
    if (cut) @memcpy(out[kept.len..], "...");
    return out;
}

/// Whether a line holds the query.
fn matchesText(opts: *const Options, line: []const u8) bool {
    if (opts.case_sensitive) return std.mem.indexOf(u8, line, opts.query) != null;
    return pat.indexOfIgnoreCase(line, opts.query) != null;
}

/// Whether a name fits the pattern: plain text, or a glob.
fn matchesName(opts: *const Options, rel: []const u8, name: []const u8) bool {
    if (opts.pattern.len == 0) return true;
    if (opts.glob) {
        if (std.mem.indexOfScalar(u8, opts.pattern, '/') != null) return pat.globMatch(opts.pattern, rel);
        return pat.globMatch(opts.pattern, name) or pat.globMatch(opts.pattern, rel);
    }
    return pat.indexOfIgnoreCase(rel, opts.pattern) != null or pat.indexOfIgnoreCase(name, opts.pattern) != null;
}

/// Whether a name ends with one of the extensions.
fn extensionMatches(name: []const u8, extensions: []const []const u8) bool {
    for (extensions) |ext| {
        // The name has to be longer than the extension itself.
        if (name.len <= ext.len + 1) continue;
        if (name[name.len - ext.len - 1] != '.') continue;
        if (std.ascii.eqlIgnoreCase(name[name.len - ext.len ..], ext)) return true;
    }
    return false;
}

/// Keeps one match, and says when there have been enough of them.
fn addCandidate(ctx: api.Context, opts: *const Options, found: *Findings, c: Candidate) void {
    if (!when.inRange(opts.times, c.times.mtime, c.times.birthtime)) return;
    var cand = c;
    cand.score = pat.relevanceScore(opts.pattern, cand.rel, cand.depth);
    found.candidates.append(ctx.a, cand) catch return;
    if (found.candidates.items.len >= max_candidates) found.truncated = true;
}

/// The order the answers come back in.
const SortContext = struct { by: SortBy, order: SortOrder };

fn sortCandidates(candidates: []Candidate, by: SortBy, order: SortOrder) void {
    std.mem.sort(Candidate, candidates, SortContext{ .by = by, .order = order }, lessBy);
}

fn lessBy(ctx: SortContext, lhs: Candidate, rhs: Candidate) bool {
    const before = compareBy(ctx.by, lhs, rhs);
    if (before != 0) return if (ctx.order == .asc) before < 0 else before > 0;
    // Two things that are the same are told apart by where they are.
    const by_path = std.mem.order(u8, lhs.rel, rhs.rel);
    return if (ctx.order == .asc) by_path == .lt else by_path == .gt;
}

/// Which of two matches comes first.
fn compareBy(by: SortBy, lhs: Candidate, rhs: Candidate) i32 {
    switch (by) {
        .relevance => return if (lhs.score == rhs.score) 0 else if (lhs.score > rhs.score) -1 else 1,
        .mtime => return compareNumbers(lhs.times.mtime, rhs.times.mtime),
        .ctime => return compareNumbers(lhs.times.birthtime, rhs.times.birthtime),
        .size => return compareNumbers(@intCast(lhs.times.size), @intCast(rhs.times.size)),
        .name => return switch (std.mem.order(u8, lhs.rel, rhs.rel)) {
            .lt => -1,
            .eq => 0,
            .gt => 1,
        },
    }
}

/// Numbers are compared by value, but one that is not there comes last.
fn compareNumbers(lhs: i64, rhs: i64) i32 {
    if (lhs <= 0 or rhs <= 0) {
        if (lhs <= 0 and rhs <= 0) return 0;
        return if (lhs <= 0) 1 else -1;
    }
    return if (lhs == rhs) 0 else if (lhs < rhs) -1 else 1;
}

/// The answer a call gets.
fn payload(ctx: api.Context, opts: *const Options, found: *Findings, keep: usize) json.J {
    const a = ctx.a;
    var out: json.J = .object(a);
    out.put("root", .str(a, opts.root));
    out.put("mode", .str(a, if (opts.query.len > 0) "content" else "files"));
    out.put("engine", .str(a, "walk"));
    out.put("filesScanned", .int(a, @intCast(found.files_scanned)));
    out.put("filesSkipped", .int(a, @intCast(found.files_skipped)));
    out.put("count", .int(a, @intCast(keep)));
    out.put("truncated", .boolean(a, found.truncated));
    var list: json.J = .array(a);
    for (found.candidates.items[0..keep]) |c| {
        var m: json.J = .object(a);
        m.put("path", .str(a, c.rel));
        if (opts.query.len > 0) {
            m.put("line", .int(a, @intCast(c.line orelse 0)));
            m.put("text", .str(a, c.text orelse ""));
        } else {
            m.put("fullPath", .str(a, c.abs));
        }
        m.put("mtime", .int(a, c.times.mtime));
        m.put("birthtime", .int(a, c.times.birthtime));
        m.put("size", .int(a, @intCast(c.times.size)));
        m.put("isDirectory", .boolean(a, c.is_dir));
        list.add(m);
    }
    out.put("matches", list);
    return out;
}

/// Whether a directory is one that is not worth walking into.
fn isNoisy(name: []const u8) bool {
    for (noisy_directories) |noisy| {
        if (std.mem.eql(u8, noisy, name)) return true;
    }
    return false;
}

/// An empty context, for the sort of the names that needs none.
const NoContext = struct {};

/// Two names in order.
fn lessByName(_: NoContext, lhs: []const u8, rhs: []const u8) bool {
    return std.mem.lessThan(u8, lhs, rhs);
}

/// Text without the space around it.
fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\r\n");
}

/// A directory of files for a test to search through.
const Fixture = struct {
    ctx: api.Context,
    dir: []const u8,
    tmp: std.testing.TmpDir,

    fn make(a: std.mem.Allocator) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        const dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
        try Io.Dir.cwd().createDirPath(std.testing.io, dir);
        return .{ .ctx = .{ .a = a, .io = std.testing.io }, .dir = dir, .tmp = tmp };
    }

    /// Writes a file under the directory.
    fn write(self: Fixture, name: []const u8, text: []const u8) !void {
        const path = try std.fs.path.join(self.ctx.a, &.{ self.dir, name });
        try api.writeWholeFile(self.ctx, path, text, .overwrite);
    }

    /// Calls the tool with these arguments, and the path of the directory.
    fn call(self: Fixture, args: json.J) api.Outcome {
        var full: json.J = .object(self.ctx.a);
        full.put("path", .str(self.ctx.a, self.dir));
        var it = args.v.object.iterator();
        while (it.next()) |field| full.put(field.key_ptr.*, .from(self.ctx.a, field.value_ptr.*));
        return tools[0].call(self.ctx, full.v);
    }

    /// Calls the tool with a pattern and nothing else.
    fn find(self: Fixture, pattern: []const u8) api.Outcome {
        var args: json.J = .object(self.ctx.a);
        args.put("pattern", .str(self.ctx.a, pattern));
        return self.call(args);
    }
};

test "a name is found by a piece of it, and by a glob" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fixture = try Fixture.make(a);
    defer fixture.tmp.cleanup();
    try fixture.write("alpha.txt", "hello\n");
    try fixture.write("beta.zig", "hello\n");

    const plain = fixture.find("alpha");
    try std.testing.expect(!plain.is_error);
    try std.testing.expectEqualStrings("files", json.getString(plain.structured.?, "mode").?);
    const found = json.getArray(plain.structured.?, "matches").?;
    try std.testing.expectEqual(@as(usize, 1), found.items.len);
    try std.testing.expectEqualStrings("alpha.txt", json.getString(found.items[0], "path").?);

    const globbed = json.getArray(fixture.find("*.zig").structured.?, "matches").?;
    try std.testing.expectEqual(@as(usize, 1), globbed.items.len);
    try std.testing.expectEqualStrings("beta.zig", json.getString(globbed.items[0], "path").?);
}

test "content is found by its line, and a long line is cut" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fixture = try Fixture.make(a);
    defer fixture.tmp.cleanup();
    try fixture.write("notes.txt", "first line\nsecond line\n");
    var long_line: [400]u8 = undefined;
    @memset(&long_line, 'y');
    try fixture.write("long.txt", try std.fmt.allocPrint(a, "{s}\n", .{long_line[0..]}));

    var args: json.J = .object(a);
    args.put("query", .str(a, "second"));
    const out = fixture.call(args);
    try std.testing.expectEqualStrings("content", json.getString(out.structured.?, "mode").?);
    const found = json.getArray(out.structured.?, "matches").?;
    try std.testing.expectEqual(@as(usize, 1), found.items.len);
    try std.testing.expectEqual(@as(i64, 2), json.getInt(found.items[0], "line").?);
    try std.testing.expectEqualStrings("second line", json.getString(found.items[0], "text").?);

    var cut_args: json.J = .object(a);
    cut_args.put("query", .str(a, "y"));
    const cut = json.getArray(fixture.call(cut_args).structured.?, "matches").?;
    try std.testing.expectEqual(@as(usize, 1), cut.items.len);
    const text = json.getString(cut.items[0], "text").?;
    try std.testing.expectEqual(@as(usize, 303), text.len);
    try std.testing.expect(std.mem.endsWith(u8, text, "..."));
}

test "the extension filter keeps only the files that have it, and there are no more answers than were asked for" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fixture = try Fixture.make(a);
    defer fixture.tmp.cleanup();
    try fixture.write("alpha.txt", "hello\n");
    try fixture.write("beta.zig", "hello\n");
    try fixture.write("gamma.zig", "hello\n");

    var args: json.J = .object(a);
    var list: json.J = .array(a);
    list.add(.str(a, "*.ZIG"));
    args.put("extensions", list);
    args.put("maxResults", .int(a, 1));
    const out = fixture.call(args);
    const found = json.getArray(out.structured.?, "matches").?;
    try std.testing.expectEqual(@as(usize, 1), found.items.len);
    try std.testing.expectEqualStrings("beta.zig", json.getString(found.items[0], "path").?);
    try std.testing.expectEqual(@as(i64, 1), json.getInt(out.structured.?, "count").?);
    try std.testing.expect(json.getBool(out.structured.?, "truncated").?);
}

test "a folder cannot be searched for content, and a search needs something to look for" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fixture = try Fixture.make(a);
    defer fixture.tmp.cleanup();
    try fixture.write("alpha.txt", "hello\n");

    var args: json.J = .object(a);
    args.put("fileType", .str(a, "dir"));
    args.put("query", .str(a, "hello"));
    const refused = fixture.call(args);
    try std.testing.expect(refused.is_error);
    try std.testing.expect(std.mem.indexOf(u8, refused.text, "Cannot combine") != null);

    const nothing = fixture.call(.object(a));
    try std.testing.expect(nothing.is_error);
    try std.testing.expect(std.mem.indexOf(u8, nothing.text, "at least one") != null);

    var regex: json.J = .object(a);
    regex.put("query", .str(a, "x"));
    regex.put("isRegex", .boolean(a, true));
    const no_regex = fixture.call(regex);
    try std.testing.expect(no_regex.is_error);
    try std.testing.expect(std.mem.indexOf(u8, no_regex.text, "isRegex") != null);
}

test "a folder is found as a folder, and a time filter keeps only what falls in it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fixture = try Fixture.make(a);
    defer fixture.tmp.cleanup();
    try fixture.write("sub/alpha.txt", "hello\n");

    var args: json.J = .object(a);
    args.put("fileType", .str(a, "dir"));
    const found = json.getArray(fixture.call(args).structured.?, "matches").?;
    try std.testing.expectEqual(@as(usize, 1), found.items.len);
    try std.testing.expect(json.getBool(found.items[0], "isDirectory").?);

    var later: json.J = .object(a);
    later.put("pattern", .str(a, "alpha"));
    later.put("modifiedAfter", .str(a, "2999-01-01"));
    try std.testing.expectEqual(@as(usize, 0), json.getArray(fixture.call(later).structured.?, "matches").?.items.len);
}

test "anything at all finds folders as well as files" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fixture = try Fixture.make(a);
    defer fixture.tmp.cleanup();
    try fixture.write("sub/alpha.txt", "hello\n");

    var args: json.J = .object(a);
    args.put("fileType", .str(a, "any"));
    const found = json.getArray(fixture.call(args).structured.?, "matches").?;
    // The folder and the file in it are both answers.
    var folders: usize = 0;
    var files: usize = 0;
    for (found.items) |item| {
        if (json.getBool(item, "isDirectory").?) folders += 1 else files += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), folders);
    try std.testing.expectEqual(@as(usize, 1), files);

    // A search for files alone still leaves the folder out.
    var only_files: json.J = .object(a);
    only_files.put("fileType", .str(a, "file"));
    const without = json.getArray(fixture.call(only_files).structured.?, "matches").?;
    try std.testing.expectEqual(@as(usize, 1), without.items.len);
    try std.testing.expect(!json.getBool(without.items[0], "isDirectory").?);
}

test "a file too large to search is counted, and an exact count is not cut short" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fixture = try Fixture.make(a);
    defer fixture.tmp.cleanup();
    try fixture.write("small.txt", "hello\n");
    // A file past the size one content search reads.
    const big = try a.alloc(u8, @as(usize, @intCast(max_content_bytes)) + 1);
    @memset(big, 'x');
    try fixture.write("big.txt", big);

    var args: json.J = .object(a);
    args.put("query", .str(a, "hello"));
    const out = fixture.call(args);
    try std.testing.expect(!out.is_error);
    // The caller can see why a file it knows about is missing.
    try std.testing.expectEqual(@as(i64, 1), json.getInt(out.structured.?, "filesSkipped").?);
    try std.testing.expectEqual(@as(usize, 1), json.getArray(out.structured.?, "matches").?.items.len);

    // One answer with room for exactly one: finding as many as were asked
    // for is not a search that was cut short.
    var exact: json.J = .object(a);
    exact.put("pattern", .str(a, "small"));
    exact.put("maxResults", .int(a, 1));
    const one = fixture.call(exact);
    try std.testing.expectEqual(@as(i64, 1), json.getInt(one.structured.?, "count").?);
    try std.testing.expect(!json.getBool(one.structured.?, "truncated").?);
}

test "a cut line is still text when the cut would land inside a character" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var fixture = try Fixture.make(a);
    defer fixture.tmp.cleanup();
    // A line long enough to be cut, of characters that take more than one
    // byte each, so that a cut at a fixed count lands inside one.
    var line: std.ArrayList(u8) = .empty;
    while (line.items.len < max_line_chars + 20) {
        try line.appendSlice(a, "\u{4e2d}");
    }
    try fixture.write("wide.txt", try std.fmt.allocPrint(a, "{s}\n", .{line.items}));

    var args: json.J = .object(a);
    args.put("query", .str(a, "\u{4e2d}"));
    const out = fixture.call(args);
    try std.testing.expect(!out.is_error);
    const text = json.getString(json.getArray(out.structured.?, "matches").?.items[0], "text").?;
    // What a JSON string carries has to be text: a cut inside a character
    // would be written as an array of numbers instead.
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    try std.testing.expect(std.mem.endsWith(u8, text, "..."));
}

test "the schema says what the tool takes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const schema = try json.parse(a, tools[0].schema);
    try std.testing.expect(api.validateArgs(schema, try json.parse(a,
        \\{"path":".","pattern":"x","query":"y","isRegex":false,"caseSensitive":true,
        \\"includeHidden":true,"maxResults":10,"extensions":["zig"],"fileType":"file",
        \\"modifiedAfter":"2026-01-15","maxDepth":2,"sortBy":"name","sortOrder":"asc"}
    )));
    try std.testing.expect(!api.validateArgs(schema, try json.parse(a,
        \\{"path":".","pattern":"x","other":1}
    )));
}
