const std = @import("std");
const root = @import("root.zig");
const Tool = root.Tool;
const ToolResult = root.ToolResult;
const JsonObjectMap = root.JsonObjectMap;
const mem_root = @import("../memory/root.zig");
const util = @import("../util.zig");

fn entryText(allocator: std.mem.Allocator, entry: mem_root.SessionEntry) ![]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, entry.data_json, .{}) catch {
        return allocator.dupe(u8, entry.data_json);
    };
    defer parsed.deinit();
    if (parsed.value != .object) return allocator.dupe(u8, entry.data_json);
    const obj = parsed.value.object;
    const fields = [_][]const u8{ "text", "output", "summary", "name" };
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    for (fields) |field| {
        if (obj.get(field)) |value| {
            if (value == .string and value.string.len > 0) {
                if (out.items.len > 0) try out.append(allocator, ' ');
                try out.appendSlice(allocator, value.string);
            }
        }
    }
    if (out.items.len == 0) return allocator.dupe(u8, entry.data_json);
    return out.toOwnedSlice(allocator);
}

/// Find the seq of the latest compaction/reset marker's head entry.
/// Returns null when no marker exists.
fn activeHeadSeq(allocator: std.mem.Allocator, entries: []const mem_root.SessionEntry) ?u64 {
    var i: usize = entries.len;
    while (i > 0) {
        i -= 1;
        const e = entries[i];
        if (!std.mem.eql(u8, e.kind, "compaction") and !std.mem.eql(u8, e.kind, "reset")) continue;
        var parsed = std.json.parseFromSlice(std.json.Value, allocator, e.data_json, .{}) catch return null;
        defer parsed.deinit();
        if (parsed.value != .object) return null;
        const head_val = parsed.value.object.get("head") orelse return null;
        if (head_val != .string) return null;
        if (std.mem.eql(u8, head_val.string, "self")) return e.seq;
        for (entries) |candidate| {
            if (std.mem.eql(u8, candidate.id, head_val.string)) return candidate.seq;
        }
        return e.seq;
    }
    return null;
}

