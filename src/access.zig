//! Which servers each client may use: the gateway's per-client restrictions.
//!
//! A client is the name it gives itself in `initialize`, so a rule reads
//! "this client may not use these servers". A server is allowed until a rule
//! denies it; a tier of the gateway's own tools is the other way round: it
//! is off until a rule names it, so a client gets none of them until the
//! user says so. For servers, a client that gives no name is never
//! restricted: that switch is a way to keep one agent off a server, not a
//! security boundary.
const std = @import("std");

/// One client's restrictions.
pub const Rule = struct {
    /// The name the client gives in `initialize`, as the user typed it.
    client: []const u8 = "",
    /// The ids of the servers this client may not use.
    denied: []const []const u8 = &.{},
    /// The tiers of the gateway's own tools this client may use, by their
    /// `builtin:<tier>` ids. Empty means none of them, not all of them.
    tiers: []const []const u8 = &.{},
};

/// What a change to the rules produced.
pub const Update = struct {
    /// The rules after the change; the same slice when nothing changed.
    rules: []const Rule,
    changed: bool,
};

/// Whether two names are the same client. The padding a user typed is
/// ignored, and so is the case: "Codex" and "codex" are one client.
pub fn sameClient(left: []const u8, right: []const u8) bool {
    return std.ascii.eqlIgnoreCase(
        std.mem.trim(u8, left, " \t\r\n"),
        std.mem.trim(u8, right, " \t\r\n"),
    );
}

/// Whether a list of ids names this one.
pub fn names(list: []const []const u8, id: []const u8) bool {
    for (list) |have| {
        if (std.mem.eql(u8, have, id)) return true;
    }
    return false;
}

/// Whether a server is in a list of denied ones.
pub fn isDenied(list: []const []const u8, server_id: []const u8) bool {
    return names(list, server_id);
}

/// Whether a client may not use a server.
pub fn denied(rules: []const Rule, client: []const u8, server_id: []const u8) bool {
    for (rules) |rule| {
        if (sameClient(rule.client, client) and isDenied(rule.denied, server_id)) return true;
    }
    return false;
}

/// Whether a rule names a client, whether or not it denies anything yet.
pub fn hasRule(rules: []const Rule, client: []const u8) bool {
    for (rules) |rule| {
        if (sameClient(rule.client, client)) return true;
    }
    return false;
}

/// The servers a client may not use: every one the rules of that name deny.
/// The ids are borrowed from the rules, which live as long as the
/// configuration; the slice itself comes from `a`.
pub fn deniedServers(a: std.mem.Allocator, rules: []const Rule, client: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (rules) |rule| {
        if (!sameClient(rule.client, client)) continue;
        for (rule.denied) |id| {
            if (!isDenied(out.items, id)) try out.append(a, id);
        }
    }
    return out.toOwnedSlice(a);
}

/// Whether a client may use a tier of the gateway's own tools. Unlike a
/// server, a tier is not allowed until a rule names it, so no client has any
/// of them until the user turns one on for it.
pub fn tierAllowed(rules: []const Rule, client: []const u8, tier_id: []const u8) bool {
    for (rules) |rule| {
        if (sameClient(rule.client, client) and names(rule.tiers, tier_id)) return true;
    }
    return false;
}

/// The tiers of the gateway's own tools a client may use: every one its rule
/// names, each once. Nothing is borrowed from a caller, so an empty list and
/// a list of none look the same to the caller.
pub fn allowedTiers(a: std.mem.Allocator, rules: []const Rule, client: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (rules) |rule| {
        if (!sameClient(rule.client, client)) continue;
        for (rule.tiers) |id| {
            if (!names(out.items, id)) try out.append(a, id);
        }
    }
    return out.toOwnedSlice(a);
}

/// The clients the gateway knows: those a rule names, then those that have
/// connected, each once. The names are borrowed; the slice comes from `a`.
pub fn clients(a: std.mem.Allocator, rules: []const Rule, known: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (rules) |rule| try addOnce(a, &out, rule.client);
    for (known) |name| try addOnce(a, &out, name);
    return out.toOwnedSlice(a);
}

fn addOnce(a: std.mem.Allocator, out: *std.ArrayList([]const u8), name: []const u8) !void {
    const trimmed = std.mem.trim(u8, name, " \t\r\n");
    if (trimmed.len == 0) return;
    for (out.items) |have| {
        if (sameClient(have, trimmed)) return;
    }
    try out.append(a, trimmed);
}

