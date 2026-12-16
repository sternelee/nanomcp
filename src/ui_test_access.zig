//! The Client access page's tests: which servers each client may use, as
//! the switches on the page offer it, and the folding and picking around them.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const access = @import("access.zig");
const builtin = @import("builtin.zig");
const auth = @import("auth.zig");
const config = @import("config.zig");
const ui_test = @import("ui_test.zig");
const view = @import("view.zig").view;

const Fixture = ui_test.Fixture;

/// A window tall enough to show every card on the page at once, so a switch
/// far down it is on screen to be clicked.
fn openTall(t: *ui.Tester, f: *Fixture, a: std.mem.Allocator) !void {
    try t.init(a, .init(&f.app, view), .{ .width = 1080, .height = 1600 });
}

/// The switch drawn on the same row as the text `label`, to its right.
fn switchBeside(t: *ui.Tester, label: []const u8) ?ui.Rect {
    var text_rect: ?ui.Rect = null;
    for (t.ctx.nodes.items) |n| switch (n.content) {
        .text => |tx| {
            if (text_rect == null and std.mem.eql(u8, tx.str, label)) text_rect = n.rect;
        },
        else => {},
    };
    const text = text_rect orelse return null;
    for (t.ctx.nodes.items) |n| {
        if (!n.interactive) continue;
        // The pressable is the 40×24 switch plus its 10px empty-label gap.
        if (n.rect.w < 49 or n.rect.w > 51 or n.rect.h < 23 or n.rect.h > 25) continue;
        if (n.rect.x <= text.x) continue;
        if (n.rect.y > text.y + text.h or n.rect.y + n.rect.h < text.y) continue;
        return n.rect;
    }
    return null;
}

fn clickSwitchBeside(t: *ui.Tester, label: []const u8) !void {
    const r = switchBeside(t, label) orelse return error.SwitchNotFound;
    t.click(r.x + r.w / 2, r.y + r.h / 2);
}

/// Every text node that says exactly `label`, in the order they were drawn.
fn textsNamed(t: *ui.Tester, label: []const u8, a: std.mem.Allocator) ![]ui.Rect {
    var out: std.ArrayList(ui.Rect) = .empty;
    for (t.ctx.nodes.items) |n| switch (n.content) {
        .text => |tx| {
            if (std.mem.eql(u8, tx.str, label)) try out.append(a, n.rect);
        },
        else => {},
    };
    return out.items;
}

/// Clicks a client's name, which folds or unfolds its servers.
fn clickClient(t: *ui.Tester, name: []const u8, a: std.mem.Allocator) !void {
    const rects = try textsNamed(t, name, a);
    if (rects.len == 0) return error.ClientNotFound;
    // The card is drawn before the picker's rows, so its name comes first.
    const r = rects[0];
    t.click(r.x + r.w / 2, r.y + r.h / 2);
}

/// The chevron beside the name field, which opens the clients that have
/// connected. It is the only square control on the page.
fn findChevron(t: *ui.Tester) ?ui.Rect {
    for (t.ctx.nodes.items) |n| {
        if (!n.interactive) continue;
        if (n.rect.w >= 26 and n.rect.w <= 30 and n.rect.h >= 26 and n.rect.h <= 30) return n.rect;
    }
    return null;
}

/// The Client access page, showing.
fn openAccess(t: *ui.Tester, f: *Fixture, a: std.mem.Allocator) !void {
    try openTall(t, f, a);
    f.app.page = .access;
    t.frame();
}

test "a client's servers are folded away until its name is clicked" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const f = try Fixture.init(a, &.{ ui_test.stdioServer(), ui_test.secondRemoteServer() });
    defer f.deinit();
    _ = f.app.gw.routes.introduce("sess-1", "codex", "1.0.0", "2025-06-18", auth.now(std.testing.io));

    var t: ui.Tester = undefined;
    try openAccess(&t, f, a);
    defer t.deinit();

    try std.testing.expect(t.hasText("Client access"));
    try std.testing.expect(t.hasText("codex"));
    // Folded, it says how many servers it may use instead of drawing them.
    try std.testing.expect(t.hasText("2 of 2 servers allowed"));
    try std.testing.expect(switchBeside(&t, "Filesystem") == null);

    try clickClient(&t, "codex", a);
    t.frame();
    try std.testing.expect(switchBeside(&t, "Filesystem") != null);
    try std.testing.expect(switchBeside(&t, "Remote") != null);
    try std.testing.expect(!t.hasText("2 of 2 servers allowed"));
    // Nothing is restricted until a switch says so.
    try std.testing.expectEqual(@as(usize, 0), f.app.cfg.client_rules.len);
}

