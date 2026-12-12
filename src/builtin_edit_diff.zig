//! The difference between a file before an edit and after it, in the shape
//! a unified diff has, and the text helpers that difference and the editor
//! both need.
//!
//! An agent that edits a file wants to see what its edit actually did, not
//! only that it succeeded. The diff is that answer: the lines that changed,
//! with a little of the text around them so the change can be read.
const std = @import("std");

/// How many unchanged lines a hunk carries on each side of a change.
const context_lines: usize = 2;
/// The largest difference worth matching line by line. Past this the middle
/// of the difference is reported as replaced wholesale, which is honest
/// enough and keeps a big edit from costing a great deal of memory.
const max_cells: usize = 1_000_000;
/// How long a diff may be before it is cut.
const max_diff_chars: usize = 4000;

/// One step of the difference between two texts.
const Op = union(enum) {
    /// A line that is in both, at the given places.
    equal: struct { old: usize, new: usize },
    /// A line that is only in the old text.
    delete: struct { old: usize },
    /// A line that is only in the new text.
    insert: struct { new: usize },
};

/// A run of lines that went or came, as one change.
const Block = struct {
    op_start: usize,
    op_end: usize,
    old_index: usize,
    new_index: usize,
    old_count: usize,
    new_count: usize,
};

/// The difference between two texts, as the hunks a unified diff shows, with
/// a header naming the file. Empty when the two are the same.
pub fn unified(a: std.mem.Allocator, path: []const u8, before: []const u8, after: []const u8) ![]const u8 {
    if (std.mem.eql(u8, before, after)) return "";
    const old_lines = lines(a, before);
    const new_lines = lines(a, after);
    const ops = try diffOps(a, old_lines, new_lines);
    const text = try render(a, path, old_lines, new_lines, ops);
    // A diff that is too long to read is worse than one that is cut: the
    // note says how much of it there was.
    if (text.len <= max_diff_chars) return text;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, text[0..max_diff_chars]);
    try out.appendSlice(a, "\n... [diff truncated]");
    return out.items;
}

/// The lines of a text, without the empty one a trailing newline leaves.
pub fn lines(a: std.mem.Allocator, text: []const u8) [][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| out.append(a, line) catch break;
    if (out.items.len > 0 and out.items[out.items.len - 1].len == 0) _ = out.pop();
    return out.items;
}

/// How the two texts differ, line by line.
fn diffOps(a: std.mem.Allocator, old: []const []const u8, new: []const []const u8) ![]Op {
    var ops: std.ArrayList(Op) = .empty;
    // The lines both texts start and end with are not part of the change,
    // and they are the cheapest part of it to find.
    var head: usize = 0;
    while (head < old.len and head < new.len and std.mem.eql(u8, old[head], new[head])) head += 1;
    var tail: usize = 0;
    while (tail < old.len - head and tail < new.len - head and
        std.mem.eql(u8, old[old.len - 1 - tail], new[new.len - 1 - tail])) tail += 1;

    for (0..head) |i| try ops.append(a, .{ .equal = .{ .old = i, .new = i } });
    const mid_old = old[head .. old.len - tail];
    const mid_new = new[head .. new.len - tail];
    if (mid_old.len == 0 or mid_new.len == 0 or mid_old.len * mid_new.len > max_cells) {
        for (mid_old, 0..) |_, i| try ops.append(a, .{ .delete = .{ .old = head + i } });
        for (mid_new, 0..) |_, i| try ops.append(a, .{ .insert = .{ .new = head + i } });
    } else {
        try matchLines(a, mid_old, mid_new, head, head, &ops);
    }
    for (0..tail) |i| try ops.append(a, .{ .equal = .{
        .old = old.len - tail + i,
        .new = new.len - tail + i,
    } });
    return ops.items;
}

