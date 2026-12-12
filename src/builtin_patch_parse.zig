//! The two patch formats, read into the operations a patch is made of.
//!
//! A Codex patch says what to do to a file in words ("add this file", "move
//! that one); a unified diff says it as the difference between two versions
//! of a file. Both are read into the same list of operations, so the part of
//! the tool that touches the disk never has to know which format a caller
//! wrote.
const std = @import("std");

/// One line of a hunk: what it does to the file, and the text it carries.
pub const Line = struct {
    kind: enum { context, remove, add },
    text: []const u8,
};

/// One place a hunk changes a file.
pub const Hunk = struct {
    /// The line the hunk starts at, when the header names one.
    old_start: ?usize = null,
    /// How many lines the header says the hunk expects to find, which is
    /// zero when it only adds. Null when the header names no range at all.
    old_len: ?usize = null,
    /// How many lines the header says the hunk puts in their place. Null
    /// when the header names no range at all.
    new_len: ?usize = null,
    /// The text the header names, which is looked for in the file.
    anchor: []const u8 = "",
    lines: []const Line = &.{},
    /// Whether the hunk belongs at the end of the file.
    end_of_file: bool = false,
};

/// What a patch does to one file.
pub const OpKind = enum { add, delete, update };

/// One operation of a patch.
pub const Operation = struct {
    kind: OpKind,
    /// The path the operation names, as the patch wrote it.
    path: []const u8,
    /// Where the file goes, for a move.
    move_to: ?[]const u8 = null,
    content: []const []const u8 = &.{},
    hunks: []const Hunk = &.{},
};

/// Which format a patch was written in.
pub const Format = enum { codex, unified };

/// A patch that was read: its format, and what it says.
pub const Parsed = struct {
    format: Format,
    ops: []const Operation,
};

/// The ways reading a patch can fail. Why a patch was refused is in the
/// message the caller is handed, not in the error itself.
pub const Fail = error{InvalidPatch} || std.mem.Allocator.Error;

/// Reads a patch, in whichever of the two formats it was written.
pub fn parse(a: std.mem.Allocator, text: []const u8, message: *[]const u8) Fail!Parsed {
    if (std.mem.indexOf(u8, text, "*** Begin Patch") != null) return parseCodex(a, text, message);
    return parseUnified(a, text, message);
}

/// Refuses a patch, with the reason it was refused.
fn refuse(message: *[]const u8, text: []const u8) error{InvalidPatch} {
    message.* = text;
    return error.InvalidPatch;
}

/// The lines of some text, without their endings.
fn splitLines(a: std.mem.Allocator, text: []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| try out.append(a, std.mem.trimEnd(u8, line, "\r"));
    // A text that ends with a newline has one empty piece too many.
    if (out.items.len > 0 and out.items[out.items.len - 1].len == 0) _ = out.pop();
    return out.toOwnedSlice(a);
}

/// The text of a line, without the space around it.
fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t");
}

/// What a line of a hunk does, and the text it carries. Null when the line
/// is not one of a hunk.
fn hunkLine(line: []const u8) ?Line {
    if (line.len == 0) return .{ .kind = .context, .text = "" };
    return switch (line[0]) {
        ' ' => .{ .kind = .context, .text = line[1..] },
        '-' => .{ .kind = .remove, .text = line[1..] },
        '+' => .{ .kind = .add, .text = line[1..] },
        else => null,
    };
}

/// Closes the hunk being read and keeps it.
fn closeHunk(a: std.mem.Allocator, hunks: *std.ArrayList(Hunk), lines: *std.ArrayList(Line), open: *?Hunk, end_of_file: bool) !void {
    const hunk = open.* orelse return;
    open.* = null;
    var closed = hunk;
    closed.lines = try lines.toOwnedSlice(a);
    closed.end_of_file = end_of_file;
    try hunks.append(a, closed);
}

/// Whether a line starts a new operation of a patch. The two lines that
/// belong to the operation being read do not.
fn startsOperation(line: []const u8) bool {
    if (!std.mem.startsWith(u8, line, "*** ")) return false;
    if (std.mem.startsWith(u8, line, "*** Move to:")) return false;
    return !std.mem.eql(u8, trim(line), "*** End of File");
}

