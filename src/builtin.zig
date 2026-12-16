//! The gateway's own tools: what they are, which of them are on, and how a
//! call reaches one.
//!
//! A built-in tool runs in this process, on the machine the gateway runs on,
//! so an agent that can reach the gateway could read and change that machine.
//! Each tier is therefore off until the user turns it on, and the switch is
//! checked here, in one place: a handler never asks whether it is allowed.
const std = @import("std");
const Io = std.Io;
const json = @import("json_util.zig");
const api = @import("builtin_api.zig");
const config = @import("config.zig");
const access = @import("access.zig");
const tools_mod = @import("tools.zig");
const fs_tools = @import("builtin_fs.zig");
const search_tools = @import("builtin_search.zig");
const edit_tools = @import("builtin_edit.zig");
const patch_tools = @import("builtin_patch.zig");
const transfer_tools = @import("builtin_transfer.zig");
const exec_tools = @import("builtin_exec.zig");

/// What a client calls a built-in tool: the gateway's own prefix, so a name
/// says where it came from as an upstream's does.
pub const prefix = "gateway" ++ tools_mod.separator;

/// The modules that offer tools, in the order a client is offered them.
const modules = .{ fs_tools.tools, search_tools.tools, edit_tools.tools, patch_tools.tools, transfer_tools.tools, exec_tools.tools };

const tool_list: [countTools(modules)]api.Tool = blk: {
    var out: [countTools(modules)]api.Tool = undefined;
    var at: usize = 0;
    for (modules) |part| {
        for (part) |tool| {
            out[at] = tool;
            at += 1;
        }
    }
    // Handed back by value: a global may not point into a comptime variable.
    break :blk out;
};

/// Every built-in tool, in the order a client is offered them.
pub const all: []const api.Tool = &tool_list;

/// The tiers in the order a page shows them: what an agent may look at
/// first, then what it may change, then what it may run.
pub const tiers = [_]api.Tier{ .read, .write, .shell, .unsafe_shell };

/// The id a client's rule uses to keep that client off one tier. A server id
/// can never look like one, since an id with a colon in it is refused when the
/// configuration is read, so the two kinds of denial cannot be confused.
pub fn tierId(tier: api.Tier) []const u8 {
    return switch (tier) {
        .read => "builtin:read",
        .write => "builtin:write",
        .shell => "builtin:shell",
        .unsafe_shell => "builtin:unsafe_shell",
    };
}

/// The tier an id names, or null when the id is not one of ours.
pub fn tierFromId(id: []const u8) ?api.Tier {
    for (tiers) |tier| {
        if (std.mem.eql(u8, tierId(tier), id)) return tier;
    }
    return null;
}

fn countTools(parts: anytype) usize {
    var n: usize = 0;
    inline for (parts) |part| n += part.len;
    return n;
}

/// The tool a client named, or null when no built-in tool goes by that name.
pub fn find(name: []const u8) ?api.Tool {
    if (!std.mem.startsWith(u8, name, prefix)) return null;
    const bare = name[prefix.len..];
    for (all) |tool| {
        if (std.mem.eql(u8, tool.name, bare)) return tool;
    }
    return null;
}

/// Whether the tier a tool belongs to is on.
pub fn tierOn(tools: config.BuiltinTools, tier: api.Tier) bool {
    return switch (tier) {
        .read => tools.read,
        .write => tools.write,
        .shell => tools.shell,
        .unsafe_shell => tools.unsafe_shell,
    };
}

/// The tools a client is offered: the ones whose tier the user turned on
/// and that this client is allowed to use. No client is allowed a tier until
/// its rule names it, so the list is empty until one does.
pub fn enabled(a: std.mem.Allocator, tools: config.BuiltinTools, allowed: []const []const u8) []const api.Tool {
    var out: std.ArrayList(api.Tool) = .empty;
    for (all) |tool| {
        if (!tierOn(tools, tool.tier)) continue;
        if (!access.names(allowed, tierId(tool.tier))) continue;
        out.append(a, tool) catch {};
    }
    return out.items;
}

/// Whether one of the gateway's own tools answers a call under that name, so
/// that an upstream tool of the same name is never reached and is not offered
/// twice. A tool whose tier is off, or that this client is kept away from, is
/// not one of them: the upstream's own tool is then what the client gets.
pub fn shadows(own: []const api.Tool, name: []const u8) bool {
    const found = find(name) orelse return false;
    for (own) |tool| {
        if (std.mem.eql(u8, found.name, tool.name)) return true;
    }
    return false;
}