/// The rules with a server denied or allowed for a client. A rule left
/// naming neither a server nor a tier is dropped, since it says nothing any
/// more. The strings are copied into `a`; the rules handed in are left as
/// they are.
pub fn setDenied(
    a: std.mem.Allocator,
    rules: []const Rule,
    client: []const u8,
    server_id: []const u8,
    deny: bool,
) !Update {
    const name = std.mem.trim(u8, client, " \t\r\n");
    if (name.len == 0 or server_id.len == 0) return .{ .rules = rules, .changed = false };

    var index: ?usize = null;
    for (rules, 0..) |rule, i| {
        if (sameClient(rule.client, name)) {
            index = i;
            break;
        }
    }
    const current: []const []const u8 = if (index) |i| rules[i].denied else &.{};
    if (isDenied(current, server_id) == deny) return .{ .rules = rules, .changed = false };

    var denied_ids: std.ArrayList([]const u8) = .empty;
    for (current) |id| {
        if (deny or !std.mem.eql(u8, id, server_id)) try denied_ids.append(a, id);
    }
    if (deny) try denied_ids.append(a, try a.dupe(u8, server_id));

    // A rule that names tiers is kept even when it denies no server: the
    // tiers are a list of their own and do not turn on with the server's.
    const tiers: []const []const u8 = if (index) |i| rules[i].tiers else &.{};

    var out: std.ArrayList(Rule) = .empty;
    for (rules, 0..) |rule, i| {
        if (index != null and i == index.?) continue;
        try out.append(a, rule);
    }
    if (denied_ids.items.len > 0 or tiers.len > 0) {
        try out.append(a, .{ .client = try a.dupe(u8, name), .denied = denied_ids.items, .tiers = tiers });
    }
    return .{ .rules = try out.toOwnedSlice(a), .changed = true };
}

/// The rules with a tier of the gateway's own tools allowed or taken away for
/// a client. A rule left naming neither a server nor a tier is dropped. The
/// strings are copied into `a`; the rules handed in are left as they are.
pub fn setTierAllowed(
    a: std.mem.Allocator,
    rules: []const Rule,
    client: []const u8,
    tier_id: []const u8,
    allow: bool,
) !Update {
    const name = std.mem.trim(u8, client, " \t\r\n");
    if (name.len == 0 or tier_id.len == 0) return .{ .rules = rules, .changed = false };

    var index: ?usize = null;
    for (rules, 0..) |rule, i| {
        if (sameClient(rule.client, name)) {
            index = i;
            break;
        }
    }
    const current: []const []const u8 = if (index) |i| rules[i].tiers else &.{};
    if (names(current, tier_id) == allow) return .{ .rules = rules, .changed = false };

    var tiers: std.ArrayList([]const u8) = .empty;
    for (current) |id| {
        if (allow or !std.mem.eql(u8, id, tier_id)) try tiers.append(a, id);
    }
    if (allow) try tiers.append(a, try a.dupe(u8, tier_id));

    const denied_ids: []const []const u8 = if (index) |i| rules[i].denied else &.{};

    var out: std.ArrayList(Rule) = .empty;
    for (rules, 0..) |rule, i| {
        if (index != null and i == index.?) continue;
        try out.append(a, rule);
    }
    if (tiers.items.len > 0 or denied_ids.len > 0) {
        try out.append(a, .{ .client = try a.dupe(u8, name), .denied = denied_ids, .tiers = tiers.items });
    }
    return .{ .rules = try out.toOwnedSlice(a), .changed = true };
}

/// The rules that also name a client, so its switches show before it has
/// connected. A client a rule already names is left as it is.
pub fn addClient(a: std.mem.Allocator, rules: []const Rule, client: []const u8) !Update {
    const name = std.mem.trim(u8, client, " \t\r\n");
    if (name.len == 0) return .{ .rules = rules, .changed = false };
    for (rules) |rule| {
        if (sameClient(rule.client, name)) return .{ .rules = rules, .changed = false };
    }
    var out: std.ArrayList(Rule) = .empty;
    try out.appendSlice(a, rules);
    try out.append(a, .{ .client = try a.dupe(u8, name), .denied = &.{} });
    return .{ .rules = try out.toOwnedSlice(a), .changed = true };
}