/// Matches the lines the two middles have in common, so that what is left is
/// what really changed.
fn matchLines(
    a: std.mem.Allocator,
    mid_old: []const []const u8,
    mid_new: []const []const u8,
    old_base: usize,
    new_base: usize,
    ops: *std.ArrayList(Op),
) !void {
    const cols = mid_new.len + 1;
    const table = try a.alloc(u16, (mid_old.len + 1) * cols);
    var i = mid_old.len;
    while (i > 0) : (i -= 1) {
        var j = mid_new.len;
        while (j > 0) : (j -= 1) {
            table[(i - 1) * cols + (j - 1)] = if (std.mem.eql(u8, mid_old[i - 1], mid_new[j - 1]))
                table[i * cols + j] + 1
            else
                @max(table[i * cols + j - 1], table[(i - 1) * cols + j]);
        }
    }
    var x: usize = 0;
    var y: usize = 0;
    while (x < mid_old.len and y < mid_new.len) {
        if (std.mem.eql(u8, mid_old[x], mid_new[y]) and table[x * cols + y] == table[(x + 1) * cols + (y + 1)] + 1) {
            try ops.append(a, .{ .equal = .{ .old = old_base + x, .new = new_base + y } });
            x += 1;
            y += 1;
        } else if (table[(x + 1) * cols + y] >= table[x * cols + (y + 1)]) {
            try ops.append(a, .{ .delete = .{ .old = old_base + x } });
            x += 1;
        } else {
            try ops.append(a, .{ .insert = .{ .new = new_base + y } });
            y += 1;
        }
    }
    while (x < mid_old.len) : (x += 1) try ops.append(a, .{ .delete = .{ .old = old_base + x } });
    while (y < mid_new.len) : (y += 1) try ops.append(a, .{ .insert = .{ .new = new_base + y } });
}

/// The runs of lines that went or came.
fn findBlocks(a: std.mem.Allocator, ops: []const Op) ![]Block {
    var blocks: std.ArrayList(Block) = .empty;
    var old_pos: usize = 0;
    var new_pos: usize = 0;
    var i: usize = 0;
    while (i < ops.len) {
        switch (ops[i]) {
            .equal => {
                old_pos += 1;
                new_pos += 1;
                i += 1;
            },
            else => {
                const start = i;
                const old_index = old_pos;
                const new_index = new_pos;
                var old_count: usize = 0;
                var new_count: usize = 0;
                while (i < ops.len) : (i += 1) {
                    switch (ops[i]) {
                        .equal => break,
                        .delete => {
                            old_count += 1;
                            old_pos += 1;
                        },
                        .insert => {
                            new_count += 1;
                            new_pos += 1;
                        },
                    }
                }
                try blocks.append(a, .{
                    .op_start = start,
                    .op_end = i,
                    .old_index = old_index,
                    .new_index = new_index,
                    .old_count = old_count,
                    .new_count = new_count,
                });
            },
        }
    }
    return blocks.items;
}

/// The difference as text: a header, then one hunk for each change.
fn render(
    a: std.mem.Allocator,
    path: []const u8,
    old_lines: []const []const u8,
    new_lines: []const []const u8,
    ops: []const Op,
) ![]const u8 {
    const blocks = try findBlocks(a, ops);
    if (blocks.len == 0) return "";

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "--- ");
    try out.appendSlice(a, path);
    try out.appendSlice(a, "\n+++ ");
    try out.appendSlice(a, path);
    try out.appendSlice(a, "\n");

    var previous_end: usize = 0;
    var i: usize = 0;
    while (i < blocks.len) {
        // Changes that are close together belong in one hunk: splitting them
        // would repeat the same context twice.
        var last = i;
        while (last + 1 < blocks.len and
            blocks[last + 1].old_index - (blocks[last].old_index + blocks[last].old_count) <= 2 * context_lines)
        {
            last += 1;
        }
        const first = blocks[i];
        const final_block = blocks[last];
        const before = @min(context_lines, first.old_index - previous_end);
        const after = @min(context_lines, old_lines.len - (final_block.old_index + final_block.old_count));
        const old_first = first.old_index - before;
        const new_first = first.new_index - before;
        const old_count = (final_block.old_index + final_block.old_count + after) - old_first;
        const new_count = (final_block.new_index + final_block.new_count + after) - new_first;
        // A hunk that only adds lines names the line it was added after,
        // which is the line before it.
        const old_start = if (old_count == 0) old_first else old_first + 1;
        const new_start = if (new_count == 0) new_first else new_first + 1;
        try out.print(a, "@@ -{d},{d} +{d},{d} @@\n", .{ old_start, old_count, new_start, new_count });

        var op = first.op_start - before;
        const op_end = final_block.op_end + after;
        while (op < op_end) {
            switch (ops[op]) {
                .equal => |line| {
                    try out.append(a, ' ');
                    try out.appendSlice(a, old_lines[line.old]);
                    try out.append(a, '\n');
                    op += 1;
                },
                else => {
                    // What went, then what came: the order a diff reads in.
                    var deleted: std.ArrayList([]const u8) = .empty;
                    var inserted: std.ArrayList([]const u8) = .empty;
                    while (op < op_end) : (op += 1) {
                        switch (ops[op]) {
                            .equal => break,
                            .delete => |line| try deleted.append(a, old_lines[line.old]),
                            .insert => |line| try inserted.append(a, new_lines[line.new]),
                        }
                    }
                    for (deleted.items) |line| {
                        try out.append(a, '-');
                        try out.appendSlice(a, line);
                        try out.append(a, '\n');
                    }
                    for (inserted.items) |line| {
                        try out.append(a, '+');
                        try out.appendSlice(a, line);
                        try out.append(a, '\n');
                    }
                },
            }
        }
        previous_end = final_block.old_index + final_block.old_count;
        i = last + 1;
    }
    return out.items;
}

