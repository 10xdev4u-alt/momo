//! Deferred tool discovery (W8): `tool_search` and `describe_tools`.
//!
//! Tools are classified into namespaces (see `root.catalogForTool`). When
//! deferred mode is active only `direct` tools are offered in the native tools
//! array; deferred tools stay callable once described. `tool_search` finds
//! candidates by name/namespace/description and `describe_tools` returns the
//! full schema, which makes the tool offered on the next turn.

const std = @import("std");
const root = @import("root.zig");
const Tool = root.Tool;
const ToolResult = root.ToolResult;
const JsonObjectMap = root.JsonObjectMap;

pub const CatalogEntry = struct {
    name: []const u8,
    namespace: []const u8,
    description: []const u8,
    parameters_json: []const u8,
    direct: bool,
};

fn containsAsciiIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn scoreEntry(entry: CatalogEntry, query: []const u8) u32 {
    var score: u32 = 0;
    if (std.ascii.eqlIgnoreCase(entry.name, query)) score += 100;
    if (containsAsciiIgnoreCase(entry.name, query)) score += 20;
    if (containsAsciiIgnoreCase(entry.namespace, query)) score += 8;
    if (containsAsciiIgnoreCase(entry.description, query)) score += 4;
    var tokens = std.mem.tokenizeAny(u8, query, " \t\r\n_,.-/");
    while (tokens.next()) |tok| {
        if (containsAsciiIgnoreCase(entry.name, tok)) score += 12;
        if (containsAsciiIgnoreCase(entry.namespace, tok)) score += 4;
        if (containsAsciiIgnoreCase(entry.description, tok)) score += 2;
    }
    return score;
}