/// The rules without the ones that name a client.
pub fn forgetClient(a: std.mem.Allocator, rules: []const Rule, client: []const u8) !Update {
    const name = std.mem.trim(u8, client, " \t\r\n");
    var out: std.ArrayList(Rule) = .empty;
    for (rules) |rule| {
        if (sameClient(rule.client, name)) continue;
        try out.append(a, rule);
    }
    if (out.items.len == rules.len) return .{ .rules = rules, .changed = false };
    return .{ .rules = try out.toOwnedSlice(a), .changed = true };
}

test "a client is the same one whatever its case and padding" {
    try std.testing.expect(sameClient("Codex", "codex"));
    try std.testing.expect(sameClient("  codex  ", "CODEX"));
    try std.testing.expect(!sameClient("codex", "claude-code"));
    try std.testing.expect(!sameClient("codex", ""));
}

test "a server is denied to the client its rule names, and to nobody else" {
    const rules = [_]Rule{
        .{ .client = "codex", .denied = &.{"computer-use"} },
        .{ .client = "claude-code", .denied = &.{ "browser", "computer-use" } },
    };
    try std.testing.expect(denied(&rules, "Codex", "computer-use"));
    try std.testing.expect(!denied(&rules, "Codex", "browser"));
    try std.testing.expect(denied(&rules, "claude-code", "browser"));
    // A client no rule names is not restricted, and neither is one that
    // never gave a name at all.
    try std.testing.expect(!denied(&rules, "cursor", "computer-use"));
    try std.testing.expect(!denied(&rules, "", "computer-use"));
    try std.testing.expect(!denied(&.{}, "codex", "computer-use"));
}

test "the denied servers of a client are the ones every rule of that name denies" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const rules = [_]Rule{
        .{ .client = "Codex", .denied = &.{"computer-use"} },
        .{ .client = "codex", .denied = &.{ "browser", "computer-use" } },
        .{ .client = "cursor", .denied = &.{"browser"} },
    };
    const list = try deniedServers(a, &rules, "codex");
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expect(isDenied(list, "computer-use"));
    try std.testing.expect(isDenied(list, "browser"));
    // A client without a rule is denied nothing, which is an empty list
    // rather than a missing one.
    try std.testing.expectEqual(@as(usize, 0), (try deniedServers(a, &rules, "cline")).len);
}

test "denying and allowing a server rewrites the rules" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // The first rule names a client nobody has written down yet.
    var rules: []const Rule = &.{};
    const first = try setDenied(a, rules, "codex", "computer-use", true);
    try std.testing.expect(first.changed);
    rules = first.rules;
    try std.testing.expectEqual(@as(usize, 1), rules.len);
    try std.testing.expectEqualStrings("codex", rules[0].client);
    try std.testing.expect(denied(rules, "codex", "computer-use"));

    // Denying it twice changes nothing, and a second server joins the first.
    const again = try setDenied(a, rules, "Codex", "computer-use", true);
    try std.testing.expect(!again.changed);
    try std.testing.expect(again.rules.ptr == rules.ptr);
    const second = try setDenied(a, rules, "codex", "browser", true);
    try std.testing.expect(second.changed);
    rules = second.rules;
    try std.testing.expectEqual(@as(usize, 2), rules[0].denied.len);

    // Allowing one leaves the other; allowing the last drops the rule, which
    // then says nothing at all.
    const half = try setDenied(a, rules, "codex", "browser", false);
    try std.testing.expect(half.changed);
    rules = half.rules;
    try std.testing.expectEqual(@as(usize, 1), rules.len);
    try std.testing.expect(!denied(rules, "codex", "browser"));
    const none = try setDenied(a, rules, "codex", "computer-use", false);
    try std.testing.expect(none.changed);
    try std.testing.expectEqual(@as(usize, 0), none.rules.len);

    // Nothing is named without a client name or a server.
    try std.testing.expect(!(try setDenied(a, &.{}, "  ", "s1", true)).changed);
    try std.testing.expect(!(try setDenied(a, &.{}, "codex", "", true)).changed);
}

