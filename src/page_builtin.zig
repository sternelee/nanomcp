//! Built-in tools page: the tools this gateway serves itself, so an agent can
//! work on the machine the gateway runs on. Each tier is one switch, off until
//! the user turns it on, and a tier that is on is offered to every client that
//! connects, less the clients Client access keeps off it.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const theme = @import("theme.zig");
const state_mod = @import("state.zig");
const kit = @import("kit.zig");
const api = @import("builtin_api.zig");
const builtin = @import("builtin.zig");
const mcp_endpoint = @import("mcp_endpoint.zig");
const App = state_mod.App;

pub fn page(c: *ui.Context, s: *App, k: theme.Colors) void {
    const header = kit.header(c, k, "Built-in tools", "The tools this gateway serves itself, so an agent can work on this machine.");
    header.end();

    const body = ui.div(c).column().wFull().grow().scrollY().px(20).pb(20).gap(14);
    defer body.end();

    {
        const card = kit.card(c, k);
        defer card.end();
        ui.text(c, "A switch that is on makes its tools available, and nothing limits which files or folders they may touch. Client access decides who gets them: each tier starts off for every client there and is turned on one client at a time. Turn one off to take the tools away again; a client that still calls one is refused.", .{
            .size = 11,
            .color = k.secondary,
            .wrap = true,
        });
    }

    const tools = s.gw.builtinTools();
    for (builtin.tiers) |tier| {
        const card = kit.card(c, k);
        defer card.end();
        tierCard(c, s, k, tier, builtin.tierOn(tools, tier));
    }
}

/// One tier: its switch, what it lets an agent do, and the tools it gives
/// away. The tools are listed whether the switch is on or off, so the choice
/// is made with the list in front of the user rather than after it.
fn tierCard(c: *ui.Context, s: *App, k: theme.Colors, tier: api.Tier, on: bool) void {
    {
        const row = ui.div(c).row().wFull().gap(10).itemsCenter();
        defer row.end();
        kit.chip(c, icon(tier), tint(tier, k), 22, false);
        const label = ui.div(c).column().grow().minW(0).gap(2);
        ui.text(c, tier.label(), .{ .size = 13, .weight = .semibold, .color = k.text });
        ui.text(c, tier.explains(), .{ .size = 11, .color = k.secondary, .wrap = true });
        label.end();
        var wanted = on;
        if (kit.toggle(c, &wanted)) setTier(s, tier, wanted);
    }

    for (builtin.all) |tool| {
        if (tool.tier != tier) continue;
        const row = ui.div(c).row().wFull().gap(8).itemsCenter().py(2);
        defer row.end();
        ui.text(c, c.print("{s}{s}", .{ builtin.prefix, tool.name }), .{
            .size = 12,
            .color = if (on) k.text else k.tertiary,
        });
        ui.spacer(c);
        const said = ui.div(c).minW(0).clip();
        ui.text(c, tool.description, .{ .size = 11, .color = k.tertiary });
        said.end();
    }
}

fn icon(t: api.Tier) []const u8 {
    return switch (t) {
        .read => "doc",
        .write => "wrench.and.screwdriver",
        .shell => "command",
        .unsafe_shell => "terminal",
    };
}

fn tint(t: api.Tier, k: theme.Colors) ui.Color {
    return switch (t) {
        .read => k.blue,
        .write => k.orange,
        .shell => k.purple,
        .unsafe_shell => k.red,
    };
}

/// Turns a tier on or off, and tells the clients that hold a tool list to
/// take it again.
fn setTier(s: *App, tier: api.Tier, on: bool) void {
    if (!s.gw.setBuiltinTier(tier, on)) return;
    s.save();
    mcp_endpoint.notifyToolsChanged(s.gw);
    var buf: [256]u8 = undefined;
    const text = if (on)
        std.fmt.bufPrint(&buf, "{s} tools are on", .{tier.label()})
    else
        std.fmt.bufPrint(&buf, "{s} tools are off", .{tier.label()});
    s.gw.note("", text catch "Built-in tools changed", false);
    s.redisplay();
}