pub const ToolSearchTool = struct {
    entries: []const CatalogEntry = &.{},

    pub const tool_name = "tool_search";
    pub const tool_description = "Search the deferred tool catalog by name, description, or namespace. Returns matching tool names; call describe_tools on a name to load its schema and make it callable.";
    pub const tool_params =
        \\{"type":"object","properties":{"query":{"type":"string","description":"Words describing what you need"},"namespace":{"type":"string","description":"Optional namespace filter"},"limit":{"type":"integer","description":"Maximum matches (default 5)"}},"required":["query"]}
    ;

    const vtable = Tool.VTable{
        .execute = &executeVtable,
        .name = &nameVtable,
        .description = &descriptionVtable,
        .parameters_json = &paramsVtable,
        .deinit = &deinitVtable,
    };

    fn executeVtable(ptr: *anyopaque, allocator: std.mem.Allocator, args: JsonObjectMap) anyerror!ToolResult {
        const self: *ToolSearchTool = @ptrCast(@alignCast(ptr));
        return self.execute(allocator, args);
    }

    fn nameVtable(_: *anyopaque) []const u8 {
        return tool_name;
    }

    fn descriptionVtable(_: *anyopaque) []const u8 {
        return tool_description;
    }

    fn paramsVtable(_: *anyopaque) []const u8 {
        return tool_params;
    }

    fn deinitVtable(ptr: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *ToolSearchTool = @ptrCast(@alignCast(ptr));
        if (self.entries.len > 0) allocator.free(self.entries);
        allocator.destroy(self);
    }

    pub fn tool(self: *ToolSearchTool) Tool {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    pub fn execute(self: *ToolSearchTool, allocator: std.mem.Allocator, args: JsonObjectMap) !ToolResult {
        const query = root.getString(args, "query") orelse
            return ToolResult.fail("invalid_arguments: missing 'query'");
        const ns_filter = root.getString(args, "namespace");
        const limit_raw = root.getInt(args, "limit") orelse 5;
        const limit: usize = @intCast(@max(1, @min(limit_raw, 20)));

        const Scored = struct { entry: CatalogEntry, score: u32 };
        var scored: std.ArrayListUnmanaged(Scored) = .empty;
        defer scored.deinit(allocator);
        for (self.entries) |entry| {
            if (ns_filter) |ns| {
                if (!std.ascii.eqlIgnoreCase(entry.namespace, ns)) continue;
            }
            const s = scoreEntry(entry, query);
            if (s == 0) continue;
            try scored.append(allocator, .{ .entry = entry, .score = s });
        }
        if (scored.items.len == 0) {
            return ToolResult.ok(try std.fmt.allocPrint(allocator, "No deferred tools match '{s}'.", .{query}));
        }
        // Top-N by score (insertion sort; small catalog).
        var i: usize = 1;
        while (i < scored.items.len) : (i += 1) {
            const key = scored.items[i];
            var j = i;
            while (j > 0 and scored.items[j - 1].score < key.score) : (j -= 1) {
                scored.items[j] = scored.items[j - 1];
            }
            scored.items[j] = key;
        }
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(allocator);
        var writer: std.Io.Writer.Allocating = .fromArrayList(allocator, &buf);
        const w = &writer.writer;
        const n = @min(limit, scored.items.len);
        for (scored.items[0..n], 0..) |item, idx| {
            if (idx > 0) try w.writeByte('\n');
            const desc = item.entry.description;
            const preview = desc[0..@min(desc.len, 120)];
            try w.print("- {s} [{s}]: {s}", .{ item.entry.name, item.entry.namespace, preview });
        }
        buf = writer.toArrayList();
        return ToolResult.ok(try buf.toOwnedSlice(allocator));
    }
};

pub const DescribeToolsTool = struct {
    entries: []const CatalogEntry = &.{},

    pub const tool_name = "describe_tools";
    pub const tool_description = "Load the full schema of one or more deferred tools by name. Described tools become callable from the next turn on.";
    pub const tool_params =
        \\{"type":"object","properties":{"names":{"type":"array","items":{"type":"string"},"description":"Tool names from tool_search"}},"required":["names"]}
    ;

    const vtable = Tool.VTable{
        .execute = &executeVtable,
        .name = &nameVtable,
        .description = &descriptionVtable,
        .parameters_json = &paramsVtable,
        .deinit = &deinitVtable,
    };

    fn executeVtable(ptr: *anyopaque, allocator: std.mem.Allocator, args: JsonObjectMap) anyerror!ToolResult {
        const self: *DescribeToolsTool = @ptrCast(@alignCast(ptr));
        return self.execute(allocator, args);
    }

    fn nameVtable(_: *anyopaque) []const u8 {
        return tool_name;
    }

    fn descriptionVtable(_: *anyopaque) []const u8 {
        return tool_description;
    }

    fn paramsVtable(_: *anyopaque) []const u8 {
        return tool_params;
    }

    fn deinitVtable(ptr: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *DescribeToolsTool = @ptrCast(@alignCast(ptr));
        if (self.entries.len > 0) allocator.free(self.entries);
        allocator.destroy(self);
    }

    pub fn tool(self: *DescribeToolsTool) Tool {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    pub fn execute(self: *DescribeToolsTool, allocator: std.mem.Allocator, args: JsonObjectMap) !ToolResult {
        const names_val = args.get("names") orelse
            return ToolResult.fail("invalid_arguments: missing 'names'");
        if (names_val != .array) return ToolResult.fail("invalid_arguments: 'names' must be an array");

        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(allocator);
        var writer: std.Io.Writer.Allocating = .fromArrayList(allocator, &buf);
        const w = &writer.writer;
        var found: usize = 0;
        for (names_val.array.items) |item| {
            if (item != .string) continue;
            const name = item.string;
            var matched: ?CatalogEntry = null;
            for (self.entries) |entry| {
                if (std.mem.eql(u8, entry.name, name)) {
                    matched = entry;
                    break;
                }
            }
            if (matched) |entry| {
                if (found > 0) try w.writeAll("\n\n");
                try w.print("## {s} (namespace: {s})\n{s}\nParameters: {s}", .{
                    entry.name, entry.namespace, entry.description, entry.parameters_json,
                });
                found += 1;
            } else {
                if (found > 0) try w.writeAll("\n\n");
                try w.print("Unknown tool: {s}", .{name});
            }
        }
        if (found == 0 and names_val.array.items.len > 0) {
            buf.deinit(allocator);
            return ToolResult.fail("No known tool names in 'names'");
        }
        buf = writer.toArrayList();
        return ToolResult.ok(try buf.toOwnedSlice(allocator));
    }
};

/// Render the compact namespace section used when deferred discovery is on:
/// one line per namespace with the deferred tool names and a short description,
/// capped to `max_chars` (default 4096).
pub fn buildNamespaceSection(
    allocator: std.mem.Allocator,
    entries: []const CatalogEntry,
    max_chars: usize,
) ![]u8 {
    const NamespaceSummary = struct {
        namespace: []const u8,
        names: std.ArrayListUnmanaged([]const u8) = .empty,
    };
    var groups: std.ArrayListUnmanaged(NamespaceSummary) = .empty;
    defer {
        for (groups.items) |*g| g.names.deinit(allocator);
        groups.deinit(allocator);
    }
    for (entries) |entry| {
        if (entry.direct) continue;
        var placed = false;
        for (groups.items) |*g| {
            if (std.mem.eql(u8, g.namespace, entry.namespace)) {
                try g.names.append(allocator, entry.name);
                placed = true;
                break;
            }
        }
        if (!placed) {
            var g = NamespaceSummary{ .namespace = entry.namespace };
            try g.names.append(allocator, entry.name);
            try groups.append(allocator, g);
        }
    }
    if (groups.items.len == 0) return try allocator.dupe(u8, "");

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(allocator);
    var writer: std.Io.Writer.Allocating = .fromArrayList(allocator, &buf);
    const w = &writer.writer;
    try w.writeAll("Deferred tools are available by namespace. Call `tool_search` to find one, then `describe_tools` to load its schema before calling it.\n");
    for (groups.items) |g| {
        var line: std.ArrayListUnmanaged(u8) = .empty;
        defer line.deinit(allocator);
        var lw: std.Io.Writer.Allocating = .fromArrayList(allocator, &line);
        try lw.writer.print("\n- {s}: ", .{g.namespace});
        for (g.names.items, 0..) |name, idx| {
            if (idx > 0) try lw.writer.writeAll(", ");
            try lw.writer.writeAll(name);
        }
        line = lw.toArrayList();
        if (buf.items.len + line.items.len > max_chars) {
            const remaining = max_chars -| buf.items.len;
            if (remaining > 16) try w.writeAll(line.items[0..@min(remaining, line.items.len)]);
            break;
        }
        try w.writeAll(line.items);
        buf = writer.toArrayList();
    }
    buf = writer.toArrayList();
    return try buf.toOwnedSlice(allocator);
}

test "discovery: tool_search ranks by name and namespace" {
    const allocator = std.testing.allocator;
    const entries = [_]CatalogEntry{
        .{ .name = "git", .namespace = "fs", .description = "Run git operations", .parameters_json = "{}", .direct = false },
        .{ .name = "memory_store", .namespace = "memory", .description = "Store a memory fact", .parameters_json = "{}", .direct = false },
        .{ .name = "calculator", .namespace = "compute", .description = "Evaluate arithmetic", .parameters_json = "{}", .direct = false },
    };
    var search_tool = ToolSearchTool{ .entries = &entries };
    const parsed = try root.parseTestArgs("{\"query\":\"git\",\"limit\":2}");
    defer parsed.deinit();
    const result = try search_tool.execute(allocator, parsed.value.object);
    defer if (result.output.len > 0) allocator.free(result.output);
    try std.testing.expect(result.success);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "- git [fs]") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "memory_store") == null);
}

