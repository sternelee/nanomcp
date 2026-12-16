//! Client access page: which servers each client may use. A client is the
//! name it gives when it connects, so one that has not connected yet can be
//! named here and restricted before it does. Each client's servers fold away
//! behind its name, so a long list of clients stays a list of names.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const theme = @import("theme.zig");
const state_mod = @import("state.zig");
const kit = @import("kit.zig");
const access = @import("access.zig");
const builtin = @import("builtin.zig");
const mcp_endpoint = @import("mcp_endpoint.zig");
const App = state_mod.App;

pub fn page(c: *ui.Context, s: *App, k: theme.Colors) void {
    const header = kit.header(c, k, "Client access", "Which servers each client may use, and which it is kept away from.");
    header.end();

    const body = ui.div(c).column().wFull().grow().scrollY().px(20).pb(20).gap(14);
    defer body.end();

    const a = c.arena.allocator();
    const rules = s.cfg.client_rules;
    var known: std.ArrayList([]const u8) = .empty;
    for (s.gw.routes.list(a) catch &.{}) |agent| known.append(a, agent.client) catch {};
    const named = access.clients(a, rules, known.items) catch &.{};
    // What the name field offers: the clients that have connected, once each.
    const none: []const access.Rule = &.{};
    const connected = access.clients(a, none, known.items) catch &.{};

    {
        const card = kit.card(c, k);
        defer card.end();
        ui.text(c, "A switch that is off takes a server away from that client: its tools are not offered to it, its calls to them are refused, and the gateway's own list of servers does not name it.", .{
            .size = 11,
            .color = k.secondary,
            .wrap = true,
        });
        ui.text(c, "The gateway's own tools are listed here too, one switch for each tier. A tier is offered to that client only while its switch is on here, and only while it is on in Built-in tools.", .{
            .size = 11,
            .color = k.secondary,
            .wrap = true,
        });
        if (named.len == 0) {
            ui.text(c, "No client has connected yet. Name one below to restrict it before it does.", .{
                .size = 12,
                .color = k.tertiary,
                .wrap = true,
            });
        }
    }

    for (named) |client| {
        const card = kit.card(c, k);
        defer card.end();
        clientCard(c, s, k, client, access.deniedServers(a, rules, client) catch &.{});
    }

    {
        const card = kit.card(c, k);
        defer card.end();
        addCard(c, s, k, named, connected);
    }
}

/// One client: its name folds its servers away, and beside the name sits the
/// way to forget its rules. A folded client says how many servers it may
/// use, so the page stays a list of names until one is opened.
fn clientCard(c: *ui.Context, s: *App, k: theme.Colors, client: []const u8, denied: []const []const u8) void {
    const open = s.access.isOpen(client);
    // A server that is off in Servers offers nothing to anyone, so it has no
    // switch here: a rule about it could not change what that client may
    // call. Whatever rule it already has is kept, and is there again when
    // the server is switched back on.
    var switched: usize = 0;
    var allowed: usize = 0;
    for (s.cfg.servers) |sc| {
        if (!sc.enabled) continue;
        switched += 1;
        if (!access.isDenied(denied, sc.id)) allowed += 1;
    }

    {
        const row = ui.div(c).row().wFull().gap(8).itemsCenter();
        defer row.end();
        // Forget sits beside the fold rather than inside it, so forgetting a
        // client does not also fold or unfold it.
        const head = ui.div(c).row().grow().minW(0).gap(8).itemsCenter().py(2).px(4).rounded(6).control().hover(k.hover);
        defer head.end();
        kit.chip(c, "shield", k.purple, 22, false);
        const label = ui.div(c).minW(0).clip();
        ui.text(c, client, .{ .size = 13, .weight = .semibold, .color = k.text });
        label.end();
        ui.spacer(c);
        if (!open) {
            ui.text(c, c.print("{d} of {d} servers allowed", .{ allowed, switched }), .{ .size = 11, .color = k.tertiary });
        }
        ui.icon(c, if (open) "chevron.down" else "chevron.right", .{ .size = 12, .color = k.tertiary });
        if (head.clicked()) {
            s.access.setOpen(s.cfgAlloc(), client, !open);
            s.redisplay();
        }
        if (access.hasRule(s.cfg.client_rules, client)) {
            if (ui.button(c, "Forget", .{ .variant = .ghost, .size = 11 }).clicked) forgetClient(s, client);
        }
    }

    if (!open) return;

    if (switched == 0) {
        ui.text(c, if (s.cfg.servers.len == 0)
            "No servers are configured yet."
        else
            "No server is switched on, so there is nothing to keep this client off.", .{ .size = 12, .color = k.tertiary });
    }
    for (s.cfg.servers) |sc| {
        if (!sc.enabled) continue;
        const row = ui.div(c).row().wFull().gap(10).itemsCenter().py(2);
        defer row.end();
        const name = ui.div(c).grow().minW(0).clip();
        ui.text(c, sc.name, .{ .size = 12, .color = k.text });
        name.end();
        var ok = !access.isDenied(denied, sc.id);
        if (kit.toggle(c, &ok)) setClientAccess(s, client, sc.id, !ok);
    }

    // The gateway's own tools are servers in all but name, so each tier gets
    // a switch of its own beside them. The row says where the tier comes from,
    // since a server may be called anything at all.
    for (builtin.tiers) |tier| {
        const row = ui.div(c).row().wFull().gap(10).itemsCenter().py(2);
        defer row.end();
        const name = ui.div(c).grow().minW(0).clip();
        ui.text(c, tier.label(), .{ .size = 12, .color = k.text });
        name.end();
        ui.text(c, "Built-in tools", .{ .size = 10, .color = k.tertiary });
        // A tier starts off for every client, so the switch reads whether the
        // client's rules name it: no rule means none of the gateway's tools.
        var ok = access.tierAllowed(s.cfg.client_rules, client, builtin.tierId(tier));
        if (kit.toggle(c, &ok)) setClientAccess(s, client, builtin.tierId(tier), !ok);
    }
}