/// Reads a Codex patch: the format that says what to do in words.
fn parseCodex(a: std.mem.Allocator, text: []const u8, message: *[]const u8) Fail!Parsed {
    const lines = try splitLines(a, text);

    // The patch opens by saying so, and closes by saying so.
    var start: usize = 0;
    while (start < lines.len and lines[start].len == 0) start += 1;
    if (start >= lines.len or !std.mem.eql(u8, trim(lines[start]), "*** Begin Patch")) {
        return refuse(message, "Codex patch must start with '*** Begin Patch'.");
    }
    var end: usize = lines.len;
    while (end > start and lines[end - 1].len == 0) end -= 1;
    if (end <= start or !std.mem.eql(u8, trim(lines[end - 1]), "*** End Patch")) {
        return refuse(message, "Codex patch must end with '*** End Patch'.");
    }

    var ops: std.ArrayList(Operation) = .empty;
    var i = start + 1;
    // The line that closes the patch is not part of it.
    while (i < end - 1) {
        const directive = lines[i];
        // A section runs to the next directive.
        var j = i + 1;
        while (j < end - 1 and !startsOperation(lines[j])) j += 1;
        const body = lines[i + 1 .. j];
        i = j;

        if (std.mem.startsWith(u8, directive, "*** Add File:")) {
            const path = trim(directive["*** Add File:".len..]);
            if (path.len == 0) return refuse(message, "Add File operation is missing a path.");
            var content: std.ArrayList([]const u8) = .empty;
            for (body) |line| {
                if (line.len == 0 or line[0] != '+') {
                    return refuse(message, try std.fmt.allocPrint(a, "Invalid Add File line for \"{s}\": expected '+' prefix.", .{path}));
                }
                try content.append(a, line[1..]);
            }
            try ops.append(a, .{ .kind = .add, .path = path, .content = try content.toOwnedSlice(a) });
        } else if (std.mem.startsWith(u8, directive, "*** Delete File:")) {
            const path = trim(directive["*** Delete File:".len..]);
            if (path.len == 0) return refuse(message, "Delete File operation is missing a path.");
            try ops.append(a, .{ .kind = .delete, .path = path });
        } else if (std.mem.startsWith(u8, directive, "*** Update File:")) {
            const path = trim(directive["*** Update File:".len..]);
            if (path.len == 0) return refuse(message, "Update File operation is missing a path.");
            try ops.append(a, try readUpdate(a, path, body, message));
        } else {
            return refuse(message, try std.fmt.allocPrint(a, "Unexpected patch directive: \"{s}\"", .{directive}));
        }
    }

    if (ops.items.len == 0) return refuse(message, "Patch contains no file operations.");
    return .{ .format = .codex, .ops = try ops.toOwnedSlice(a) };
}

/// Which format the hunks of a section were written in.
const Mode = enum { codex, unified };

/// What a section of a patch says: the hunks it holds, and where the file
/// goes when the section says it moves.
const Section = struct {
    hunks: []const Hunk = &.{},
    move_to: ?[]const u8 = null,
};

/// Reads the hunks of a section of a patch, and the move it names.
fn readHunks(a: std.mem.Allocator, body: []const []const u8, mode: Mode, path: []const u8, message: *[]const u8) Fail!Section {
    var section = Section{};
    var hunks: std.ArrayList(Hunk) = .empty;
    var lines: std.ArrayList(Line) = .empty;
    var open: ?Hunk = null;
    var end_of_file = false;

    for (body) |line| {
        if (mode == .codex and std.mem.startsWith(u8, line, "*** Move to:")) {
            const target = trim(line["*** Move to:".len..]);
            if (target.len == 0) {
                return refuse(message, try std.fmt.allocPrint(a, "Move to target is empty for \"{s}\".", .{path}));
            }
            section.move_to = target;
            continue;
        }
        if (mode == .codex and std.mem.eql(u8, trim(line), "*** End of File")) {
            end_of_file = true;
            continue;
        }
        if (std.mem.startsWith(u8, line, "@@")) {
            try closeHunk(a, &hunks, &lines, &open, end_of_file);
            end_of_file = false;
            open = parseHunkHeader(line, mode == .unified) orelse {
                return refuse(message, try std.fmt.allocPrint(a, "Invalid unified diff hunk header: \"{s}\"", .{line}));
            };
            continue;
        }
        if (open == null) open = .{};
        if (hunkLine(line)) |one| {
            try lines.append(a, one);
        } else if (mode == .codex) {
            return refuse(message, try std.fmt.allocPrint(a, "Invalid hunk line in \"{s}\": \"{s}\"", .{ path, line }));
        }
    }
    try closeHunk(a, &hunks, &lines, &open, end_of_file);
    section.hunks = try hunks.toOwnedSlice(a);
    return section;
}

