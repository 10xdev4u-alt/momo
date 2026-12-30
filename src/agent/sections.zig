//! Named prompt sections and positional deltas.
//!
//! A system prompt is a map `key -> rendered text` built from an ordered list
//! of section definitions. Comparing the desired map with the last shown map
//! produces either a baseline (nothing shown yet) or a minimal patch of
//! changed/new/removed keys. Section text must be a pure function of its
//! content so unchanged sections produce no delta and cached prefixes stay
//! stable.

const std = @import("std");

/// Renders one section's body. Returns an owned string, or null to omit the
/// section entirely. A returned empty string is also treated as omitted.
pub const RenderFn = *const fn (allocator: std.mem.Allocator, ctx: *const anyopaque) anyerror!?[]u8;

/// A prompt section definition.
pub const SectionDef = struct {
    key: []const u8,
    /// When true (default) the rendered body is wrapped as `<key>\n…\n</key>`.
    tag: bool = true,
    render: RenderFn,
};

/// One rendered section (key and text are owned by the map).
pub const RenderedSection = struct {
    key: []const u8,
    text: []const u8,
};

/// Ordered key -> text map of rendered sections.
pub const SectionMap = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayListUnmanaged(RenderedSection) = .empty,

    pub fn deinit(self: *SectionMap) void {
        for (self.items.items) |item| {
            self.allocator.free(item.key);
            self.allocator.free(item.text);
        }
        self.items.deinit(self.allocator);
        self.items = .empty;
    }

    pub fn get(self: *const SectionMap, key: []const u8) ?[]const u8 {
        for (self.items.items) |item| {
            if (std.mem.eql(u8, item.key, key)) return item.text;
        }
        return null;
    }

    pub fn count(self: *const SectionMap) usize {
        return self.items.items.len;
    }

    /// Insert or replace by key. A replacement keeps the original position
    /// (the model already saw the section there); new keys append.
    pub fn put(self: *SectionMap, key: []const u8, text: []const u8) !void {
        for (self.items.items) |*item| {
            if (std.mem.eql(u8, item.key, key)) {
                const new_text = try self.allocator.dupe(u8, text);
                self.allocator.free(item.text);
                item.text = new_text;
                return;
            }
        }
        const key_copy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(key_copy);
        const text_copy = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(text_copy);
        try self.items.append(self.allocator, .{ .key = key_copy, .text = text_copy });
    }

    /// Render the whole map as a single prompt string (sections joined by a
    /// blank line).
    pub fn render(self: *const SectionMap, allocator: std.mem.Allocator) ![]u8 {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(allocator);
        for (self.items.items, 0..) |item, i| {
            if (i > 0) try buf.appendSlice(allocator, "\n\n");
            try buf.appendSlice(allocator, item.text);
        }
        return try buf.toOwnedSlice(allocator);
    }

    pub fn eql(a: *const SectionMap, b: *const SectionMap) bool {
        if (a.items.items.len != b.items.items.len) return false;
        for (a.items.items, b.items.items) |x, y| {
            if (!std.mem.eql(u8, x.key, y.key)) return false;
            if (!std.mem.eql(u8, x.text, y.text)) return false;
        }
        return true;
    }
};

/// Render an ordered list of section definitions into a section map.
/// A later section with the same key replaces the earlier one, keeping the
/// earlier position.
pub fn renderSections(
    allocator: std.mem.Allocator,
    defs: []const SectionDef,
    ctx: *const anyopaque,
) !SectionMap {
    var map = SectionMap{ .allocator = allocator };
    errdefer map.deinit();
    for (defs) |def| {
        const body = (try def.render(allocator, ctx)) orelse continue;
        defer allocator.free(body);
        if (body.len == 0) continue;
        if (def.tag) {
            const wrapped = try std.fmt.allocPrint(allocator, "<{s}>\n{s}\n</{s}>", .{ def.key, body, def.key });
            defer allocator.free(wrapped);
            try map.put(def.key, wrapped);
        } else {
            try map.put(def.key, body);
        }
    }
    return map;
}

/// One entry of a system delta. `text == null` means the section was removed.
pub const DeltaEntry = struct {
    key: []const u8,
    text: ?[]const u8,
};

/// System prompt update to send to the model.
pub const SystemPlan = struct {
    allocator: std.mem.Allocator,
    /// True when the full section map must be sent (no prior shown map).
    baseline: bool = false,
    entries: std.ArrayListUnmanaged(DeltaEntry) = .empty,

    pub fn deinit(self: *SystemPlan) void {
        for (self.entries.items) |entry| {
            self.allocator.free(entry.key);
            if (entry.text) |t| self.allocator.free(t);
        }
        self.entries.deinit(self.allocator);
        self.entries = .empty;
    }

    /// True when nothing changed and no system message needs to be sent.
    pub fn isEmpty(self: *const SystemPlan) bool {
        return !self.baseline and self.entries.items.len == 0;
    }

    pub fn get(self: *const SystemPlan, key: []const u8) ?DeltaEntry {
        for (self.entries.items) |entry| {
            if (std.mem.eql(u8, entry.key, key)) return entry;
        }
        return null;
    }
};