test "a switch turned off takes a server away from that client, and back again" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const f = try Fixture.init(a, &.{ ui_test.stdioServer(), ui_test.secondRemoteServer() });
    defer f.deinit();
    _ = f.app.gw.routes.introduce("sess-1", "codex", "1.0.0", "2025-06-18", auth.now(std.testing.io));

    var t: ui.Tester = undefined;
    try openAccess(&t, f, a);
    defer t.deinit();

    try clickClient(&t, "codex", a);
    t.frame();
    try clickSwitchBeside(&t, "Filesystem");
    try std.testing.expect(access.denied(f.app.cfg.client_rules, "codex", "s1"));
    // Only the server whose switch was turned off is taken away.
    try std.testing.expect(!access.denied(f.app.cfg.client_rules, "codex", "s2"));
    // The gateway says what it did, for the activity list.
    const events = f.app.gw.events.items;
    try std.testing.expect(events.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, events[events.len - 1].text, "codex can no longer use Filesystem") != null);

    // Folded again, the card says what is left of its servers.
    try clickClient(&t, "codex", a);
    t.frame();
    try std.testing.expect(t.hasText("1 of 2 servers allowed"));

    try clickClient(&t, "codex", a);
    t.frame();
    try clickSwitchBeside(&t, "Filesystem");
    try std.testing.expect(!access.denied(f.app.cfg.client_rules, "codex", "s1"));
}

test "a client can be named before it connects, and forgotten again" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const f = try Fixture.init(a, &.{ui_test.stdioServer()});
    defer f.deinit();

    var t: ui.Tester = undefined;
    try openAccess(&t, f, a);
    defer t.deinit();

    try std.testing.expect(t.hasText("No client has connected yet. Name one below to restrict it before it does."));

    f.app.access.client.set("  cursor  ");
    t.frame();
    try t.clickText("Add client");
    t.frame();

    try std.testing.expect(access.hasRule(f.app.cfg.client_rules, "cursor"));
    try std.testing.expect(t.hasText("cursor"));
    // Naming it opens its switches, which is why it was named.
    try std.testing.expect(switchBeside(&t, "Filesystem") != null);

    // Its switch works like a connected client's.
    try clickSwitchBeside(&t, "Filesystem");
    try std.testing.expect(access.denied(f.app.cfg.client_rules, "cursor", "s1"));

    try t.clickText("Forget");
    t.frame();
    try std.testing.expect(!access.hasRule(f.app.cfg.client_rules, "cursor"));
    try std.testing.expect(!t.hasText("cursor"));
}

test "the name field offers the clients that have connected" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const f = try Fixture.init(a, &.{ ui_test.stdioServer(), ui_test.secondRemoteServer() });
    defer f.deinit();
    _ = f.app.gw.routes.introduce("sess-1", "codex", "1.0.0", "2025-06-18", auth.now(std.testing.io));
    _ = f.app.gw.routes.introduce("sess-2", "claude-code", "1.0.0", "2025-06-18", auth.now(std.testing.io));

    var t: ui.Tester = undefined;
    try openAccess(&t, f, a);
    defer t.deinit();

    // The chevron beside the field opens the clients that have connected. Its
    // box and the action button's must not run into each other.
    const chevron = findChevron(&t) orelse return error.ChevronNotFound;
    const add = t.findText("Add client") orelse return error.ButtonNotFound;
    try std.testing.expect(chevron.x + chevron.w <= add.x);
    t.click(chevron.x + chevron.w / 2, chevron.y + chevron.h / 2);
    t.frame();
    try std.testing.expect(f.app.access.picking);

    // What the field holds narrows the list, whatever its case.
    f.app.access.client.set("CLAUDE");
    t.frame();
    const rows = try textsNamed(&t, "claude-code", a);
    // Its card and the picker's row both say the name; the row is drawn last.
    try std.testing.expectEqual(@as(usize, 2), rows.len);
    const row = rows[rows.len - 1];
    t.click(row.x + row.w / 2, row.y + row.h / 2);
    t.frame();

    try std.testing.expectEqualStrings("claude-code", f.app.access.client.text());
    try std.testing.expect(!f.app.access.picking);
    // Picking it opens its servers, and the button now opens rather than adds.
    try std.testing.expect(switchBeside(&t, "Filesystem") != null);
    try std.testing.expect(t.hasText("Show client"));
}