/// One tool as a client is offered it, or null when its schema cannot be read.
pub fn describe(a: std.mem.Allocator, tool: api.Tool) ?json.Value {
    const schema = json.parse(a, tool.schema) catch return null;
    const name = std.fmt.allocPrint(a, "{s}{s}", .{ prefix, tool.name }) catch return null;
    var out: json.J = .object(a);
    out.put("name", .str(a, name));
    out.put("title", .str(a, tool.title));
    out.put("description", .str(a, tool.description));
    out.put("inputSchema", .from(a, schema));
    return out.v;
}

/// The result of calling a built-in tool, or null when the name is not one of
/// them. A refusal is a tool error rather than a protocol one, so the model
/// that called it sees why and can do something else.
pub fn answer(
    ctx: api.Context,
    tools: config.BuiltinTools,
    allowed: []const []const u8,
    name: []const u8,
    args: ?json.Value,
) ?json.Value {
    const tool = find(name) orelse return null;
    if (!tierOn(tools, tool.tier)) {
        return api.toResult(ctx.a, api.fail(ctx, "{s} is not enabled in Built-in tools", .{name}));
    }
    // A tier is off for a client until its rule names it, so a client that
    // never turned it on is refused in the same words a client kept off a
    // server is.
    if (!access.names(allowed, tierId(tool.tier))) {
        return api.toResult(ctx.a, api.fail(ctx, "{s} is not available to this client", .{name}));
    }
    const schema = json.parse(ctx.a, tool.schema) catch {
        return api.toResult(ctx.a, api.fail(ctx, "the schema of {s} could not be read", .{name}));
    };
    // A call with no arguments at all is a call with none of the optional
    // ones, which a tool that needs nothing is happy to take.
    const empty: json.J = .object(ctx.a);
    const arguments = if (args) |given| (if (given == .null) empty.v else given) else empty.v;
    if (!api.validateArgs(schema, arguments)) {
        return api.toResult(ctx.a, api.fail(ctx, "Invalid tool arguments.", .{}));
    }

    // Starting a program is held under one lock, so the switch that lets
    // run_command go outside the safe list cannot be seen half-turned by a
    // call on another thread.
    if (tool.tier == .shell or tool.tier == .unsafe_shell) {
        exec_mu.lockUncancelable(ctx.io);
        defer exec_mu.unlock(ctx.io);
        // That switch is the unsafe tier's, so a client whose rule does not
        // name that tier starts only the programs on the safe list, as
        // everyone does while the tier is off.
        exec_tools.allow_unsafe = tools.unsafe_shell and access.names(allowed, tierId(.unsafe_shell));
        defer exec_tools.allow_unsafe = false;
        return api.toResult(ctx.a, tool.call(ctx, arguments));
    }
    return api.toResult(ctx.a, tool.call(ctx, arguments));
}

var exec_mu: Io.Mutex = .init;

test "every built-in tool is named once, and its schema can be read" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    try std.testing.expect(all.len >= 9);
    for (all, 0..) |tool, i| {
        try std.testing.expect(tool.name.len > 0);
        try std.testing.expect(tool.description.len > 0);
        for (all[0..i]) |earlier| {
            try std.testing.expect(!std.mem.eql(u8, earlier.name, tool.name));
        }
        const described = describe(a, tool) orelse return error.SchemaUnreadable;
        const name = json.getString(described, "name").?;
        try std.testing.expect(std.mem.startsWith(u8, name, prefix));
        try std.testing.expect(std.mem.endsWith(u8, name, tool.name));
        // A schema nobody can read would make every call to the tool fail.
        try std.testing.expect(json.isObject(json.get(described, "inputSchema").?));
        // The names an agent calls are the ones the reference project uses.
        try std.testing.expect(find(name) != null);
    }
    try std.testing.expect(find("gateway__no_such_tool") == null);
    try std.testing.expect(find("filesystem__read_file") == null);
}

test "a tool is offered only while its tier is on" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const every: []const []const u8 = &.{ "builtin:read", "builtin:write", "builtin:shell", "builtin:unsafe_shell" };
    const nothing: config.BuiltinTools = .{};
    try std.testing.expectEqual(@as(usize, 0), enabled(a, nothing, every).len);

    const reading: config.BuiltinTools = .{ .read = true };
    const offered = enabled(a, reading, every);
    try std.testing.expect(offered.len > 0);
    for (offered) |tool| try std.testing.expectEqual(api.Tier.read, tool.tier);
    // A client no rule names is offered none of them, even while the tier is
    // on for the gateway.
    try std.testing.expectEqual(@as(usize, 0), enabled(a, reading, &.{}).len);
    // The tools of the tiers that are off stay out of the list.
    for (all) |tool| {
        if (tool.tier == .read) continue;
        const name = try std.fmt.allocPrint(a, "{s}{s}", .{ prefix, tool.name });
        try std.testing.expect(find(name).?.tier != .read);
    }
}

