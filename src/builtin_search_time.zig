//! The time filters a search is given.
//!
//! A filter names a moment in one of three ways: an ISO date or date-time
//! ("2026-01-15T10:30:00Z"), a date on its own ("2026-01-15"), which is the
//! whole day, from its start for a lower bound and to its end for an upper
//! one, or a duration back from now ("7d", "24h", "30m", "2w", "3mo", "1y",
//! with an optional "ago"). Times are read as UTC.
const std = @import("std");
const Io = std.Io;
const api = @import("builtin_api.zig");

/// Whether a file falls inside the filters: the bounds are the time filters
/// themselves, the first and third of them lower bounds.
pub fn inRange(bounds: [4]?i64, mtime: i64, ctime: i64) bool {
    if (bounds[0]) |after| {
        if (mtime < after) return false;
    }
    if (bounds[1]) |before| {
        if (mtime > before) return false;
    }
    if (bounds[2]) |after| {
        if (ctime < after) return false;
    }
    if (bounds[3]) |before| {
        if (ctime > before) return false;
    }
    return true;
}

/// The moment a time filter names, in milliseconds since the epoch. Null
/// when the text is none of the three ways a moment is written.
pub fn parseBound(ctx: api.Context, text: []const u8, is_before: bool) ?i64 {
    if (parseDuration(text)) |ms| return api.millis(Io.Timestamp.now(ctx.io, .real)) - ms;
    return parseIso(text, is_before);
}

/// A duration back from now, such as 7d or 24h.
fn parseDuration(text: []const u8) ?i64 {
    var s = trim(text);
    if (s.len >= 3 and std.ascii.eqlIgnoreCase(s[s.len - 3 ..], "ago")) s = trim(s[0 .. s.len - 3]);
    var i: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    if (i == 0) return null;
    const count = std.fmt.parseInt(i64, s[0..i], 10) catch return null;
    const names = [_][]const u8{ "s", "m", "h", "d", "w", "mo", "y" };
    const sizes = [_]i64{ 1000, 60_000, 3_600_000, 86_400_000, 604_800_000, 2_592_000_000, 31_536_000_000 };
    for (names, sizes) |name, size| {
        if (std.ascii.eqlIgnoreCase(s[i..], name)) return std.math.mul(i64, count, size) catch null;
    }
    return null;
}

/// The moment an ISO date or date-time names.
fn parseIso(text: []const u8, is_before: bool) ?i64 {
    const s = trim(text);
    if (s.len < 10 or s[4] != '-' or s[7] != '-') return null;
    const year = num(s[0..4]) orelse return null;
    const month = num(s[5..7]) orelse return null;
    const day = num(s[8..10]) orelse return null;
    if (month < 1 or month > 12 or day < 1 or day > 31) return null;
    var hour: i64 = 0;
    var minute: i64 = 0;
    var second: i64 = 0;
    var rest = s[10..];
    if (rest.len > 0 and (rest[0] == 'T' or rest[0] == 't' or rest[0] == ' ')) {
        rest = rest[1..];
        if (rest.len < 5 or rest[2] != ':') return null;
        hour = num(rest[0..2]) orelse return null;
        minute = num(rest[3..5]) orelse return null;
        rest = rest[5..];
        if (rest.len > 2 and rest[0] == ':') {
            second = num(rest[1..3]) orelse return null;
            rest = rest[3..];
        }
    } else if (is_before) {
        hour = 23;
        minute = 59;
        second = 59;
    }
    if (rest.len > 0 and (rest[0] == 'Z' or rest[0] == 'z')) rest = rest[1..];
    if (rest.len != 0 or hour > 23 or minute > 59 or second > 59) return null;
    return daysFromCivil(year, month, day) * 86_400_000 + hour * 3_600_000 + minute * 60_000 + second * 1000;
}

/// The days since the epoch for a date in the Gregorian calendar.
fn daysFromCivil(year: i64, month: i64, day: i64) i64 {
    const y = year - @as(i64, if (month <= 2) 1 else 0);
    const era = @divFloor(if (y >= 0) y else y - 399, 400);
    const yoe = y - era * 400;
    const shifted = month + (if (month > 2) @as(i64, -3) else @as(i64, 9));
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + @divFloor(153 * shifted + 2, 5) + day - 1;
    return era * 146097 + doe - 719468;
}

/// A number written as digits.
fn num(text: []const u8) ?i64 {
    return std.fmt.parseInt(i64, text, 10) catch null;
}

/// Text without the space around it.
fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\r\n");
}