pub const HistorySearchTool = struct {
    pub const tool_name = "history_search";
    pub const tool_description = "Search older conversation transcript entries that were compacted out of the active context. Returns matching entry ids and snippets; use history_read for the full entry.";
    pub const tool_params =
        \\{"type":"object","properties":{"query":{"type":"string","description":"Case-insensitive text to search for in older transcript entries"},"limit":{"type":"integer","description":"Max matches to return (default: 5, max: 20)"}},"required":["query"]}
    ;

    pub const vtable = root.ToolVTable(@This());

    pub fn tool(self: *HistorySearchTool) Tool {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    pub fn execute(_: *HistorySearchTool, allocator: std.mem.Allocator, args: JsonObjectMap) !ToolResult {
        const query = root.getString(args, "query") orelse
            return ToolResult{ .success = false, .output = try allocator.dupe(u8, "history_search requires a 'query' string"), .error_msg = try allocator.dupe(u8, "missing query") };
        if (query.len == 0) {
            return ToolResult{ .success = false, .output = try allocator.dupe(u8, "history_search requires a non-empty 'query'"), .error_msg = try allocator.dupe(u8, "empty query") };
        }
        const limit_raw = root.getInt(args, "limit") orelse 5;
        const limit: usize = if (limit_raw > 0 and limit_raw <= 20) @intCast(limit_raw) else 5;

        const store = root.threadHistoryStore() orelse
            return ToolResult{ .success = false, .output = try allocator.dupe(u8, "No durable transcript is available in this session."), .error_msg = try allocator.dupe(u8, "no transcript") };
        const session_key = root.threadHistoryKey() orelse
            return ToolResult{ .success = false, .output = try allocator.dupe(u8, "No durable transcript is available in this session."), .error_msg = try allocator.dupe(u8, "no transcript") };
        if (!store.supportsEntries()) {
            return ToolResult{ .success = true, .output = try allocator.dupe(u8, "No durable transcript entries are stored for this session.") };
        }

        const entries = store.loadEntries(allocator, session_key) catch |err| {
            return ToolResult{ .success = false, .output = try std.fmt.allocPrint(allocator, "Failed to load transcript entries: {s}", .{@errorName(err)}), .error_msg = try allocator.dupe(u8, "load failed") };
        };
        defer mem_root.freeSessionEntries(allocator, entries);

        const head_seq = activeHeadSeq(allocator, entries);
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(allocator);
        var matches: usize = 0;
        var scanned: usize = 0;
        for (entries) |entry| {
            if (head_seq) |hs| {
                if (entry.seq >= hs) break;
            }
            if (std.mem.eql(u8, entry.kind, "compaction") or std.mem.eql(u8, entry.kind, "reset") or std.mem.eql(u8, entry.kind, "system")) continue;
            scanned += 1;
            const text = try entryText(allocator, entry);
            defer allocator.free(text);
            const pos = std.ascii.indexOfIgnoreCase(text, query) orelse continue;
            if (matches >= limit) break;
            const window_start = if (pos > 60) pos - 60 else 0;
            const window_len = @min(text.len - window_start, 240);
            const snippet = util.truncateUtf8(text[window_start .. window_start + window_len], window_len);
            try out.print(allocator, "[seq={d} id={s} kind={s}] {s}\n", .{ entry.seq, entry.id, entry.kind, snippet });
            matches += 1;
        }

        if (matches == 0) {
            out.deinit(allocator);
            const msg = try std.fmt.allocPrint(allocator, "No archived transcript entries matched '{s}' ({d} archived entries scanned).", .{ query, scanned });
            return ToolResult{ .success = true, .output = msg };
        }
        var result = out;
        try result.print(allocator, "Found {d} archived transcript match(es). Use history_read with an entry id or seq for the full entry.\n", .{matches});
        return ToolResult{ .success = true, .output = try result.toOwnedSlice(allocator) };
    }
};

pub const HistoryReadTool = struct {
    pub const tool_name = "history_read";
    pub const tool_description = "Read one full transcript entry (including entries compacted out of the active context) by entry_id or seq.";
    pub const tool_params =
        \\{"type":"object","properties":{"entry_id":{"type":"string","description":"Transcript entry id returned by history_search"},"seq":{"type":"integer","description":"Transcript entry sequence number returned by history_search"}}}
    ;

    pub const vtable = root.ToolVTable(@This());

    pub fn tool(self: *HistoryReadTool) Tool {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    pub fn execute(_: *HistoryReadTool, allocator: std.mem.Allocator, args: JsonObjectMap) !ToolResult {
        const entry_id = root.getString(args, "entry_id");
        const seq_opt = root.getInt(args, "seq");
        if ((entry_id == null or entry_id.?.len == 0) and seq_opt == null) {
            return ToolResult{ .success = false, .output = try allocator.dupe(u8, "history_read requires 'entry_id' or 'seq'"), .error_msg = try allocator.dupe(u8, "missing selector") };
        }
        const store = root.threadHistoryStore() orelse
            return ToolResult{ .success = false, .output = try allocator.dupe(u8, "No durable transcript is available in this session."), .error_msg = try allocator.dupe(u8, "no transcript") };
        const session_key = root.threadHistoryKey() orelse
            return ToolResult{ .success = false, .output = try allocator.dupe(u8, "No durable transcript is available in this session."), .error_msg = try allocator.dupe(u8, "no transcript") };
        if (!store.supportsEntries()) {
            return ToolResult{ .success = true, .output = try allocator.dupe(u8, "No durable transcript entries are stored for this session.") };
        }

        const entries = store.loadEntries(allocator, session_key) catch |err| {
            return ToolResult{ .success = false, .output = try std.fmt.allocPrint(allocator, "Failed to load transcript entries: {s}", .{@errorName(err)}), .error_msg = try allocator.dupe(u8, "load failed") };
        };
        defer mem_root.freeSessionEntries(allocator, entries);

        var found: ?mem_root.SessionEntry = null;
        for (entries) |entry| {
            if (entry_id) |eid| {
                if (eid.len > 0 and std.mem.eql(u8, entry.id, eid)) {
                    found = entry;
                    break;
                }
            }
            if (seq_opt) |seq| {
                if (entry.seq == @as(u64, @intCast(@max(seq, 0)))) {
                    found = entry;
                    break;
                }
            }
        }
        const entry = found orelse {
            return ToolResult{ .success = false, .output = try allocator.dupe(u8, "No transcript entry matched that id or seq."), .error_msg = try allocator.dupe(u8, "not found") };
        };

        const text = try entryText(allocator, entry);
        defer allocator.free(text);
        const out = try std.fmt.allocPrint(allocator, "kind={s} seq={d} id={s}\n{s}", .{ entry.kind, entry.seq, entry.id, text });
        return ToolResult{ .success = true, .output = out };
    }
};

test "history tools: archived entries remain searchable and readable after compaction head" {
    const allocator = std.testing.allocator;
    const mem_mod = @import("../memory/root.zig");
    const tp = @import("../agent/turn_persistence.zig");

    var mem = try mem_mod.SqliteMemory.init(allocator, ":memory:");
    defer mem.deinit();
    const store = mem.sessionStore();

    const old_id = tp.commitUserEntry(allocator, store, "sess-1", "please remember /old/path.txt from earlier").?;
    defer allocator.free(old_id);
    const kept_id = tp.commitUserEntry(allocator, store, "sess-1", "recent kept question").?;
    defer allocator.free(kept_id);

    const marker_json = try tp.encodeMarkerEntry(allocator, "## Goal\n(old summary)", kept_id);
    defer allocator.free(marker_json);
    const marker_id = tp.commitEntry(allocator, store, "sess-1", "compaction", marker_json).?;
    defer allocator.free(marker_id);

    root.setThreadHistorySession(store, "sess-1");
    defer root.setThreadHistorySession(null, null);

    var search = HistorySearchTool{};
    const search_tool = search.tool();
    var parsed_search = try root.parseTestArgs("{\"query\":\"/old/path.txt\"}");
    defer parsed_search.deinit();
    const search_result = try search_tool.execute(allocator, parsed_search.value.object);
    defer allocator.free(search_result.output);
    try std.testing.expect(search_result.success);
    try std.testing.expect(std.mem.indexOf(u8, search_result.output, old_id) != null);

    var read = HistoryReadTool{};
    const read_tool = read.tool();
    const read_args = try std.fmt.allocPrint(allocator, "{{\"entry_id\":\"{s}\"}}", .{old_id});
    defer allocator.free(read_args);
    var parsed_read = try root.parseTestArgs(read_args);
    defer parsed_read.deinit();
    const read_result = try read_tool.execute(allocator, parsed_read.value.object);
    defer allocator.free(read_result.output);
    try std.testing.expect(read_result.success);
    try std.testing.expect(std.mem.indexOf(u8, read_result.output, "/old/path.txt") != null);
}
