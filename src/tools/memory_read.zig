const std = @import("std");
const root = @import("root.zig");
const Tool = root.Tool;
const ToolResult = root.ToolResult;
const JsonObjectMap = root.JsonObjectMap;
const mem_root = @import("../memory/root.zig");
const Memory = mem_root.Memory;

pub const MemoryReadTool = struct {
    memory: ?Memory = null,

    pub const tool_name = "memory_read";
    pub const tool_description = "Read the full content of one memory entry by key.";
    pub const tool_params =
        \\{"type":"object","properties":{"key":{"type":"string","description":"Memory entry key (from memory_search or memory_list)"}},"required":["key"]}
    ;

    pub const vtable = root.ToolVTable(@This());

    pub fn tool(self: *MemoryReadTool) Tool {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    pub fn execute(self: *MemoryReadTool, allocator: std.mem.Allocator, args: JsonObjectMap) !ToolResult {
        const m = self.memory orelse {
            return ToolResult{ .success = false, .output = try allocator.dupe(u8, "Memory backend not configured."), .error_msg = try allocator.dupe(u8, "no memory") };
        };
        const key = root.getString(args, "key") orelse {
            return ToolResult{ .success = false, .output = try allocator.dupe(u8, "memory_read requires a 'key' string"), .error_msg = try allocator.dupe(u8, "missing key") };
        };
        const session_id = root.threadMemorySessionId();
        var maybe_entry = m.getScoped(allocator, key, session_id) catch null;
        if (maybe_entry == null) {
            maybe_entry = m.get(allocator, key) catch null;
        }
        const entry = maybe_entry orelse {
            return ToolResult{ .success = false, .output = try std.fmt.allocPrint(allocator, "Memory entry '{s}' not found.", .{key}), .error_msg = try allocator.dupe(u8, "not found") };
        };
        defer entry.deinit(allocator);
        const out = try std.fmt.allocPrint(allocator, "key={s} category={s}\n{s}", .{ entry.key, entry.category.toString(), entry.content });
        return ToolResult{ .success = true, .output = out };
    }
};