test "a server that is switched off has no switch here, and it comes back with the server" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var off = ui_test.stdioServer();
    off.enabled = false;
    const f = try Fixture.init(a, &.{ off, ui_test.secondRemoteServer() });
    defer f.deinit();
    _ = f.app.gw.routes.introduce("sess-1", "codex", "1.0.0", "2025-06-18", auth.now(std.testing.io));

    var t: ui.Tester = undefined;
    try openAccess(&t, f, a);
    defer t.deinit();

    // Folded, the card counts the servers that are on rather than the ones
    // that are configured.
    try std.testing.expect(t.hasText("1 of 1 servers allowed"));

    try clickClient(&t, "codex", a);
    t.frame();
    // A server that is off offers nothing to anyone, so a switch for it could
    // not change what this client may call.
    try std.testing.expect(switchBeside(&t, "Filesystem") == null);
    try std.testing.expect(switchBeside(&t, "Remote") != null);
    // The gateway's own tools are still listed, off until switched on.
    try std.testing.expect(switchBeside(&t, "Read") != null);

    // Switching the server back on brings its switch back with it.
    f.app.cfg.servers = try a.dupe(config.ServerConfig, &.{ ui_test.stdioServer(), ui_test.secondRemoteServer() });
    t.frame();
    try std.testing.expect(switchBeside(&t, "Filesystem") != null);
}

test "a client with nothing switched on is told so" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var off = ui_test.stdioServer();
    off.enabled = false;
    const f = try Fixture.init(a, &.{off});
    defer f.deinit();
    _ = f.app.gw.routes.introduce("sess-1", "codex", "1.0.0", "2025-06-18", auth.now(std.testing.io));

    var t: ui.Tester = undefined;
    try openAccess(&t, f, a);
    defer t.deinit();

    try clickClient(&t, "codex", a);
    t.frame();
    try std.testing.expect(t.hasText("No server is switched on, so there is nothing to keep this client off."));
    // It is not the same as having no server at all.
    try std.testing.expect(!t.hasText("No servers are configured yet."));
}

test "a client's card turns on a tier of the gateway's own tools, off until then" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const f = try Fixture.init(a, &.{ui_test.stdioServer()});
    defer f.deinit();
    _ = f.app.gw.routes.introduce("sess-1", "codex", "1.0.0", "2025-06-18", auth.now(std.testing.io));

    var t: ui.Tester = undefined;
    try openAccess(&t, f, a);
    defer t.deinit();

    try clickClient(&t, "codex", a);
    t.frame();
    // Every tier of the gateway's own tools has a switch of its own, beside
    // the servers.
    try std.testing.expect(switchBeside(&t, "Read") != null);
    try std.testing.expect(switchBeside(&t, "Write") != null);
    try std.testing.expect(switchBeside(&t, "Run commands") != null);
    try std.testing.expect(switchBeside(&t, "Run shell scripts") != null);
    // Each row says where the tier comes from, since a server may be called
    // anything at all.
    try std.testing.expect((try textsNamed(&t, "Built-in tools", a)).len >= 4);

    // No tier is on for any client until its switch says so, and the
    // gateway's rules start out naming none.
    try std.testing.expectEqual(@as(usize, 0), f.app.cfg.client_rules.len);
    for (builtin.tiers) |tier| {
        try std.testing.expect(!access.tierAllowed(f.app.cfg.client_rules, "codex", builtin.tierId(tier)));
    }

    try clickSwitchBeside(&t, "Run shell scripts");
    try std.testing.expect(access.tierAllowed(f.app.cfg.client_rules, "codex", "builtin:unsafe_shell"));
    // Only the tier whose switch was turned on is allowed, and no server
    // is restricted by it.
    try std.testing.expect(!access.tierAllowed(f.app.cfg.client_rules, "codex", "builtin:read"));
    try std.testing.expect(!access.tierAllowed(f.app.cfg.client_rules, "codex", "builtin:write"));
    try std.testing.expect(!access.tierAllowed(f.app.cfg.client_rules, "codex", "builtin:shell"));
    try std.testing.expect(!access.denied(f.app.cfg.client_rules, "codex", "s1"));
    // The gateway says what it did, for the activity list.
    const events = f.app.gw.events.items;
    try std.testing.expect(events.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, events[events.len - 1].text, "codex can now use Built-in tools: Run shell scripts") != null);

    // Turning it back off takes the tier away, and leaves no rule behind
    // once nothing else is named.
    try clickSwitchBeside(&t, "Run shell scripts");
    try std.testing.expect(!access.tierAllowed(f.app.cfg.client_rules, "codex", "builtin:unsafe_shell"));
    try std.testing.expectEqual(@as(usize, 0), f.app.cfg.client_rules.len);
}