/// How many lines a text has, the way the counts are read: a trailing
/// newline leaves one more line than there is text.
pub fn countLines(text: []const u8) usize {
    if (text.len == 0) return 0;
    var count: usize = 1;
    for (text) |ch| {
        if (ch == '\n') count += 1;
    }
    return count;
}

/// The text with its line breaks written the way the file writes them.
pub fn withEol(a: std.mem.Allocator, text: []const u8, eol: []const u8) []const u8 {
    // A CRLF is one break, however it was written.
    var lf = text;
    if (std.mem.indexOf(u8, text, "\r\n") != null) {
        var plain: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < text.len) {
            if (text[i] == '\r' and i + 1 < text.len and text[i + 1] == '\n') {
                plain.append(a, '\n') catch {};
                i += 2;
            } else {
                plain.append(a, text[i]) catch {};
                i += 1;
            }
        }
        lf = plain.items;
    }
    if (std.mem.eql(u8, eol, "\n")) return lf;
    if (std.mem.indexOf(u8, lf, "\n") == null) return lf;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < lf.len) {
        if (lf[i] == '\n') {
            out.appendSlice(a, eol) catch {};
            i += 1;
        } else {
            out.append(a, lf[i]) catch {};
            i += 1;
        }
    }
    return out.items;
}

/// The lines joined the way the file writes them, with the trailing line
/// break kept only if the original had one.
pub fn join(a: std.mem.Allocator, parts: []const []const u8, eol: []const u8, original: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (parts, 0..) |line, i| {
        if (i > 0) out.appendSlice(a, eol) catch {};
        out.appendSlice(a, line) catch {};
    }
    if (std.mem.endsWith(u8, original, "\n")) out.appendSlice(a, eol) catch {};
    return out.items;
}

test "a changed line shows as a line that went and one that came" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const text = try unified(a, "/tmp/f.txt", "one\ntwo\nthree\n", "one\ntwo and a half\nthree\n");
    try std.testing.expectEqualStrings(
        \\--- /tmp/f.txt
        \\+++ /tmp/f.txt
        \\@@ -1,3 +1,3 @@
        \\ one
        \\-two
        \\+two and a half
        \\ three
        \\
    , text);
}

test "a file that did not change has no diff" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try std.testing.expectEqualStrings("", try unified(a, "f.txt", "same\n", "same\n"));
}

test "a line added in the middle is shown as one added" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const text = try unified(a, "f.txt", "a\nb\n", "a\nnew\nb\n");
    try std.testing.expect(std.mem.indexOf(u8, text, "@@ -1,2 +1,3 @@") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "+new\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "-b\n") == null);
}

test "a diff too long to read is cut, and says so" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var before: std.ArrayList(u8) = .empty;
    var after: std.ArrayList(u8) = .empty;
    for (0..2000) |_| {
        try before.appendSlice(a, "line\n");
        try after.appendSlice(a, "other\n");
    }
    const text = try unified(a, "f.txt", before.items, after.items);
    try std.testing.expect(text.len <= max_diff_chars + "\n... [diff truncated]".len);
    try std.testing.expect(std.mem.endsWith(u8, text, "\n... [diff truncated]"));
}