/// The way to name a client: pick one that has connected, or type the name
/// of one that has not. A name that is already listed opens its card instead
/// of being added twice.
fn addCard(c: *ui.Context, s: *App, k: theme.Colors, named: []const []const u8, connected: []const []const u8) void {
    const typed = std.mem.trim(u8, s.access.client.text(), " \t\r\n");
    const listed = isNamed(named, typed);
    {
        const row = ui.div(c).row().wFull().gap(8).itemsEnd().py(2);
        defer row.end();
        const field = ui.div(c).column().gap(3);
        ui.text(c, "Client name", .{ .size = 11, .weight = .semibold, .color = k.secondary });
        // The field and its chevron are one control: a name typed, or picked
        // from the clients that have connected.
        const combo = ui.div(c).row().gap(4).itemsEnd();
        const edited = ui.textField(c, &s.access.client, .{ .placeholder = "codex", .width = .{ .px = 220 }, .size = 13 });
        const pick = ui.div(c).row().w(28).h(28).center().rounded(7).border(k.border).control().hover(k.hover);
        ui.icon(c, if (s.access.picking) "chevron.up" else "chevron.down", .{ .size = 12, .color = k.secondary });
        const picked = pick.clicked();
        pick.end();
        combo.end();
        if (picked) {
            s.access.picking = !s.access.picking;
            s.redisplay();
        }
        field.end();
        // The action sits at the card's own edge: beside the chevron its box,
        // which carries padding of its own, ran into the chevron's.
        ui.spacer(c);
        const add = ui.button(c, if (listed) "Show client" else "Add client", .{ .variant = .secondary, .size = 12, .disabled = typed.len == 0 });
        if (add.clicked or edited.submitted) {
            if (listed) showClient(s, typed) else addClient(s);
        }
    }

    if (s.access.picking) picker(c, s, k, connected, typed);

    ui.text(c, "A client is the name it gives when it connects, the one Routes shows. Pick one that has connected, or type the name of one that has not. This switch keeps an agent off a server; a client that calls itself something else is not restricted by it.", .{
        .size = 11,
        .color = k.tertiary,
        .wrap = true,
    });
}

/// The clients that have connected, narrowed by what the field holds. Picking
/// one fills the field and opens its card, so its switches are right there.
fn picker(c: *ui.Context, s: *App, k: theme.Colors, connected: []const []const u8, typed: []const u8) void {
    const list = ui.div(c).column().wFull().gap(2).pt(2);
    defer list.end();

    var shown: usize = 0;
    for (connected) |name| {
        if (!matches(name, typed)) continue;
        shown += 1;
        const row = ui.div(c).row().wFull().h(26).itemsCenter().gap(8).px(8).rounded(6).control().hover(k.hover);
        defer row.end();
        ui.text(c, name, .{ .size = 12, .color = k.text });
        ui.spacer(c);
        ui.text(c, "connected", .{ .size = 10, .color = k.tertiary });
        if (row.clicked()) {
            s.access.client.set(name);
            s.access.picking = false;
            s.access.setOpen(s.cfgAlloc(), name, true);
            s.redisplay();
        }
    }
    if (shown == 0) {
        ui.text(c, if (connected.len == 0)
            "No client has connected yet, so there is nothing to pick from."
        else
            "No connected client matches what you typed.", .{ .size = 11, .color = k.tertiary, .wrap = true });
    }
}

