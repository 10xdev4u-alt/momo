//! Web UI event hooks for the web channel (`-Dweb_ui_events`).
//!
//! When the build flag is off, every consumer guards its hooks with
//! `if (comptime web_ui_events.enabled)` so the default binary is unchanged.
//! Tests enable the hooks (like gateway.zig does) so the emitted frames are
//! covered by `zig build test` with default flags.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

pub const enabled = build_options.web_ui_events or builtin.is_test;

pub const Usage = struct {
    prompt_tokens: u64 = 0,
    completion_tokens: u64 = 0,
    total_tokens: u64 = 0,
    cost_usd: f64 = 0,
};

pub const ToolCall = struct {
    id: ?[]const u8 = null,
    name: []const u8,
    arguments_json: []const u8,
};

pub const ToolResult = struct {
    id: ?[]const u8 = null,
    name: []const u8,
    ok: bool,
    output: []const u8,
    duration_ms: u64 = 0,
};

pub const Thinking = struct {
    content: []const u8,
};

pub const ApprovalRequest = struct {
    id: ?[]const u8 = null,
    action: []const u8,
    reason: ?[]const u8 = null,
};

pub const Event = union(enum) {
    tool_call: ToolCall,
    tool_result: ToolResult,
    assistant_thinking: Thinking,
    usage: Usage,
    approval_request: ApprovalRequest,
};

pub const EmitFn = *const fn (ctx: *anyopaque, event: Event) void;

pub const Sink = struct {
    ctx: *anyopaque,
    emit: EmitFn,

    pub fn emitEvent(self: Sink, event: Event) void {
        self.emit(self.ctx, event);
    }
};

threadlocal var active_sink: ?Sink = null;

pub fn setActive(sink: Sink) void {
    active_sink = sink;
}

pub fn clearActive() void {
    active_sink = null;
}

pub fn active() ?Sink {
    return active_sink;
}

test "event sink round trips through thread-local" {
    const Collector = struct {
        calls: usize = 0,
        last_name: []const u8 = "",

        fn emit(ctx: *anyopaque, event: Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            switch (event) {
                .tool_call => |tc| self.last_name = tc.name,
                else => {},
            }
        }
    };

    var collector = Collector{};
    setActive(.{ .ctx = @ptrCast(&collector), .emit = Collector.emit });
    defer clearActive();

    const sink = active() orelse return error.TestUnexpectedResult;
    sink.emitEvent(.{ .tool_call = .{ .name = "shell", .arguments_json = "{}" } });
    try std.testing.expectEqual(@as(usize, 1), collector.calls);
    try std.testing.expectEqualStrings("shell", collector.last_name);
    clearActive();
    try std.testing.expect(active() == null);
}
