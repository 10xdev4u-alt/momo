//! Handoff tool (W9): record a reset entry with a note and continue the run in
//! a fresh context. The agent intercepts calls named `handoff` after the tool
//! round to drop older history from future requests (see `Agent.applyHandoff`).

const std = @import("std");
const root = @import("root.zig");
const Tool = root.Tool;
const ToolResult = root.ToolResult;
const JsonObjectMap = root.JsonObjectMap;

pub const HandoffTool = struct {
    pub const tool_name = "handoff";
    pub const tool_description = "Start a fresh context for this conversation. Records a reset entry with your note; older context is no longer sent to the model.";
    pub const tool_params =
        \\{"type":"object","properties":{"note":{"type":"string","description":"Summary of the current state and what to continue with"}},"required":["note"]}
    ;

    const vtable = root.ToolVTable(@This());

    pub fn tool(self: *HandoffTool) Tool {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    pub fn execute(self: *HandoffTool, allocator: std.mem.Allocator, args: JsonObjectMap) !ToolResult {
        _ = self;
        const note = root.getString(args, "note") orelse
            return ToolResult.fail("invalid_arguments: missing 'note'");
        if (std.mem.trim(u8, note, " \t\r\n").len == 0) {
            return ToolResult.fail("invalid_arguments: 'note' must not be empty");
        }
        return ToolResult.ok(try std.fmt.allocPrint(allocator, "Handoff recorded. Continuing in a fresh context with your note: {s}", .{note}));
    }
};

test "handoff tool requires a note" {
    const allocator = std.testing.allocator;
    var ht = HandoffTool{};
    const t = ht.tool();
    try std.testing.expectEqualStrings("handoff", t.name());
    const parsed = try root.parseTestArgs("{}");
    defer parsed.deinit();
    const result = try t.execute(allocator, parsed.value.object);
    try std.testing.expect(!result.success);
    try std.testing.expect(result.error_msg != null and std.mem.indexOf(u8, result.error_msg.?, "invalid_arguments") != null);
    const parsed_ok = try root.parseTestArgs("{\"note\":\"continue the migration\"}");
    defer parsed_ok.deinit();
    const ok = try t.execute(allocator, parsed_ok.value.object);
    defer allocator.free(ok.output);
    try std.testing.expect(ok.success);
    try std.testing.expect(std.mem.indexOf(u8, ok.output, "continue the migration") != null);
}