/// Reads the hunks of an update, and where the file goes.
fn readUpdate(a: std.mem.Allocator, path: []const u8, body: []const []const u8, message: *[]const u8) Fail!Operation {
    const section = try readHunks(a, body, .codex, path, message);
    if (section.hunks.len == 0 and section.move_to == null) {
        return refuse(message, try std.fmt.allocPrint(a, "Update File \"{s}\" has no hunks and no Move to target.", .{path}));
    }
    return .{ .kind = .update, .path = path, .move_to = section.move_to, .hunks = section.hunks };
}

/// Reads a hunk header: the line it starts at, and the text it names. A
/// unified diff header has to name both ranges, so it is read strictly.
fn parseHunkHeader(line: []const u8, strict: bool) ?Hunk {
    var hunk = Hunk{};
    var rest = trim(line[2..]);
    // A header that names lines gives the range the hunk replaces.
    var ranges = false;
    if (rest.len > 0 and rest[0] == '-') {
        if (parseRange(rest[1..])) |old_range| {
            const after = trim(old_range.rest);
            if (after.len > 0 and after[0] == '+') {
                if (parseRange(after[1..])) |new_range| {
                    ranges = true;
                    hunk.old_start = old_range.start;
                    hunk.old_len = old_range.len;
                    hunk.new_len = new_range.len;
                    rest = trim(new_range.rest);
                }
            }
        }
    }
    if (!ranges) {
        // A header that names no lines names a place in the file instead.
        if (strict) return null;
        rest = line[2..];
    } else if (std.mem.startsWith(u8, rest, "@@")) {
        rest = rest[2..];
    } else if (strict) {
        return null;
    }
    hunk.anchor = trim(rest);
    return hunk;
}

/// Reads a range of lines, as "12,3" or "12", and what follows it. A
/// number too large to hold is refused rather than read: a patch comes from
/// a caller, and a number that wraps would name a line that is not there.
fn parseRange(text: []const u8) ?struct { start: usize, len: usize, rest: []const u8 } {
    var i: usize = 0;
    var start: usize = 0;
    while (i < text.len and text[i] >= '0' and text[i] <= '9') : (i += 1) {
        const digit: usize = text[i] - '0';
        start = std.math.add(usize, std.math.mul(usize, start, 10) catch return null, digit) catch return null;
    }
    if (i == 0) return null;
    var len: usize = 1;
    if (i < text.len and text[i] == ',') {
        i += 1;
        const at = i;
        len = 0;
        while (i < text.len and text[i] >= '0' and text[i] <= '9') : (i += 1) {
            const digit: usize = text[i] - '0';
            len = std.math.add(usize, std.math.mul(usize, len, 10) catch return null, digit) catch return null;
        }
        if (i == at) return null;
    }
    return .{ .start = start, .len = len, .rest = text[i..] };
}

/// Whether the line at that place starts the next file of a unified diff.
///
/// A line of a hunk that is being taken away starts with `--- ` as well, so
/// what tells the two apart is the `+++ ` line that belongs to a file
/// header. That is not enough on its own, which is why `sectionEnd` also
/// reads the hunks by the number of lines their headers promise.
fn startsFile(lines: []const []const u8, index: usize) bool {
    if (!std.mem.startsWith(u8, lines[index], "--- ")) return false;
    return index + 1 < lines.len and std.mem.startsWith(u8, lines[index + 1], "+++ ");
}