/// Whether a name is one the page already shows a card for.
fn isNamed(named: []const []const u8, client: []const u8) bool {
    for (named) |name| {
        if (access.sameClient(name, client)) return true;
    }
    return false;
}

/// Whether a client's name holds what the field holds, whatever the case.
fn matches(name: []const u8, typed: []const u8) bool {
    if (typed.len == 0) return true;
    if (typed.len > name.len) return false;
    var at: usize = 0;
    while (at + typed.len <= name.len) : (at += 1) {
        if (std.ascii.eqlIgnoreCase(name[at .. at + typed.len], typed)) return true;
    }
    return false;
}

/// Turns a switch on a client's card off or on, and tells the clients that
/// hold a tool list to take it again. A server's switch turned off denies the
/// server; a tier's switch turned off takes that tier away, since a tier is
/// offered only to the clients whose rules name it.
fn setClientAccess(s: *App, client: []const u8, server_id: []const u8, deny: bool) void {
    var changed = false;
    if (builtin.tierFromId(server_id) != null) {
        changed = s.gw.setClientTierAllowed(s.cfgAlloc(), client, server_id, !deny) catch {
            s.notify("The access rule could not be saved", true);
            return;
        };
    } else {
        changed = s.gw.setClientDenied(s.cfgAlloc(), client, server_id, deny) catch {
            s.notify("The access rule could not be saved", true);
            return;
        };
    }
    if (!changed) return;
    s.save();
    mcp_endpoint.notifyToolsChanged(s.gw);
    // The activity list says what was taken away by name: a server's, or a
    // tier of the gateway's own tools, which no server id could ever spell.
    var subject_buf: [64]u8 = undefined;
    const subject: []const u8 = if (s.cfg.server(server_id)) |sc|
        sc.name
    else if (builtin.tierFromId(server_id)) |tier|
        std.fmt.bufPrint(&subject_buf, "Built-in tools: {s}", .{tier.label()}) catch server_id
    else
        server_id;
    var buf: [256]u8 = undefined;
    const text = if (deny)
        std.fmt.bufPrint(&buf, "{s} can no longer use {s}", .{ client, subject })
    else if (builtin.tierFromId(server_id) != null)
        // A tier is off until this switch is turned on, so it is not being
        // given back: the client is being given it for the first time.
        std.fmt.bufPrint(&buf, "{s} can now use {s}", .{ client, subject })
    else
        std.fmt.bufPrint(&buf, "{s} can use {s} again", .{ client, subject });
    s.gw.note("", text catch "Access changed", false);
    s.redisplay();
}

/// Names a client the rules do not know yet, so its switches show before it
/// has connected.
fn addClient(s: *App) void {
    const name = std.mem.trim(u8, s.access.client.text(), " \t\r\n");
    if (name.len == 0) {
        s.notify("Name the client as it calls itself when it connects", true);
        return;
    }
    const changed = s.gw.addClientRule(s.cfgAlloc(), name) catch {
        s.notify("The client could not be added", true);
        return;
    };
    if (!changed) {
        s.notify("That client is already listed", false);
        return;
    }
    s.save();
    // Its switches are the reason it was named, so show them. The name is
    // borrowed from the field, so it is taken before the field is emptied.
    s.access.setOpen(s.cfgAlloc(), name, true);
    s.access.client.clear();
    s.access.picking = false;
    s.redisplay();
}

/// Opens the card of a client the page already lists.
fn showClient(s: *App, name: []const u8) void {
    s.access.setOpen(s.cfgAlloc(), name, true);
    s.access.picking = false;
    s.redisplay();
}

/// Drops a client's rules, so it is no longer restricted.
fn forgetClient(s: *App, client: []const u8) void {
    const changed = s.gw.forgetClientRule(s.cfgAlloc(), client) catch {
        s.notify("The client could not be forgotten", true);
        return;
    };
    if (!changed) return;
    s.save();
    mcp_endpoint.notifyToolsChanged(s.gw);
    s.redisplay();
}
