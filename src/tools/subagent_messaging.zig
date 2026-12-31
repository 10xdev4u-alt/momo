//! Subagent messaging trio available inside a subagent instead of the parent's
//! `spawn`/`delegate`/`schedule` tools (W7/W9): `subagent_send`,
//! `subagent_answer`, and `subagent_list`.

const std = @import("std");
const root = @import("root.zig");
const Tool = root.Tool;
const ToolResult = root.ToolResult;
const JsonObjectMap = root.JsonObjectMap;
const SubagentManager = @import("../subagent.zig").SubagentManager;

pub const SubagentSendTool = struct {
    manager: ?*SubagentManager = null,

    pub const tool_name = "subagent_send";
    pub const tool_description = "Send a progress note to the parent session for a subagent task.";
    pub const tool_params =
        \\{"type":"object","properties":{"task_id":{"type":"integer"},"message":{"type":"string"}},"required":["task_id","message"]}
    ;
    const vtable = root.ToolVTable(@This());

    pub fn tool(self: *SubagentSendTool) Tool {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    pub fn execute(self: *SubagentSendTool, allocator: std.mem.Allocator, args: JsonObjectMap) !ToolResult {
        const task_id = root.getInt(args, "task_id") orelse
            return ToolResult.fail("invalid_arguments: missing 'task_id'");
        const message = root.getString(args, "message") orelse
            return ToolResult.fail("invalid_arguments: missing 'message'");
        const manager = self.manager orelse return ToolResult.fail("tool_unavailable: no subagent manager");
        manager.pushMessage(@intCast(@max(0, task_id)), message) catch
            return ToolResult.fail("Failed to record subagent message");
        return ToolResult.ok(try std.fmt.allocPrint(allocator, "Message recorded for task {d}.", .{task_id}));
    }
};

pub const SubagentAnswerTool = struct {
    manager: ?*SubagentManager = null,

    pub const tool_name = "subagent_answer";
    pub const tool_description = "Record the final answer for a subagent task.";
    pub const tool_params =
        \\{"type":"object","properties":{"task_id":{"type":"integer"},"text":{"type":"string"}},"required":["task_id","text"]}
    ;
    const vtable = root.ToolVTable(@This());

    pub fn tool(self: *SubagentAnswerTool) Tool {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    pub fn execute(self: *SubagentAnswerTool, allocator: std.mem.Allocator, args: JsonObjectMap) !ToolResult {
        const task_id = root.getInt(args, "task_id") orelse
            return ToolResult.fail("invalid_arguments: missing 'task_id'");
        const text = root.getString(args, "text") orelse
            return ToolResult.fail("invalid_arguments: missing 'text'");
        const manager = self.manager orelse return ToolResult.fail("tool_unavailable: no subagent manager");
        manager.pushMessage(@intCast(@max(0, task_id)), text) catch
            return ToolResult.fail("Failed to record subagent answer");
        return ToolResult.ok(try std.fmt.allocPrint(allocator, "Answer recorded for task {d}.", .{task_id}));
    }
};

pub const SubagentListTool = struct {
    manager: ?*SubagentManager = null,

    pub const tool_name = "subagent_list";
    pub const tool_description = "List subagent tasks known to this runtime with their status and label.";
    pub const tool_params = "{\"type\":\"object\",\"properties\":{}}";
    const vtable = root.ToolVTable(@This());

    pub fn tool(self: *SubagentListTool) Tool {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    pub fn execute(self: *SubagentListTool, allocator: std.mem.Allocator, _: JsonObjectMap) !ToolResult {
        const manager = self.manager orelse return ToolResult.fail("tool_unavailable: no subagent manager");
        const tasks = manager.listTasks(allocator) catch return ToolResult.fail("Failed to list subagent tasks");
        defer manager.freeTaskInfos(allocator, tasks);
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(allocator);
        var writer: std.Io.Writer.Allocating = .fromArrayList(allocator, &buf);
        const w = &writer.writer;
        if (tasks.len == 0) try w.writeAll("No subagent tasks.");
        for (tasks, 0..) |task, idx| {
            if (idx > 0) try w.writeByte('\n');
            try w.print("#{d} [{s}] {s}", .{ task.id, @tagName(task.status), task.label });
        }
        buf = writer.toArrayList();
        return ToolResult.ok(try buf.toOwnedSlice(allocator));
    }
};

pub fn appendSubagentMessagingTools(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(Tool),
    manager: ?*SubagentManager,
) !void {
    const send_tool = try allocator.create(SubagentSendTool);
    send_tool.* = .{ .manager = manager };
    try list.append(allocator, send_tool.tool());

    const answer_tool = try allocator.create(SubagentAnswerTool);
    answer_tool.* = .{ .manager = manager };
    try list.append(allocator, answer_tool.tool());

    const list_tool = try allocator.create(SubagentListTool);
    list_tool.* = .{ .manager = manager };
    try list.append(allocator, list_tool.tool());
}

test "subagent messaging trio names and schema" {
    var send_tool = SubagentSendTool{};
    var answer_tool = SubagentAnswerTool{};
    var list_tool = SubagentListTool{};
    try std.testing.expectEqualStrings("subagent_send", send_tool.tool().name());
    try std.testing.expectEqualStrings("subagent_answer", answer_tool.tool().name());
    try std.testing.expectEqualStrings("subagent_list", list_tool.tool().name());
    try std.testing.expect(std.mem.indexOf(u8, send_tool.tool().parametersJson(), "task_id") != null);
}