test "a call to a tool whose tier is off is refused, and one that fits its schema runs" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const ctx: api.Context = .{ .a = a, .io = std.testing.io };
    const read_tier: []const []const u8 = &.{"builtin:read"};

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try Io.Dir.cwd().createDirPath(std.testing.io, dir);
    const file = try std.fs.path.join(a, &.{ dir, "note.txt" });
    try api.writeWholeFile(ctx, file, "hello\n", .overwrite);

    var args: json.J = .object(a);
    args.put("path", .str(a, file));

    // Nothing is on, so the call never reaches the handler.
    const refused = answer(ctx, .{}, read_tier, "gateway__read_file", args.v).?;
    try std.testing.expect(json.getBool(refused, "isError").?);
    const refused_text = json.getString(json.getArray(refused, "content").?.items[0], "text").?;
    try std.testing.expect(std.mem.indexOf(u8, refused_text, "not enabled") != null);

    // With the tier on, the same call reads the file.
    const read = answer(ctx, .{ .read = true }, read_tier, "gateway__read_file", args.v).?;
    try std.testing.expect(!json.getBool(read, "isError").?);
    const text = json.getString(json.getArray(read, "content").?.items[0], "text").?;
    try std.testing.expect(std.mem.indexOf(u8, text, "hello") != null);

    // With the tier on but no rule naming it, the call is refused before the
    // handler: a client gets none of them until it is given one.
    const unnamed = answer(ctx, .{ .read = true }, &.{}, "gateway__read_file", args.v).?;
    try std.testing.expect(json.getBool(unnamed, "isError").?);
    try std.testing.expectEqualStrings(
        "gateway__read_file is not available to this client",
        json.getString(json.getArray(unnamed, "content").?.items[0], "text").?,
    );

    // Arguments the schema does not allow are refused before the handler.
    var wrong: json.J = .object(a);
    wrong.put("path", .str(a, file));
    wrong.put("nonsense", .int(a, 1));
    const invalid = answer(ctx, .{ .read = true }, read_tier, "gateway__read_file", wrong.v).?;
    try std.testing.expect(json.getBool(invalid, "isError").?);
    try std.testing.expectEqualStrings(
        "Invalid tool arguments.",
        json.getString(json.getArray(invalid, "content").?.items[0], "text").?,
    );

    // A name that is not a built-in tool at all is left to the upstream path.
    try std.testing.expect(answer(ctx, .{ .read = true }, read_tier, "filesystem__read_file", args.v) == null);
}

test "a client kept off a tier is offered none of its tools, and its calls are refused" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const ctx: api.Context = .{ .a = a, .io = std.testing.io };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try Io.Dir.cwd().createDirPath(std.testing.io, dir);
    const file = try std.fs.path.join(a, &.{ dir, "note.txt" });
    try api.writeWholeFile(ctx, file, "hello\n", .overwrite);
    var args: json.J = .object(a);
    args.put("path", .str(a, file));

    // Every tier has an id a rule can name, and only those ids name a tier.
    for (tiers) |tier| {
        try std.testing.expectEqual(tier, tierFromId(tierId(tier)).?);
    }
    try std.testing.expect(tierFromId("s1") == null);
    try std.testing.expect(tierFromId("builtin:nothing") == null);

    const reading: config.BuiltinTools = .{ .read = true };
    const allowed = [_][]const u8{"builtin:read"};

    // A rule that names the tier offers its tools to that client...
    try std.testing.expect(enabled(a, reading, &allowed).len > 0);
    // ...while one that does not names it at all is offered none, and its
    // call is refused though the tier is on for the gateway.
    try std.testing.expectEqual(@as(usize, 0), enabled(a, reading, &.{}).len);
    const refused = answer(ctx, reading, &.{}, "gateway__read_file", args.v).?;
    try std.testing.expect(json.getBool(refused, "isError").?);
    try std.testing.expectEqualStrings(
        "gateway__read_file is not available to this client",
        json.getString(json.getArray(refused, "content").?.items[0], "text").?,
    );
    const allowed_answer = answer(ctx, reading, &allowed, "gateway__read_file", args.v).?;
    try std.testing.expect(!json.getBool(allowed_answer, "isError").?);
}