test "discovery: describe_tools returns schema for known names" {
    const allocator = std.testing.allocator;
    const entries = [_]CatalogEntry{
        .{ .name = "git", .namespace = "fs", .description = "Run git operations", .parameters_json = "{\"type\":\"object\"}", .direct = false },
    };
    var describe_tool = DescribeToolsTool{ .entries = &entries };
    const parsed = try root.parseTestArgs("{\"names\":[\"git\",\"nope\"]}");
    defer parsed.deinit();
    const result = try describe_tool.execute(allocator, parsed.value.object);
    defer if (result.output.len > 0) allocator.free(result.output);
    try std.testing.expect(result.success);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "## git (namespace: fs)") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "Unknown tool: nope") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "{\"type\":\"object\"}") != null);
}

test "discovery: namespace section lists deferred tools only" {
    const allocator = std.testing.allocator;
    const entries = [_]CatalogEntry{
        .{ .name = "shell", .namespace = "shell", .description = "Run shell", .parameters_json = "{}", .direct = true },
        .{ .name = "git", .namespace = "fs", .description = "Run git", .parameters_json = "{}", .direct = false },
        .{ .name = "calculator", .namespace = "compute", .description = "Math", .parameters_json = "{}", .direct = false },
    };
    const section = try buildNamespaceSection(allocator, &entries, 4096);
    defer allocator.free(section);
    try std.testing.expect(std.mem.indexOf(u8, section, "- fs: git") != null);
    try std.testing.expect(std.mem.indexOf(u8, section, "- compute: calculator") != null);
    try std.testing.expect(std.mem.indexOf(u8, section, "shell") == null);
}
