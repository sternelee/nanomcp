//! The names a search matches, and how well they fit.
//!
//! A glob is matched over the whole of a name: a star stands for any run of
//! characters but a slash, a double star for any run at all, a double star
//! before a slash for any number of folders, and a question mark for one
//! character. The case of a name does not matter.
const std = @import("std");

/// Whether a glob matches a whole name.
pub fn globMatch(pattern: []const u8, name: []const u8) bool {
    return step(pattern, name, 0, 0);
}

/// Matches the rest of the pattern at a place in the name.
fn step(pattern: []const u8, name: []const u8, pi: usize, ni: usize) bool {
    if (pi >= pattern.len) return ni >= name.len;
    const ch = pattern[pi];
    if (ch == '*') {
        // A double star before a slash stands for any number of folders,
        // and for none at all.
        if (pi + 2 < pattern.len and pattern[pi + 1] == '*' and pattern[pi + 2] == '/') {
            var i = ni;
            while (true) {
                if (step(pattern, name, pi + 3, i)) return true;
                while (i < name.len and name[i] != '/') i += 1;
                if (i >= name.len) return false;
                i += 1;
            }
        }
        const wide = pi + 1 < pattern.len and pattern[pi + 1] == '*';
        const skip: usize = if (wide) 2 else 1;
        var i = ni;
        while (true) {
            if (step(pattern, name, pi + skip, i)) return true;
            if (i >= name.len or (!wide and name[i] == '/')) return false;
            i += 1;
        }
    }
    if (ch == '?') {
        if (ni >= name.len or name[ni] == '/') return false;
        return step(pattern, name, pi + 1, ni + 1);
    }
    if (ni >= name.len or std.ascii.toLower(name[ni]) != std.ascii.toLower(ch)) return false;
    return step(pattern, name, pi + 1, ni + 1);
}

/// How well a name fits the pattern: the closer it is, the better it is.
pub fn relevanceScore(pattern: []const u8, rel: []const u8, depth: usize) f64 {
    if (pattern.len == 0) return 0;
    const name = std.fs.path.basename(rel);
    const score: f64 = if (std.ascii.eqlIgnoreCase(name, pattern))
        1000
    else if (std.ascii.startsWithIgnoreCase(name, pattern))
        500
    else if (indexOfIgnoreCase(name, pattern) != null)
        250
    else if (indexOfIgnoreCase(rel, pattern) != null)
        100
    else
        0;
    return score - @as(f64, @floatFromInt(depth)) * 10 - @as(f64, @floatFromInt(rel.len)) * 0.1;
}

/// Where a piece of text sits in another, when case does not matter.
pub fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > haystack.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

test "a glob matches a whole name" {
    const stars = "*.zig";
    try std.testing.expect(globMatch(stars, "main.zig"));
    try std.testing.expect(!globMatch(stars, "src/main.zig"));
    try std.testing.expect(!globMatch(stars, "main.zigx"));

    const deep = "src/**/x.zig";
    try std.testing.expect(globMatch(deep, "src/a/b/x.zig"));
    try std.testing.expect(globMatch(deep, "src/x.zig"));
    try std.testing.expect(!globMatch(deep, "lib/x.zig"));

    const one = "a?c.txt";
    try std.testing.expect(globMatch(one, "abc.txt"));
    try std.testing.expect(!globMatch(one, "abbc.txt"));

    const plain = "main.zig";
    try std.testing.expect(globMatch(plain, "MAIN.ZIG"));
    try std.testing.expect(!globMatch(plain, "main.zigx"));
}

test "a name that is the pattern fits it best, and the one that only holds it fits worst" {
    const exact = relevanceScore("main.zig", "main.zig", 1);
    const prefix = relevanceScore("main.zig", "main.zigx", 1);
    const holds = relevanceScore("main.zig", "xmain.zigx", 1);
    const in_path = relevanceScore("main.zig", "main.zig/other.txt", 1);
    try std.testing.expect(exact > prefix);
    try std.testing.expect(prefix > holds);
    try std.testing.expect(holds > in_path);
    // A name that is deeper in the tree is a worse fit.
    try std.testing.expect(exact > relevanceScore("main.zig", "main.zig", 2));
}