/// Compute the minimal system update between the last shown map (null when
/// there is no shown map after a compaction/reset) and the desired map.
pub fn planSystemEntry(
    allocator: std.mem.Allocator,
    previous: ?*const SectionMap,
    desired: *const SectionMap,
) !SystemPlan {
    var plan = SystemPlan{ .allocator = allocator };
    errdefer plan.deinit();

    const prev = previous orelse {
        plan.baseline = true;
        for (desired.items.items) |item| {
            try plan.entries.append(allocator, .{
                .key = try allocator.dupe(u8, item.key),
                .text = try allocator.dupe(u8, item.text),
            });
        }
        return plan;
    };

    for (desired.items.items) |item| {
        const old = prev.get(item.key);
        if (old == null or !std.mem.eql(u8, old.?, item.text)) {
            try plan.entries.append(allocator, .{
                .key = try allocator.dupe(u8, item.key),
                .text = try allocator.dupe(u8, item.text),
            });
        }
    }
    for (prev.items.items) |item| {
        if (desired.get(item.key) == null) {
            try plan.entries.append(allocator, .{
                .key = try allocator.dupe(u8, item.key),
                .text = null,
            });
        }
    }
    return plan;
}

// ════════════════════════════════════════════════════════════════════════════
// Tests
// ════════════════════════════════════════════════════════════════════════════

const TestCtx = struct {
    channel: ?[]const u8 = null,
    greeting: []const u8 = "hello",
};

fn renderIdentity(allocator: std.mem.Allocator, _: *const anyopaque) !?[]u8 {
    return try allocator.dupe(u8, "You are a helpful agent.");
}

fn renderGreeting(allocator: std.mem.Allocator, ctx: *const anyopaque) !?[]u8 {
    const t: *const TestCtx = @ptrCast(@alignCast(ctx));
    return try allocator.dupe(u8, t.greeting);
}

fn renderChatOnly(allocator: std.mem.Allocator, ctx: *const anyopaque) !?[]u8 {
    const t: *const TestCtx = @ptrCast(@alignCast(ctx));
    if (t.channel == null) return null;
    if (!std.ascii.eqlIgnoreCase(t.channel.?, "telegram")) return null;
    return try allocator.dupe(u8, "<nc_choices>{\"v\":1,\"options\":[]}</nc_choices>");
}

const test_defs = [_]SectionDef{
    .{ .key = "identity", .render = renderIdentity },
    .{ .key = "greeting", .render = renderGreeting },
    .{ .key = "channel_choices", .tag = false, .render = renderChatOnly },
};

test "sections: deterministic render and delta patch" {
    const allocator = std.testing.allocator;
    var cli_ctx = TestCtx{};
    const opaque_ctx: *const anyopaque = @ptrCast(&cli_ctx);

    var first = try renderSections(allocator, &test_defs, opaque_ctx);
    defer first.deinit();
    var second = try renderSections(allocator, &test_defs, opaque_ctx);
    defer second.deinit();
    try std.testing.expect(SectionMap.eql(&first, &second));
    try std.testing.expectEqualStrings("<identity>\nYou are a helpful agent.\n</identity>", first.get("identity").?);

    // Unchanged state -> empty delta.
    var empty_plan = try planSystemEntry(allocator, &first, &second);
    defer empty_plan.deinit();
    try std.testing.expect(empty_plan.isEmpty());

    // One changed section -> exactly one patch entry.
    var changed = try renderSections(allocator, &test_defs, @ptrCast(&cli_ctx));
    defer changed.deinit();
    cli_ctx.greeting = "goodbye";
    var desired = try renderSections(allocator, &test_defs, @ptrCast(&cli_ctx));
    defer desired.deinit();
    var patch = try planSystemEntry(allocator, &changed, &desired);
    defer patch.deinit();
    try std.testing.expect(!patch.baseline);
    try std.testing.expectEqual(@as(usize, 1), patch.entries.items.len);
    const entry = patch.get("greeting").?;
    try std.testing.expectEqualStrings("<greeting>\ngoodbye\n</greeting>", entry.text.?);

    // Removed section -> null entry. Render a map that lacks `greeting`.
    const identity_only_defs = [_]SectionDef{
        .{ .key = "identity", .render = renderIdentity },
    };
    var without_greeting = try renderSections(allocator, &identity_only_defs, opaque_ctx);
    defer without_greeting.deinit();
    var removed_plan = try planSystemEntry(allocator, &desired, &without_greeting);
    defer removed_plan.deinit();
    const removed = removed_plan.get("greeting").?;
    try std.testing.expect(removed.text == null);

    // No previous map -> baseline with all sections.
    var baseline = try planSystemEntry(allocator, null, &first);
    defer baseline.deinit();
    try std.testing.expect(baseline.baseline);
    try std.testing.expectEqual(first.count(), baseline.entries.items.len);
}

test "sections: chat-only section emits nothing" {
    const allocator = std.testing.allocator;
    var cli_ctx = TestCtx{ .channel = null };
    var cli_map = try renderSections(allocator, &test_defs, @ptrCast(&cli_ctx));
    defer cli_map.deinit();
    try std.testing.expect(cli_map.get("channel_choices") == null);
    try std.testing.expect(cli_map.count() == 2);

    var tg_ctx = TestCtx{ .channel = "telegram" };
    var tg_map = try renderSections(allocator, &test_defs, @ptrCast(&tg_ctx));
    defer tg_map.deinit();
    try std.testing.expect(tg_map.get("channel_choices") != null);
    try std.testing.expectEqual(@as(usize, 3), tg_map.count());
}
