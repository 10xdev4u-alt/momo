const std = @import("std");
const root = @import("root.zig");
const Tool = root.Tool;
const ToolResult = root.ToolResult;
const JsonObjectMap = root.JsonObjectMap;
const mem_root = @import("../memory/root.zig");
const Memory = mem_root.Memory;
const MemoryEntry = mem_root.MemoryEntry;

pub const MemorySearchTool = struct {
    memory: ?Memory = null,
    mem_rt: ?*mem_root.MemoryRuntime = null,

    pub const tool_name = "memory_search";
    pub const tool_description = "Search long-term memory for facts, preferences, or past context. Returns matching keys and snippets; use memory_read for the full entry.";
    pub const tool_params =
        \\{"type":"object","properties":{"query":{"type":"string","description":"Keywords or phrase to search for in memory"},"limit":{"type":"integer","description":"Max results to return (default: 5, max: 20)"}},"required":["query"]}
    ;

    pub const vtable = root.ToolVTable(@This());

    pub fn tool(self: *MemorySearchTool) Tool {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    pub fn execute(self: *MemorySearchTool, allocator: std.mem.Allocator, args: JsonObjectMap) !ToolResult {
        const m = self.memory orelse {
            return ToolResult{ .success = false, .output = try allocator.dupe(u8, "Memory backend not configured."), .error_msg = try allocator.dupe(u8, "no memory") };
        };
        const query = root.getString(args, "query") orelse {
            return ToolResult{ .success = false, .output = try allocator.dupe(u8, "memory_search requires a 'query' string"), .error_msg = try allocator.dupe(u8, "missing query") };
        };
        const limit_raw = root.getInt(args, "limit") orelse 5;
        const limit: usize = if (limit_raw > 0 and limit_raw <= 20) @intCast(limit_raw) else 5;

        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(allocator);
        var count: usize = 0;

        if (self.mem_rt) |rt| {
            const candidates: []mem_root.RetrievalCandidate = rt.search(allocator, query, limit, root.threadMemorySessionId()) catch &.{};
            defer mem_root.retrieval.freeCandidates(allocator, candidates);
            for (candidates) |cand| {
                if (count >= limit) break;
                try out.print(allocator, "- {s}: {s}\n", .{ cand.key, cand.snippet });
                count += 1;
            }
        }
        if (count < limit) {
            const session_id = root.threadMemorySessionId();
            const entries: []MemoryEntry = m.recall(allocator, query, limit, session_id) catch &.{};
            defer mem_root.freeEntries(allocator, entries);
            for (entries) |entry| {
                if (count >= limit) break;
                try out.print(allocator, "- {s}: {s}\n", .{ entry.key, entry.content });
                count += 1;
            }
        }
        if (count == 0) {
            out.deinit(allocator);
            return ToolResult{ .success = true, .output = try std.fmt.allocPrint(allocator, "No memory entries matched '{s}'.", .{query}) };
        }
        return ToolResult{ .success = true, .output = try out.toOwnedSlice(allocator) };
    }
};