/// Where the hunks of one file of a unified diff end: the place the next
/// file starts, or the end of the text.
///
/// A hunk header says how many lines the hunk expects to find and how many
/// it puts in their place, so the body is read line by line until both are
/// done. Without that, a line a hunk takes away that happens to start with
/// `--- ` would end the file early and the rest of the hunk would be lost.
/// Adding the two counts together would not do: a line the hunk keeps is
/// counted in both, so the sum is longer than the body and would reach into
/// the next file of the diff.
fn sectionEnd(lines: []const []const u8, from: usize) usize {
    var i = from;
    while (i < lines.len) {
        if (!std.mem.startsWith(u8, lines[i], "@@")) {
            if (startsFile(lines, i)) return i;
            i += 1;
            continue;
        }
        // A header that promises no ranges is read the old way: line by line.
        const counts = hunkCounts(lines[i]) orelse {
            i += 1;
            continue;
        };
        i += 1;
        // A line the hunk keeps counts in both files, one it takes away in
        // the old file alone, and one it adds in the new file alone. A line
        // that does not fit what is left is not part of the hunk.
        var old_left = counts.old;
        var new_left = counts.new;
        while (i < lines.len and (old_left > 0 or new_left > 0)) {
            const line = lines[i];
            if (line.len == 0 or line[0] == ' ') {
                if (old_left == 0 or new_left == 0) break;
                old_left -= 1;
                new_left -= 1;
            } else if (line[0] == '-') {
                if (old_left == 0) break;
                old_left -= 1;
            } else if (line[0] == '+') {
                if (new_left == 0) break;
                new_left -= 1;
            } else break;
            i += 1;
        }
    }
    return lines.len;
}

/// What a unified diff hunk header promises: how many lines the hunk expects
/// to find in the file, and how many it puts in their place.
fn hunkCounts(line: []const u8) ?struct { old: usize, new: usize } {
    var rest = trim(line[2..]);
    if (rest.len == 0 or rest[0] != '-') return null;
    const old = parseRange(rest[1..]) orelse return null;
    const after = trim(old.rest);
    if (after.len == 0 or after[0] != '+') return null;
    const new = parseRange(after[1..]) orelse return null;
    return .{ .old = old.len, .new = new.len };
}

/// Reads a unified diff: the format that says how two versions differ.
fn parseUnified(a: std.mem.Allocator, text: []const u8, message: *[]const u8) Fail!Parsed {
    const lines = try splitLines(a, text);
    var ops: std.ArrayList(Operation) = .empty;
    var i: usize = 0;
    while (i < lines.len) {
        if (!startsFile(lines, i)) {
            i += 1;
            continue;
        }
        const old_path = headerPath(lines[i][4..], "a/");
        const new_path = headerPath(lines[i + 1][4..], "b/");
        i += 2;

        // The hunks of this file run to the next file.
        const j = sectionEnd(lines, i);
        const section = try readHunks(a, lines[i..j], .unified, new_path, message);
        i = j;

        if (std.mem.eql(u8, old_path, "/dev/null")) {
            // A file that was not there before: the hunks are all of it.
            var content: std.ArrayList([]const u8) = .empty;
            for (section.hunks) |hunk| {
                for (hunk.lines) |one| {
                    if (one.kind != .remove) try content.append(a, one.text);
                }
            }
            try ops.append(a, .{ .kind = .add, .path = new_path, .content = try content.toOwnedSlice(a) });
        } else if (std.mem.eql(u8, new_path, "/dev/null")) {
            try ops.append(a, .{ .kind = .delete, .path = old_path });
        } else {
            try ops.append(a, .{ .kind = .update, .path = new_path, .hunks = section.hunks });
        }
    }

    if (ops.items.len == 0) {
        return refuse(message, "Could not parse any valid patch operations. Use Codex '*** Begin Patch' or standard unified diff.");
    }
    return .{ .format = .unified, .ops = try ops.toOwnedSlice(a) };
}

/// The path a diff header names, without its timestamp and without the
/// directory git puts in front of it.
fn headerPath(text: []const u8, prefix: []const u8) []const u8 {
    var path = trim(text);
    if (std.mem.indexOf(u8, path, "\t")) |at| path = path[0..at];
    path = trim(path);
    if (std.mem.startsWith(u8, path, prefix) and path.len > prefix.len) path = path[prefix.len..];
    return path;
}