test "a client can be named before it connects, and forgotten again" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const added = try addClient(a, &.{}, "  Codex ");
    try std.testing.expect(added.changed);
    try std.testing.expectEqualStrings("Codex", added.rules[0].client);
    try std.testing.expectEqual(@as(usize, 0), added.rules[0].denied.len);

    // A client that is already named is not named twice, whatever its case.
    const twice = try addClient(a, added.rules, "codex");
    try std.testing.expect(!twice.changed);
    try std.testing.expect(!(try addClient(a, &.{}, " ")).changed);
    try std.testing.expect(hasRule(added.rules, "CODEX"));
    try std.testing.expect(!hasRule(added.rules, "cursor"));

    const with_denial = try setDenied(a, added.rules, "codex", "s1", true);
    const forgotten = try forgetClient(a, with_denial.rules, "CODEX");
    try std.testing.expect(forgotten.changed);
    try std.testing.expectEqual(@as(usize, 0), forgotten.rules.len);
    try std.testing.expect(!(try forgetClient(a, forgotten.rules, "codex")).changed);
}

test "a tier is off until a rule names it for the client" {
    const rules = [_]Rule{
        .{ .client = "codex", .denied = &.{"computer-use"}, .tiers = &.{"builtin:read"} },
        .{ .client = "claude-code", .tiers = &.{ "builtin:read", "builtin:shell" } },
    };
    try std.testing.expect(tierAllowed(&rules, "Codex", "builtin:read"));
    try std.testing.expect(!tierAllowed(&rules, "Codex", "builtin:shell"));
    try std.testing.expect(tierAllowed(&rules, "claude-code", "builtin:shell"));
    // No rule names a tier for it, so it gets none of the gateway's tools,
    // whatever its servers may be.
    try std.testing.expect(!tierAllowed(&rules, "cursor", "builtin:read"));
    try std.testing.expect(!tierAllowed(&rules, "", "builtin:read"));
    try std.testing.expect(!tierAllowed(&.{}, "codex", "builtin:read"));
}

test "the tiers a client may use are the ones its rules name, each once" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const rules = [_]Rule{
        .{ .client = "Codex", .tiers = &.{"builtin:read"} },
        .{ .client = "codex", .tiers = &.{ "builtin:read", "builtin:shell" } },
    };
    const list = try allowedTiers(a, &rules, "codex");
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expect(names(list, "builtin:read"));
    try std.testing.expect(names(list, "builtin:shell"));
    try std.testing.expectEqual(@as(usize, 0), (try allowedTiers(a, &rules, "cline")).len);
}

test "allowing a tier rewrites the rules and keeps the denied servers" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // Deny a server first, then allow a tier: the rule carries both, and
    // clearing the server leaves the tier in place.
    var rules = (try setDenied(a, &.{}, "codex", "computer-use", true)).rules;
    const allowed = try setTierAllowed(a, rules, "Codex", "builtin:read", true);
    try std.testing.expect(allowed.changed);
    rules = allowed.rules;
    try std.testing.expectEqual(@as(usize, 1), rules.len);
    try std.testing.expect(denied(rules, "codex", "computer-use"));
    try std.testing.expect(tierAllowed(rules, "codex", "builtin:read"));

    // Allowing it twice changes nothing.
    const again = try setTierAllowed(a, rules, "codex", "builtin:read", true);
    try std.testing.expect(!again.changed);
    try std.testing.expect(again.rules.ptr == rules.ptr);

    const unblocked = try setDenied(a, rules, "codex", "computer-use", false);
    try std.testing.expect(unblocked.changed);
    rules = unblocked.rules;
    try std.testing.expectEqual(@as(usize, 1), rules.len);
    try std.testing.expect(!denied(rules, "codex", "computer-use"));
    try std.testing.expect(tierAllowed(rules, "codex", "builtin:read"));

    // Taking the last tier away drops the rule, which names nothing then.
    const none = try setTierAllowed(a, rules, "codex", "builtin:read", false);
    try std.testing.expect(none.changed);
    try std.testing.expectEqual(@as(usize, 0), none.rules.len);

    // Nothing is named without a client name or a tier.
    try std.testing.expect(!(try setTierAllowed(a, &.{}, "  ", "builtin:read", true)).changed);
    try std.testing.expect(!(try setTierAllowed(a, &.{}, "codex", "", true)).changed);
}

test "the clients the gateway knows are named once each" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const rules = [_]Rule{.{ .client = "codex", .denied = &.{"s1"} }};
    const known = [_][]const u8{ "Codex", "claude-code", "", "  ", "cursor", "codex" };
    const list = try clients(a, &rules, &known);
    try std.testing.expectEqual(@as(usize, 3), list.len);
    try std.testing.expectEqualStrings("codex", list[0]);
    try std.testing.expectEqualStrings("claude-code", list[1]);
    try std.testing.expectEqualStrings("cursor", list[2]);
}
