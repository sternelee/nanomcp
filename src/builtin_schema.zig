//! The check every built-in tool's arguments go through before its handler
//! is reached: whether the arguments fit the tool's own schema.
//!
//! It lives apart from the rest of the contract so that each file stays
//! short, and because the check is about JSON shapes rather than about
//! tools: a tool called with arguments it does not know would be reading a
//! shape it never promised to read.
const std = @import("std");
const json = @import("json_util.zig");

/// Whether arguments fit a tool's schema. A tool that is called with
/// arguments it does not know would be reading a shape it never promised to
/// read, so the dispatch refuses them before the handler sees them.
pub fn validateArgs(schema: json.Value, args: json.Value) bool {
    return fits(schema, args);
}

fn fits(schema: json.Value, value: json.Value) bool {
    if (json.getString(schema, "type")) |kind| {
        const right = switch (value) {
            .string => std.mem.eql(u8, kind, "string"),
            .integer => std.mem.eql(u8, kind, "integer"),
            .bool => std.mem.eql(u8, kind, "boolean"),
            .array => std.mem.eql(u8, kind, "array"),
            .object => std.mem.eql(u8, kind, "object"),
            else => false,
        };
        if (!right) return false;
    }

    if (json.getArray(schema, "enum")) |allowed| {
        var found = false;
        for (allowed.items) |candidate| {
            if (candidate == .string and value == .string and
                std.mem.eql(u8, candidate.string, value.string)) found = true;
        }
        if (!found) return false;
    }

    switch (value) {
        .integer => |n| {
            if (json.getInt(schema, "minimum")) |least| {
                if (n < least) return false;
            }
            if (json.getInt(schema, "maximum")) |most| {
                if (n > most) return false;
            }
        },
        .string => |s| {
            if (json.getInt(schema, "minLength")) |least| {
                if (@as(i64, @intCast(s.len)) < least) return false;
            }
            if (json.getInt(schema, "maxLength")) |most| {
                if (@as(i64, @intCast(s.len)) > most) return false;
            }
        },
        .array => |items| {
            if (json.getInt(schema, "minItems")) |least| {
                if (@as(i64, @intCast(items.items.len)) < least) return false;
            }
            if (json.getInt(schema, "maxItems")) |most| {
                if (@as(i64, @intCast(items.items.len)) > most) return false;
            }
            if (json.get(schema, "items")) |item_schema| {
                for (items.items) |item| {
                    if (!fits(item_schema, item)) return false;
                }
            }
        },
        .object => |object| {
            if (json.getArray(schema, "required")) |required| {
                for (required.items) |name| {
                    if (name != .string) continue;
                    if (object.get(name.string) == null) return false;
                }
            }
            const properties = json.getObject(schema, "properties");
            // Only a schema that says so refuses a field it does not name:
            // `additionalProperties: false` is a promise, and its absence is
            // not one.
            const closed = blk: {
                const extra = json.get(schema, "additionalProperties") orelse break :blk false;
                break :blk extra == .bool and !extra.bool;
            };
            if (closed and properties != null) {
                var it = object.iterator();
                while (it.next()) |field| {
                    if (properties.?.get(field.key_ptr.*) == null) return false;
                }
            }
            if (properties) |known| {
                var it = known.iterator();
                while (it.next()) |field| {
                    const given = object.get(field.key_ptr.*) orelse continue;
                    if (!fits(field.value_ptr.*, given)) return false;
                }
            }
        },
        else => {},
    }
    return true;
}

test "a tool is described by its schema, and arguments are checked against it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const schema = try json.parse(a,
        \\{"type":"object","properties":{"path":{"type":"string","minLength":1},
        \\ "depth":{"type":"integer","minimum":1,"maximum":3},
        \\ "mode":{"type":"string","enum":["a","b"]},
        \\ "edits":{"type":"array","minItems":1,"items":{"type":"object",
        \\   "properties":{"old":{"type":"string"}},"required":["old"],"additionalProperties":false}}},
        \\ "required":["path"],"additionalProperties":false}
    );

    const good_text =
        \\{"path":"x","depth":2,"mode":"a","edits":[{"old":"y"}]}
    ;
    const unknown_text =
        \\{"path":"x","other":1}
    ;
    const wrong_kind_text =
        \\{"path":1}
    ;
    const out_of_range_text =
        \\{"path":"x","depth":9}
    ;
    const outside_enum_text =
        \\{"path":"x","mode":"c"}
    ;
    const bad_item_text =
        \\{"path":"x","edits":[{"new":"y"}]}
    ;
    const no_items_text =
        \\{"path":"x","edits":[]}
    ;

    try std.testing.expect(validateArgs(schema, try json.parse(a, good_text)));
    // The one required field is what an empty call lacks.
    try std.testing.expect(!validateArgs(schema, try json.parse(a, "{}")));
    // A field the schema does not name, a value of the wrong kind, one out of
    // range and one outside the enum are each refused.
    try std.testing.expect(!validateArgs(schema, try json.parse(a, unknown_text)));
    try std.testing.expect(!validateArgs(schema, try json.parse(a, wrong_kind_text)));
    try std.testing.expect(!validateArgs(schema, try json.parse(a, out_of_range_text)));
    try std.testing.expect(!validateArgs(schema, try json.parse(a, outside_enum_text)));
    // So is an item of an array that does not fit the item schema.
    try std.testing.expect(!validateArgs(schema, try json.parse(a, bad_item_text)));
    try std.testing.expect(!validateArgs(schema, try json.parse(a, no_items_text)));
}
