//! The Built-in tools page's tests: the switches that turn the gateway's own
//! tools on, and what the page says each one gives an agent.
const std = @import("std");
const nanoui = @import("nanoui");
const ui = nanoui.ui;
const builtin = @import("builtin.zig");
const ui_test = @import("ui_test.zig");
const view = @import("view.zig").view;

const Fixture = ui_test.Fixture;

/// The Built-in tools page, showing.
fn openPage(t: *ui.Tester, f: *Fixture, a: std.mem.Allocator) !void {
    // Tall enough that every tier's card is on screen to be clicked.
    try t.init(a, .init(&f.app, view), .{ .width = 1080, .height = 1600 });
    f.app.page = .builtin;
    t.frame();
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

test "every tier is off until its switch is turned on, and the page says what each one gives" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const f = try Fixture.init(a, &.{ui_test.stdioServer()});
    defer f.deinit();

    var t: ui.Tester = undefined;
    try openPage(&t, f, a);
    defer t.deinit();

    try std.testing.expect(t.hasText("Built-in tools"));
    // Every tier has a switch of its own, and says what it lets an agent do.
    try std.testing.expect(switchBeside(&t, "Read") != null);
    try std.testing.expect(switchBeside(&t, "Write") != null);
    try std.testing.expect(switchBeside(&t, "Run commands") != null);
    try std.testing.expect(switchBeside(&t, "Run shell scripts") != null);
    // The tools are listed even while they are off, so the choice is made
    // with the list in front of the user.
    try std.testing.expect(t.hasText("gateway__read_file"));
    try std.testing.expect(t.hasText("gateway__run_shell"));

    // Nothing is offered until a switch says so.
    const tools = f.app.gw.builtinTools();
    try std.testing.expect(!tools.any());

    try clickSwitchBeside(&t, "Read");
    try std.testing.expect(f.app.gw.builtinTools().read);
    // Only the tier whose switch was turned on is on.
    try std.testing.expect(!f.app.gw.builtinTools().write);
    try std.testing.expect(!f.app.gw.builtinTools().shell);
    try std.testing.expect(!f.app.gw.builtinTools().unsafe_shell);
    // The gateway says what it did, for the activity list.
    const events = f.app.gw.events.items;
    try std.testing.expect(events.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, events[events.len - 1].text, "Read tools are on") != null);

    // Turning it off again takes the tools away.
    try clickSwitchBeside(&t, "Read");
    try std.testing.expect(!f.app.gw.builtinTools().any());
}

test "a tier that is on offers exactly its own tools" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const f = try Fixture.init(a, &.{ui_test.stdioServer()});
    defer f.deinit();

    var t: ui.Tester = undefined;
    try openPage(&t, f, a);
    defer t.deinit();

    try clickSwitchBeside(&t, "Run commands");
    try clickSwitchBeside(&t, "Run shell scripts");

    const offered = builtin.enabled(a, f.app.gw.builtinTools(), &.{ "builtin:shell", "builtin:unsafe_shell" });
    try std.testing.expect(offered.len > 0);
    var saw_command = false;
    var saw_shell = false;
    for (offered) |tool| {
        // A tool of a tier that is still off is not in the list at all.
        try std.testing.expect(tool.tier == .shell or tool.tier == .unsafe_shell);
        if (std.mem.eql(u8, tool.name, "run_command")) saw_command = true;
        if (std.mem.eql(u8, tool.name, "run_shell")) saw_shell = true;
    }
    try std.testing.expect(saw_command);
    try std.testing.expect(saw_shell);
}
