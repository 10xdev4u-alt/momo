const std = @import("std");
const root = @import("root.zig");
const Tool = root.Tool;
const ToolResult = root.ToolResult;
const JsonObjectMap = root.JsonObjectMap;
const config_mod = @import("../config.zig");
const memory_mod = @import("../memory/root.zig");
const team = @import("../team.zig");

/// Team (Phase 5): delegate a task to an agent running on another Momo node
/// over its A2A endpoint. The remote node owns the delegated session.
pub const DelegateToPeerTool = struct {
    config: ?*const config_mod.Config = null,
    store: ?memory_mod.SessionStore = null,

    pub const tool_name = "delegate_to_peer";
    pub const tool_description = "Delegate a subtask to another Momo node's agent over A2A. Use when the task belongs to a peer server.";
    pub const tool_params =
        \\{"type":"object","properties":{"peer":{"type":"string","minLength":1,"description":"Peer node id from the team registry"},"prompt":{"type":"string","minLength":1,"description":"The task/prompt to send to the peer agent"},"agent":{"type":"string","description":"Optional named agent on the peer node"},"context":{"type":"string","description":"Optional context to prepend"},"session":{"type":"string","description":"Optional remote session id (contextId) to continue"}},"required":["peer","prompt"]}
    ;

    const vtable = root.ToolVTable(@This());

    pub fn tool(self: *DelegateToPeerTool) Tool {
        return .{
            .ptr = @ptrCast(self),
            .vtable = &vtable,
        };
    }

    pub fn execute(self: *DelegateToPeerTool, allocator: std.mem.Allocator, args: JsonObjectMap) !ToolResult {
        const cfg = self.config orelse return ToolResult.fail("team peer registry is not configured");
        const peer = root.getString(args, "peer") orelse
            return ToolResult.fail("Missing 'peer' parameter");
        const prompt = root.getString(args, "prompt") orelse
            return ToolResult.fail("Missing 'prompt' parameter");
        const trimmed_prompt = std.mem.trim(u8, prompt, " \t\n");
        if (trimmed_prompt.len == 0) return ToolResult.fail("'prompt' parameter must not be empty");

        const agent = root.getString(args, "agent");
        const context = root.getString(args, "context");
        const session = root.getString(args, "session");

        const resolved_node_id = team.resolveNodeId(allocator, cfg, self.store) catch null;
        defer if (resolved_node_id) |nid| allocator.free(nid);
        var team_cfg = team.loadTeamConfig(allocator, cfg) catch team.TeamConfig{};
        defer team_cfg.deinit(allocator);

        const report = team.delegateToPeer(
            allocator,
            team_cfg.peers,
            resolved_node_id orelse "",
            peer,
            agent,
            session,
            trimmed_prompt,
            context,
        ) catch |err| {
            const msg = std.fmt.allocPrint(allocator, "delegate_to_peer failed: {s}", .{@errorName(err)}) catch return ToolResult.fail("delegate_to_peer failed");
            return .{ .success = false, .output = "", .error_msg = msg };
        };
        return .{ .success = true, .output = report };
    }
};
