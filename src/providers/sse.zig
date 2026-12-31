const std = @import("std");
const std_compat = @import("compat");
const root = @import("root.zig");
const http_util = @import("../http_util.zig");
const error_classify = @import("error_classify.zig");
const verbose = @import("../verbose.zig");
const log = std.log.scoped(.provider_sse);

var curl_fail_fast_arg_mutex: std_compat.sync.Mutex = .{};
var curl_fail_with_body_supported_cache: ?bool = null;
const stream_stall_detection_args = [_][]const u8{
    "--speed-limit",
    "1",
    "--speed-time",
    "60",
};

fn finalizeStreamResult(
    allocator: std.mem.Allocator,
    accumulated: []const u8,
    stream_usage: ?root.TokenUsage,
    tool_calls: []const root.ToolCall,
    reasoning_blocks: []const root.ReasoningBlock,
) !root.StreamChatResult {
    var content: ?[]const u8 = null;
    var reasoning_content: ?[]const u8 = null;
    if (accumulated.len > 0) {
        const split = try root.splitThinkContent(allocator, accumulated);
        content = split.visible;
        reasoning_content = split.reasoning;
    }

    var usage = stream_usage orelse root.TokenUsage{};
    if (usage.completion_tokens == 0) {
        usage.completion_tokens = @intCast((accumulated.len + 3) / 4);
    }

    return .{
        .content = content,
        .reasoning_content = reasoning_content,
        .usage = usage,
        .model = "",
        .tool_calls = tool_calls,
        .reasoning_blocks = reasoning_blocks,
    };
}

fn parseCurlVersionComponent(component: []const u8) ?u32 {
    var end: usize = 0;
    while (end < component.len and std.ascii.isDigit(component[end])) : (end += 1) {}
    if (end == 0) return null;
    return std.fmt.parseInt(u32, component[0..end], 10) catch null;
}

fn parseCurlVersionTriplet(version_line: []const u8) ?[3]u32 {
    const prefix = "curl ";
    if (!std.mem.startsWith(u8, version_line, prefix)) return null;

    const version_tail = version_line[prefix.len..];
    const version_end = std.mem.indexOfScalar(u8, version_tail, ' ') orelse version_tail.len;
    const version_token = version_tail[0..version_end];

    var parts = std.mem.splitScalar(u8, version_token, '.');
    const major = parseCurlVersionComponent(parts.next() orelse return null) orelse return null;
    const minor = parseCurlVersionComponent(parts.next() orelse return null) orelse return null;
    const patch = parseCurlVersionComponent(parts.next() orelse return null) orelse return null;
    return .{ major, minor, patch };
}

fn curlVersionSupportsFailWithBody(version_line: []const u8) bool {
    const version = parseCurlVersionTriplet(version_line) orelse return false;
    if (version[0] != 7) return version[0] > 7;
    if (version[1] != 76) return version[1] > 76;
    return version[2] >= 0;
}

fn detectCurlFailWithBodySupport(allocator: std.mem.Allocator) bool {
    const result = std_compat.process.Child.run(.{
        .allocator = allocator,
        .argv = &.{ "curl", "--version" },
        .max_output_bytes = 1024,
    }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    switch (result.term) {
        .exited => |code| if (code != 0) return false,
        else => return false,
    }

    const trimmed = std.mem.trim(u8, result.stdout, " \n\r\t");
    var line_it = std.mem.splitScalar(u8, trimmed, '\n');
    return curlVersionSupportsFailWithBody(line_it.first());
}

/// Prefer `--fail-with-body` so JSON API errors remain classifiable, but fall
/// back to `-f` on curl releases older than 7.76.0 where the newer flag fails.
pub fn curlFailFastArg(allocator: std.mem.Allocator) []const u8 {
    curl_fail_fast_arg_mutex.lock();
    defer curl_fail_fast_arg_mutex.unlock();

    if (curl_fail_with_body_supported_cache == null) {
        curl_fail_with_body_supported_cache = detectCurlFailWithBodySupport(allocator);
    }

    return if (curl_fail_with_body_supported_cache.?) "--fail-with-body" else "-f";
}

pub fn appendCurlStallDetectionArgs(argv_buf: [][]const u8, argc: *usize) void {
    for (stream_stall_detection_args) |arg| {
        argv_buf[argc.*] = arg;
        argc.* += 1;
    }
}

/// Content delta from an SSE chunk.
pub const DeltaContent = union(enum) {
    text: []const u8,
    reasoning: []const u8,

    pub fn deinit(self: DeltaContent, allocator: std.mem.Allocator) void {
        switch (self) {
            .text => |t| allocator.free(t),
            .reasoning => |r| allocator.free(r),
        }
    }
};

/// A single streamed tool-call delta from an OpenAI-compatible stream.
pub const ToolCallDelta = struct {
    index: usize = 0,
    id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    arguments: []const u8 = "",

    pub fn deinit(self: *const ToolCallDelta, allocator: std.mem.Allocator) void {
        if (self.id) |v| allocator.free(v);
        if (self.name) |v| allocator.free(v);
        if (self.arguments.len > 0) allocator.free(self.arguments);
    }
};

/// Accumulates streamed tool-call deltas (OpenAI and Anthropic styles) into
/// complete `root.ToolCall` items, preserving call order by stream index.
pub const ToolCallAssembler = struct {
    entries: std.ArrayListUnmanaged(Entry) = .empty,

    const Entry = struct {
        index: usize,
        id: std.ArrayListUnmanaged(u8) = .empty,
        name: std.ArrayListUnmanaged(u8) = .empty,
        arguments: std.ArrayListUnmanaged(u8) = .empty,
        /// True once the provider signalled the call finished (OpenAI
        /// `finish_reason`, Anthropic `content_block_stop`).
        complete: bool = false,
    };

    pub fn deinit(self: *ToolCallAssembler, allocator: std.mem.Allocator) void {
        for (self.entries.items) |*e| {
            e.id.deinit(allocator);
            e.name.deinit(allocator);
            e.arguments.deinit(allocator);
        }
        self.entries.deinit(allocator);
        self.entries = .empty;
    }

    fn ensureEntry(self: *ToolCallAssembler, allocator: std.mem.Allocator, index: usize) !*Entry {
        for (self.entries.items) |*e| {
            if (e.index == index) return e;
        }
        try self.entries.append(allocator, .{ .index = index });
        return &self.entries.items[self.entries.items.len - 1];
    }

    /// Apply an OpenAI `delta.tool_calls[]` item.
    pub fn addOpenAiDelta(
        self: *ToolCallAssembler,
        allocator: std.mem.Allocator,
        index: usize,
        id: ?[]const u8,
        name: ?[]const u8,
        arguments: []const u8,
    ) !void {
        const e = try self.ensureEntry(allocator, index);
        if (id) |v| {
            if (v.len > 0 and e.id.items.len == 0) try e.id.appendSlice(allocator, v);
        }
        if (name) |v| {
            if (v.len > 0) try e.name.appendSlice(allocator, v);
        }
        if (arguments.len > 0) try e.arguments.appendSlice(allocator, arguments);
    }

    /// Apply an Anthropic `content_block_start` of type `tool_use`.
    pub fn addAnthropicStart(
        self: *ToolCallAssembler,
        allocator: std.mem.Allocator,
        index: usize,
        id: []const u8,
        name: []const u8,
    ) !void {
        const e = try self.ensureEntry(allocator, index);
        if (e.id.items.len == 0) try e.id.appendSlice(allocator, id);
        if (e.name.items.len == 0) try e.name.appendSlice(allocator, name);
    }

    /// Apply an Anthropic `content_block_delta` of type `input_json_delta`.
    pub fn addAnthropicJsonDelta(
        self: *ToolCallAssembler,
        allocator: std.mem.Allocator,
        index: usize,
        partial_json: []const u8,
    ) !void {
        const e = try self.ensureEntry(allocator, index);
        try e.arguments.appendSlice(allocator, partial_json);
    }

    /// Mark every assembled call as finished (OpenAI `finish_reason` chunk).
    pub fn markAllComplete(self: *ToolCallAssembler) void {
        for (self.entries.items) |*e| e.complete = true;
    }

    /// Mark one call as finished (Anthropic `content_block_stop`).
    pub fn markComplete(self: *ToolCallAssembler, index: usize) void {
        for (self.entries.items) |*e| {
            if (e.index == index) {
                e.complete = true;
                return;
            }
        }
    }

    /// Produce the assembled tool calls in index order. Empty names are dropped.
    pub fn finish(self: *ToolCallAssembler, allocator: std.mem.Allocator) ![]root.ToolCall {
        return self.finishInternal(allocator, false);
    }

    /// Like `finish`, but only returns calls the provider signalled as finished.
    /// Used on partial-stream recovery so a call whose argument bytes never
    /// arrived is never executed with invented arguments.
    pub fn finishComplete(self: *ToolCallAssembler, allocator: std.mem.Allocator) ![]root.ToolCall {
        return self.finishInternal(allocator, true);
    }

    fn finishInternal(self: *ToolCallAssembler, allocator: std.mem.Allocator, only_complete: bool) ![]root.ToolCall {
        if (self.entries.items.len == 0) return &.{};
        std.mem.sort(Entry, self.entries.items, {}, struct {
            fn lt(_: void, a: Entry, b: Entry) bool {
                return a.index < b.index;
            }
        }.lt);
        var out: std.ArrayListUnmanaged(root.ToolCall) = .empty;
        errdefer {
            for (out.items) |tc| {
                allocator.free(tc.id);
                allocator.free(tc.name);
                allocator.free(tc.arguments);
            }
            out.deinit(allocator);
        }
        for (self.entries.items) |*e| {
            if (e.name.items.len == 0) continue;
            if (only_complete and !e.complete) continue;
            const id = try allocator.dupe(u8, e.id.items);
            errdefer allocator.free(id);
            const name = try allocator.dupe(u8, e.name.items);
            errdefer allocator.free(name);
            const args = if (e.arguments.items.len > 0)
                try allocator.dupe(u8, e.arguments.items)
            else
                try allocator.dupe(u8, "{}");
            errdefer allocator.free(args);
            try out.append(allocator, .{ .id = id, .name = name, .arguments = args });
        }
        return try out.toOwnedSlice(allocator);
    }
};

/// Extract OpenAI `choices[0].delta.tool_calls[]` items from an SSE JSON payload.
/// Returns an owned slice of deltas (caller frees).
pub fn parseOpenAiToolCallDeltas(allocator: std.mem.Allocator, json_str: []const u8) ![]ToolCallDelta {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json_str, .{}) catch
        return error.InvalidSseJson;
    defer parsed.deinit();

    if (parsed.value != .object) return &.{};
    const choices = parsed.value.object.get("choices") orelse return &.{};
    if (choices != .array or choices.array.items.len == 0) return &.{};
    const first = choices.array.items[0];
    if (first != .object) return &.{};
    const delta = first.object.get("delta") orelse return &.{};
    if (delta != .object) return &.{};
    const tcs = delta.object.get("tool_calls") orelse return &.{};
    if (tcs != .array) return &.{};

    var out: std.ArrayListUnmanaged(ToolCallDelta) = .empty;
    errdefer {
        for (out.items) |*d| d.deinit(allocator);
        out.deinit(allocator);
    }
    for (tcs.array.items, 0..) |item, pos| {
        if (item != .object) continue;
        var d = ToolCallDelta{ .index = pos };
        if (item.object.get("index")) |v| {
            if (v == .integer and v.integer >= 0) d.index = @intCast(v.integer);
        }
        if (item.object.get("id")) |v| {
            if (v == .string and v.string.len > 0) d.id = try allocator.dupe(u8, v.string);
        }
        if (item.object.get("function")) |f| {
            if (f == .object) {
                if (f.object.get("name")) |v| {
                    if (v == .string and v.string.len > 0) d.name = try allocator.dupe(u8, v.string);
                }
                if (f.object.get("arguments")) |v| {
                    if (v == .string and v.string.len > 0) d.arguments = try allocator.dupe(u8, v.string);
                }
            }
        }
        try out.append(allocator, d);
    }
    return try out.toOwnedSlice(allocator);
}

/// True when the chunk ends the tool-call turn (`finish_reason == "tool_calls"`).
/// Other reasons (e.g. `length`) mean the call was cut off and must stay incomplete.
fn openAiChunkFinishesToolCalls(data: []const u8) bool {
    const parsed = std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, data, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const choices = parsed.value.object.get("choices") orelse return false;
    if (choices != .array or choices.array.items.len == 0) return false;
    const first = choices.array.items[0];
    if (first != .object) return false;
    const reason = first.object.get("finish_reason") orelse return false;
    return reason == .string and std.mem.eql(u8, reason.string, "tool_calls");
}

/// Parse an OpenAI SSE line for tool-call deltas and apply them to the assembler.
/// Returns true when the line carried tool-call deltas (caller should not text-parse it).
fn applyOpenAiToolCallLine(allocator: std.mem.Allocator, assembler: *ToolCallAssembler, line: []const u8) !bool {
    const trimmed = std_compat.mem.trimRight(u8, line, "\r");
    if (!std.mem.startsWith(u8, trimmed, "data:")) return false;
    const data = if (trimmed.len > 5 and trimmed[5] == ' ') trimmed[6..] else trimmed[5..];
    if (data.len == 0 or std.mem.eql(u8, data, "[DONE]")) return false;
    var had_deltas = false;
    if (std.mem.indexOf(u8, data, "tool_calls") != null) {
        if (parseOpenAiToolCallDeltas(allocator, data)) |deltas| {
            defer {
                for (deltas) |*d| d.deinit(allocator);
                allocator.free(deltas);
            }
            for (deltas) |d| {
                try assembler.addOpenAiDelta(allocator, d.index, d.id, d.name, d.arguments);
            }
            had_deltas = deltas.len > 0;
        } else |_| {}
    }
    if (openAiChunkFinishesToolCalls(data)) {
        assembler.markAllComplete();
    }
    return had_deltas;
}

/// Parse an Anthropic SSE data line for tool-use events and apply them.
/// Handles `content_block_start` (tool_use) and `content_block_delta` (input_json_delta).
fn applyAnthropicToolCallLine(
    allocator: std.mem.Allocator,
    assembler: *ToolCallAssembler,
    current_event: []const u8,
    line: []const u8,
) !bool {
    const trimmed = std_compat.mem.trimRight(u8, line, "\r");
    const is_start = std.mem.eql(u8, current_event, "content_block_start");
    const is_delta = std.mem.eql(u8, current_event, "content_block_delta");
    const is_stop = std.mem.eql(u8, current_event, "content_block_stop");
    if (!is_start and !is_delta and !is_stop) return false;
    if (!std.mem.startsWith(u8, trimmed, "data:")) return false;
    const data = if (trimmed.len > 5 and trimmed[5] == ' ') trimmed[6..] else trimmed[5..];

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, data, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const obj = parsed.value.object;
    const index: usize = blk: {
        if (obj.get("index")) |v| {
            if (v == .integer and v.integer >= 0) break :blk @intCast(v.integer);
        }
        break :blk 0;
    };

    if (is_stop) {
        assembler.markComplete(index);
        return false;
    }

    if (is_start) {
        const cb = obj.get("content_block") orelse return false;
        if (cb != .object) return false;
        const t = cb.object.get("type") orelse return false;
        if (t != .string or !std.mem.eql(u8, t.string, "tool_use")) return false;
        const id = if (cb.object.get("id")) |v| (if (v == .string) v.string else "") else "";
        const name = if (cb.object.get("name")) |v| (if (v == .string) v.string else "") else "";
        try assembler.addAnthropicStart(allocator, index, id, name);
        return true;
    }

    const delta = obj.get("delta") orelse return false;
    if (delta != .object) return false;
    const dtype = delta.object.get("type") orelse return false;
    if (dtype != .string or !std.mem.eql(u8, dtype.string, "input_json_delta")) return false;
    const partial = if (delta.object.get("partial_json")) |v| (if (v == .string) v.string else "") else "";
    if (partial.len == 0) return true;
    try assembler.addAnthropicJsonDelta(allocator, index, partial);
    return true;
}

/// Result of parsing a single SSE line.
pub const SseLineResult = union(enum) {
    /// Text or reasoning delta content (owned, caller frees).
    delta: DeltaContent,
    /// Stream is complete ([DONE] sentinel).
    done: void,
    /// Token usage from a stream chunk.
    usage: root.TokenUsage,
    /// Line should be skipped (empty, comment, or no content).
    skip: void,
};

const THINK_OPEN_TAG = "<think>";
const THINK_CLOSE_TAG = "</think>";

fn closeReasoningBlock(
    allocator: std.mem.Allocator,
    accumulated: *std.ArrayListUnmanaged(u8),
    in_reasoning: *bool,
    callback: root.StreamCallback,
    ctx: *anyopaque,
) !void {
    if (!in_reasoning.*) return;
    in_reasoning.* = false;
    try accumulated.appendSlice(allocator, THINK_CLOSE_TAG);
    callback(ctx, root.StreamChunk.textDelta(THINK_CLOSE_TAG));
}

fn appendDeltaContent(
    allocator: std.mem.Allocator,
    accumulated: *std.ArrayListUnmanaged(u8),
    in_reasoning: *bool,
    callback: root.StreamCallback,
    ctx: *anyopaque,
    content: DeltaContent,
) !void {
    switch (content) {
        .text => |text| {
            try closeReasoningBlock(allocator, accumulated, in_reasoning, callback, ctx);
            try accumulated.appendSlice(allocator, text);
            callback(ctx, root.StreamChunk.textDelta(text));
        },
        .reasoning => |reasoning| {
            if (!in_reasoning.*) {
                in_reasoning.* = true;
                try accumulated.appendSlice(allocator, THINK_OPEN_TAG);
                callback(ctx, root.StreamChunk.textDelta(THINK_OPEN_TAG));
            }
            try accumulated.appendSlice(allocator, reasoning);
            callback(ctx, root.StreamChunk.textDelta(reasoning));
        },
    }
}

/// Parse a single SSE line in OpenAI streaming format.
///
/// Handles:
/// - `data: [DONE]` → `.done`
/// - `data: {JSON}` → extracts `choices[0].delta.content` → `.delta`
/// - Empty lines, comments (`:`) → `.skip`
pub fn parseSseLine(allocator: std.mem.Allocator, line: []const u8) !SseLineResult {
    const trimmed = std_compat.mem.trimRight(u8, line, "\r");

    if (trimmed.len == 0) return .skip;
    if (trimmed[0] == ':') return .skip;

    // SSE uses "data:" with an optional single leading space before the value.
    const prefix = "data:";
    if (!std.mem.startsWith(u8, trimmed, prefix)) return .skip;

    const data = if (trimmed.len > prefix.len and trimmed[prefix.len] == ' ')
        trimmed[prefix.len + 1 ..]
    else
        trimmed[prefix.len..];

    if (data.len == 0) return .skip;

    if (std.mem.eql(u8, data, "[DONE]")) return .done;

    const content = try extractDeltaContent(allocator, data) orelse {
        // No content delta — check for usage data (sent in the final chunk).
        if (extractStreamUsage(data)) |u| return .{ .usage = u };
        return .skip;
    };
    return .{ .delta = content };
}

/// Extract `usage` object from an OpenAI-compatible streaming chunk.
/// The final chunk typically has `choices:[]` and a top-level `usage` object.
/// OpenAI usage chunks may contain nested objects (prompt_tokens_details,
/// completion_tokens_details) so we use a generous 32 KB stack buffer.
fn extractStreamUsage(json_str: []const u8) ?root.TokenUsage {
    // 32 KB is sufficient for OpenAI's nested usage objects.
    var buf: [32 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const alloc = fba.allocator();

    const parsed = std.json.parseFromSlice(std.json.Value, alloc, json_str, .{}) catch
        return null;
    defer parsed.deinit();

    if (parsed.value != .object) return null;
    const obj = parsed.value.object;
    const usage_val = obj.get("usage") orelse return null;
    if (usage_val != .object) return null;

    var usage = root.TokenUsage{};
    // Handle prompt_tokens (OpenAI) or input_tokens (Anthropic/some compatible)
    const prompt_val = usage_val.object.get("prompt_tokens") orelse
        usage_val.object.get("input_tokens");
    if (prompt_val) |v| {
        switch (v) {
            .integer => |n| usage.prompt_tokens = @intCast(@max(0, n)),
            .float => |f| usage.prompt_tokens = @intFromFloat(@max(0.0, f)),
            else => {},
        }
    }

    const completion_val = usage_val.object.get("completion_tokens") orelse
        usage_val.object.get("output_tokens");
    if (completion_val) |v| {
        switch (v) {
            .integer => |n| usage.completion_tokens = @intCast(@max(0, n)),
            .float => |f| usage.completion_tokens = @intFromFloat(@max(0.0, f)),
            else => {},
        }
    }

    if (usage_val.object.get("total_tokens")) |v| {
        switch (v) {
            .integer => |n| usage.total_tokens = @intCast(@max(0, n)),
            .float => |f| usage.total_tokens = @intFromFloat(@max(0.0, f)),
            else => {},
        }
    } else {
        usage.total_tokens = usage.prompt_tokens +| usage.completion_tokens;
    }

    // Require at least one non-zero field to treat this as a valid usage chunk.
    // This guards against "usage":null being coerced into a zero struct.
    if (usage.prompt_tokens == 0 and usage.completion_tokens == 0 and usage.total_tokens == 0) {
        return null;
    }

    return usage;
}

/// Extract visible streaming text or reasoning from an SSE JSON payload.
/// Returns owned DeltaContent or null if no content found.
pub fn extractDeltaContent(allocator: std.mem.Allocator, json_str: []const u8) !?DeltaContent {
    if (verbose.isVerbose()) {
        // NOTE: No unit test for this log path; it depends on global verbose
        // logging state. Keep payload bytes out of logs because SSE chunks can
        // contain user prompts, tool results, or model output.
        log.debug("SSE JSON payload received: len={d}", .{json_str.len});
    }

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json_str, .{}) catch |err| {
        if (verbose.isVerbose()) log.err("Failed to parse SSE JSON payload: len={d} error={s}", .{ json_str.len, @errorName(err) });
        return error.InvalidSseJson;
    };
    defer parsed.deinit();

    const obj = parsed.value.object;
    const choices = obj.get("choices") orelse return null;
    if (choices != .array or choices.array.items.len == 0) return null;

    const first = choices.array.items[0];
    if (first != .object) return null;

    const delta = first.object.get("delta") orelse return null;
    if (delta != .object) return null;

    // Check content first, but only if not empty
    if (delta.object.get("content")) |content| {
        if (content == .string and content.string.len > 0) {
            return .{ .text = try allocator.dupe(u8, content.string) };
        }
    }

    // Fallback to various reasoning fields
    const reasoning_keys = [_][]const u8{ "reasoning", "reasoning_content", "reasoning_details" };
    for (reasoning_keys) |key| {
        if (delta.object.get(key)) |val| {
            if (val == .string and val.string.len > 0) {
                return .{ .reasoning = try allocator.dupe(u8, val.string) };
            }
            if (std.mem.eql(u8, key, "reasoning_details") and val == .array) {
                if (try root.extractReasoningTextFromDetails(allocator, val)) |text| {
                    return .{ .reasoning = text };
                }
            }
        }
    }

    return null;
}

/// Run curl in SSE streaming mode and parse output line by line.
///
/// Spawns `curl -s --no-buffer` with the strongest supported fail-fast flag:
/// `--fail-with-body` on curl >= 7.76.0, otherwise `-f`.
/// For each SSE delta, calls `callback(ctx, chunk)`.
/// Returns accumulated result after stream completes.
pub fn curlStream(
    allocator: std.mem.Allocator,
    url: []const u8,
    body: []const u8,
    auth_header: ?[]const u8,
    extra_headers: []const []const u8,
    timeout_secs: u64,
    callback: root.StreamCallback,
    ctx: *anyopaque,
) !root.StreamChatResult {
    // Check verbose mode once at function start
    const log_enabled = verbose.isVerbose();
    const debug_log = std.log.scoped(.sse);

    // Build argv on stack (max 40 args)
    var argv_buf: [40][]const u8 = undefined;
    var argc: usize = 0;

    argv_buf[argc] = "curl";
    argc += 1;
    argv_buf[argc] = "-q";
    argc += 1;
    argv_buf[argc] = "-s";
    argc += 1;
    argv_buf[argc] = "--no-buffer";
    argc += 1;
    argv_buf[argc] = curlFailFastArg(allocator);
    argc += 1;

    var timeout_buf: [32]u8 = undefined;
    if (timeout_secs > 0) {
        const timeout_str = std.fmt.bufPrint(&timeout_buf, "{d}", .{timeout_secs}) catch unreachable;
        argv_buf[argc] = "--max-time";
        argc += 1;
        argv_buf[argc] = timeout_str;
        argc += 1;
    }

    // Kill the curl process if transfer rate drops below 1 byte/second for 60 seconds.
    // This catches providers that open the SSE connection but stall mid-stream without
    // hitting the --max-time wall (e.g. glm-5 on infini-ai hanging on large contexts).
    appendCurlStallDetectionArgs(argv_buf[0..], &argc);

    argv_buf[argc] = "-X";
    argc += 1;
    argv_buf[argc] = "POST";
    argc += 1;

    var curl_config = try http_util.prepareProtectedCurlConfigFromEnvironment(allocator, url);
    defer curl_config.deinit();

    const resolve_entry = try http_util.buildSafeResolveEntryForRemoteUrl(allocator, url);
    defer if (resolve_entry) |entry| allocator.free(entry);
    http_util.appendCurlResolveArgs(argv_buf[0..], &argc, resolve_entry);

    var header_buf: [16][]const u8 = undefined;
    var header_count: usize = 0;
    header_buf[header_count] = "Content-Type: application/json";
    header_count += 1;
    if (auth_header) |auth| {
        if (header_count >= header_buf.len) return error.TooManyHeaders;
        header_buf[header_count] = auth;
        header_count += 1;
    }

    for (extra_headers) |hdr| {
        if (header_count >= header_buf.len) return error.TooManyHeaders;
        header_buf[header_count] = hdr;
        header_count += 1;
    }

    var prepared_headers = try http_util.prepareCurlHeaderArg(allocator, header_buf[0..header_count]);
    defer prepared_headers.deinit(allocator);
    if (prepared_headers.arg) |headers_arg| {
        argv_buf[argc] = "-H";
        argc += 1;
        argv_buf[argc] = headers_arg;
        argc += 1;
    }

    argv_buf[argc] = "--data-binary";
    argc += 1;
    argv_buf[argc] = "@-";
    argc += 1;
    argv_buf[argc] = "--config";
    argc += 1;
    argv_buf[argc] = curl_config.path();
    argc += 1;

    if (log_enabled) {
        debug_log.info("curl argc={d}, body_len={d}, header_file={}", .{ argc, body.len, prepared_headers.uses_temp_file });
    }

    var child = std_compat.process.Child.init(argv_buf[0..argc], allocator);
    child.stdin_behavior = .Pipe;
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Ignore;

    if (log_enabled) {
        debug_log.info("spawning curl process...", .{});
    }
    try child.spawn();
    if (log_enabled) {
        const pid: i64 = if (@import("builtin").os.tag == .windows) @intCast(@intFromPtr(child.id)) else child.id;
        debug_log.info("curl process spawned, pid={d}", .{pid});
    }

    if (child.stdin) |stdin_file| {
        stdin_file.writeAll(body) catch {
            stdin_file.close();
            child.stdin = null;
            _ = child.kill() catch {};
            _ = child.wait() catch {};
            return error.CurlWriteError;
        };
        stdin_file.close();
        child.stdin = null;
    } else {
        _ = child.kill() catch {};
        _ = child.wait() catch {};
        return error.CurlWriteError;
    }

    // Read stdout line by line, parse SSE events
    var accumulated: std.ArrayListUnmanaged(u8) = .empty;
    defer accumulated.deinit(allocator);

    var line_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer line_buf.deinit(allocator);

    const stdout_file = child.stdout.?;
    var read_buf: [4096]u8 = undefined;
    var saw_done = false;
    var total_stdout: usize = 0;
    var stream_usage: ?root.TokenUsage = null;
    var in_reasoning = false;
    var tool_assembler = ToolCallAssembler{};
    defer tool_assembler.deinit(allocator);

    outer: while (true) {
        const n = stdout_file.read(&read_buf) catch |err| {
            if (log_enabled) {
                debug_log.info("stdout read error: {}", .{err});
            }
            break;
        };
        if (n == 0) {
            if (log_enabled) {
                debug_log.info("stdout read returned 0 bytes (EOF)", .{});
            }
            break;
        }
        total_stdout += n;

        if (log_enabled) {
            debug_log.info("stdout read {d} bytes", .{n});
        }

        // Check if this is JSON (starts with '{')
        if (total_stdout == n and read_buf[0] == '{') {
            if (log_enabled) {
                debug_log.info("Detected JSON response, not SSE", .{});
            }
            // This is a JSON error, not SSE
            const json_response = try allocator.dupe(u8, read_buf[0..n]);
            defer allocator.free(json_response);

            // Try to classify the error
            const parsed = std.json.parseFromSlice(std.json.Value, allocator, json_response, .{}) catch null;
            if (parsed) |p| {
                defer p.deinit();
                if (error_classify.classifyKnownApiError(p.value.object)) |kind| {
                    _ = child.wait() catch {};
                    return error_classify.kindToError(kind);
                }
            }

            // Return a meaningful error
            _ = child.wait() catch {};
            debug_log.err("Server returned JSON error payload: len={d}", .{json_response.len});
            return error.ServerError;
        }

        for (read_buf[0..n]) |byte| {
            if (byte == '\n') {
                if (log_enabled) {
                    debug_log.info("parsing SSE line: len={d}", .{line_buf.items.len});
                }
                if (try applyOpenAiToolCallLine(allocator, &tool_assembler, line_buf.items)) {
                    line_buf.clearRetainingCapacity();
                    continue;
                }
                const result = parseSseLine(allocator, line_buf.items) catch {
                    line_buf.clearRetainingCapacity();
                    continue;
                };
                line_buf.clearRetainingCapacity();
                switch (result) {
                    .delta => |content| {
                        defer content.deinit(allocator);
                        try appendDeltaContent(allocator, &accumulated, &in_reasoning, callback, ctx, content);
                    },
                    .usage => |u| stream_usage = u,
                    .done => {
                        if (log_enabled) {
                            debug_log.info("SSE stream done", .{});
                        }
                        saw_done = true;
                        break :outer;
                    },
                    .skip => {},
                }
            } else {
                try line_buf.append(allocator, byte);
            }
        }
    }

    if (log_enabled) {
        debug_log.info("stdout stream ended, saw_done={}, accumulated_len={d}, total_stdout={d}", .{ saw_done, accumulated.items.len, total_stdout });
    }

    // Parse a trailing line when the stream ends without a final '\n'.
    if (!saw_done and line_buf.items.len > 0) {
        _ = applyOpenAiToolCallLine(allocator, &tool_assembler, line_buf.items) catch false;
        const trailing = parseSseLine(allocator, line_buf.items) catch null;
        line_buf.clearRetainingCapacity();
        if (trailing) |result| {
            switch (result) {
                .delta => |content| {
                    defer content.deinit(allocator);
                    try appendDeltaContent(allocator, &accumulated, &in_reasoning, callback, ctx, content);
                },
                .usage => |u| stream_usage = u,
                .done => {},
                .skip => {},
            }
        }
    }

    // Drain remaining stdout to prevent deadlock on wait()
    while (true) {
        const n = stdout_file.read(&read_buf) catch break;
        if (n == 0) break;
        if (log_enabled) {
            debug_log.info("drained {d} more stdout bytes", .{n});
        }
    }

    if (log_enabled) {
        debug_log.info("waiting for curl process to exit...", .{});
    }
    const term = child.wait() catch |err| {
        log.err("curlStream child.wait failed: {}", .{err});
        if (root.shouldRecoverPartialStream(accumulated.items.len, saw_done)) {
            log.warn("curlStream proceeding despite wait failure after partial stream output", .{});
            try closeReasoningBlock(allocator, &accumulated, &in_reasoning, callback, ctx);
            callback(ctx, root.StreamChunk.finalChunk());
            return finalizeStreamResult(allocator, accumulated.items, stream_usage, try tool_assembler.finishComplete(allocator), &.{});
        }
        return error.CurlWaitError;
    };
    if (log_enabled) {
        debug_log.info("curl process terminated: {}", .{term});
    }
    switch (term) {
        .exited => |code| if (code != 0) {
            if (root.shouldRecoverPartialStream(accumulated.items.len, saw_done)) {
                log.warn("curlStream exit code {d} after partial stream output; returning accumulated output", .{code});
                try closeReasoningBlock(allocator, &accumulated, &in_reasoning, callback, ctx);
                callback(ctx, root.StreamChunk.finalChunk());
                return finalizeStreamResult(allocator, accumulated.items, stream_usage, try tool_assembler.finishComplete(allocator), &.{});
            }
            return error.CurlFailed;
        },
        else => {
            if (root.shouldRecoverPartialStream(accumulated.items.len, saw_done)) {
                log.warn("curlStream abnormal termination after partial stream output; returning accumulated output", .{});
                try closeReasoningBlock(allocator, &accumulated, &in_reasoning, callback, ctx);
                callback(ctx, root.StreamChunk.finalChunk());
                return finalizeStreamResult(allocator, accumulated.items, stream_usage, try tool_assembler.finishComplete(allocator), &.{});
            }
            return error.CurlFailed;
        },
    }

    // Signal stream completion only after curl exits successfully.
    try closeReasoningBlock(allocator, &accumulated, &in_reasoning, callback, ctx);
    callback(ctx, root.StreamChunk.finalChunk());
    return finalizeStreamResult(allocator, accumulated.items, stream_usage, try tool_assembler.finishComplete(allocator), &.{});
}

// ════════════════════════════════════════════════════════════════════════════
// Anthropic SSE Parsing
// ════════════════════════════════════════════════════════════════════════════

/// Result of parsing a single Anthropic SSE line.
pub const AnthropicSseResult = union(enum) {
    /// Remember this event type (caller tracks state).
    event: []const u8,
    /// Text delta content (owned, caller frees).
    delta: []const u8,
    /// Output token count from message_delta usage.
    usage: u32,
    /// Stream is complete (message_stop).
    done: void,
    /// Line should be skipped (empty, comment, or uninteresting event).
    skip: void,
};

/// Parse a single SSE line in Anthropic streaming format.
///
/// Anthropic SSE is stateful: `event:` lines set the context for subsequent `data:` lines.
/// The caller must track `current_event` across calls.
///
/// - `event: X` → `.event` (caller remembers X)
/// - `data: {JSON}` + current_event=="content_block_delta" → extracts `delta.text` → `.delta`
/// - `data: {JSON}` + current_event=="message_delta" → extracts `usage.output_tokens` → `.usage`
/// - `data: {JSON}` + current_event=="message_stop" → `.done`
/// - Everything else → `.skip`
pub fn parseAnthropicSseLine(allocator: std.mem.Allocator, line: []const u8, current_event: []const u8) !AnthropicSseResult {
    const trimmed = std_compat.mem.trimRight(u8, line, "\r");

    if (trimmed.len == 0) return .skip;
    if (trimmed[0] == ':') return .skip;

    // Handle "event: TYPE" lines
    const event_prefix = "event: ";
    if (std.mem.startsWith(u8, trimmed, event_prefix)) {
        return .{ .event = trimmed[event_prefix.len..] };
    }

    // Handle "data: {JSON}" lines
    const data_prefix = "data: ";
    if (!std.mem.startsWith(u8, trimmed, data_prefix)) return .skip;

    const data = trimmed[data_prefix.len..];

    if (std.mem.eql(u8, current_event, "message_stop")) return .done;

    if (std.mem.eql(u8, current_event, "content_block_delta")) {
        const text = try extractAnthropicDelta(allocator, data) orelse return .skip;
        return .{ .delta = text };
    }

    if (std.mem.eql(u8, current_event, "message_delta")) {
        const tokens = try extractAnthropicUsage(data) orelse return .skip;
        return .{ .usage = tokens };
    }

    return .skip;
}

/// Extract `delta.text` from an Anthropic content_block_delta JSON payload.
/// Returns owned slice or null if not a text_delta.
pub fn extractAnthropicDelta(allocator: std.mem.Allocator, json_str: []const u8) !?[]const u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json_str, .{}) catch
        return error.InvalidSseJson;
    defer parsed.deinit();

    const obj = parsed.value.object;
    const delta = obj.get("delta") orelse return null;
    if (delta != .object) return null;

    const dtype = delta.object.get("type") orelse return null;
    if (dtype != .string or !std.mem.eql(u8, dtype.string, "text_delta")) return null;

    const text = delta.object.get("text") orelse return null;
    if (text != .string) return null;
    if (text.string.len == 0) return null;

    return try allocator.dupe(u8, text.string);
}

/// Extract `usage.output_tokens` from an Anthropic message_delta JSON payload.
/// Returns token count or null if not present.
pub fn extractAnthropicUsage(json_str: []const u8) !?u32 {
    // Use a stack buffer for parsing to avoid needing an allocator
    var buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const allocator = fba.allocator();

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json_str, .{}) catch
        return error.InvalidSseJson;
    defer parsed.deinit();

    const obj = parsed.value.object;
    const usage = obj.get("usage") orelse return null;
    if (usage != .object) return null;

    const output_tokens = usage.object.get("output_tokens") orelse return null;
    if (output_tokens != .integer) return null;

    return @intCast(output_tokens.integer);
}

const AnthropicThinkingState = struct {
    thinking: std.ArrayListUnmanaged(u8) = .empty,
    signature: std.ArrayListUnmanaged(u8) = .empty,
    blocks: std.ArrayListUnmanaged(root.ReasoningBlock) = .empty,

    fn deinit(self: *AnthropicThinkingState, allocator: std.mem.Allocator) void {
        self.thinking.deinit(allocator);
        self.signature.deinit(allocator);
        for (self.blocks.items) |b| {
            allocator.free(b.thinking);
            allocator.free(b.signature);
        }
        self.blocks.deinit(allocator);
    }

    fn clearCurrent(self: *AnthropicThinkingState) void {
        self.thinking.clearRetainingCapacity();
        self.signature.clearRetainingCapacity();
    }

    fn finalizeCurrent(self: *AnthropicThinkingState, allocator: std.mem.Allocator) !void {
        if (self.thinking.items.len == 0 and self.signature.items.len == 0) return;
        const thinking_copy = try allocator.dupe(u8, self.thinking.items);
        errdefer allocator.free(thinking_copy);
        const signature_copy = try allocator.dupe(u8, self.signature.items);
        errdefer allocator.free(signature_copy);
        try self.blocks.append(allocator, .{ .thinking = thinking_copy, .signature = signature_copy });
        self.clearCurrent();
    }

    fn handleLine(self: *AnthropicThinkingState, allocator: std.mem.Allocator, current_event: []const u8, line: []const u8) !void {
        if (!std.mem.eql(u8, current_event, "content_block_start") and
            !std.mem.eql(u8, current_event, "content_block_delta") and
            !std.mem.eql(u8, current_event, "content_block_stop")) return;
        const trimmed = std_compat.mem.trimRight(u8, line, "\r");
        if (!std.mem.startsWith(u8, trimmed, "data:")) return;
        const data = if (trimmed.len > 5 and trimmed[5] == ' ') trimmed[6..] else trimmed[5..];
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, data, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const obj = parsed.value.object;
        if (std.mem.eql(u8, current_event, "content_block_start")) {
            const cb = obj.get("content_block") orelse return;
            if (cb != .object) return;
            const t = cb.object.get("type") orelse return;
            if (t == .string and std.mem.eql(u8, t.string, "thinking")) self.clearCurrent();
            return;
        }
        if (std.mem.eql(u8, current_event, "content_block_stop")) {
            try self.finalizeCurrent(allocator);
            return;
        }
        const delta = obj.get("delta") orelse return;
        if (delta != .object) return;
        const dtype = delta.object.get("type") orelse return;
        if (dtype != .string) return;
        if (std.mem.eql(u8, dtype.string, "thinking_delta")) {
            const text = delta.object.get("thinking") orelse return;
            if (text == .string) try self.thinking.appendSlice(allocator, text.string);
        } else if (std.mem.eql(u8, dtype.string, "signature_delta")) {
            const sig = delta.object.get("signature") orelse return;
            if (sig == .string) try self.signature.appendSlice(allocator, sig.string);
        }
    }
};

/// Run curl in SSE streaming mode for Anthropic and parse output line by line.
///
/// Similar to `curlStream()` but uses stateful Anthropic SSE parsing.
/// `headers` is a slice of pre-formatted header strings (e.g. "x-api-key: sk-...").
pub fn curlStreamAnthropic(
    allocator: std.mem.Allocator,
    url: []const u8,
    body: []const u8,
    headers: []const []const u8,
    callback: root.StreamCallback,
    ctx: *anyopaque,
) !root.StreamChatResult {
    // Build argv on stack (max 40 args)
    var argv_buf: [40][]const u8 = undefined;
    var argc: usize = 0;

    argv_buf[argc] = "curl";
    argc += 1;
    argv_buf[argc] = "-q";
    argc += 1;
    argv_buf[argc] = "-s";
    argc += 1;
    argv_buf[argc] = "--no-buffer";
    argc += 1;
    argv_buf[argc] = curlFailFastArg(allocator);
    argc += 1;
    argv_buf[argc] = "-X";
    argc += 1;
    argv_buf[argc] = "POST";
    argc += 1;

    var curl_config = try http_util.prepareProtectedCurlConfigFromEnvironment(allocator, url);
    defer curl_config.deinit();

    const resolve_entry = try http_util.buildSafeResolveEntryForRemoteUrl(allocator, url);
    defer if (resolve_entry) |entry| allocator.free(entry);
    http_util.appendCurlResolveArgs(argv_buf[0..], &argc, resolve_entry);

    var header_buf: [16][]const u8 = undefined;
    var header_count: usize = 0;
    header_buf[header_count] = "Content-Type: application/json";
    header_count += 1;
    for (headers) |hdr| {
        if (header_count >= header_buf.len) return error.TooManyHeaders;
        header_buf[header_count] = hdr;
        header_count += 1;
    }

    var prepared_headers = try http_util.prepareCurlHeaderArg(allocator, header_buf[0..header_count]);
    defer prepared_headers.deinit(allocator);
    if (prepared_headers.arg) |headers_arg| {
        argv_buf[argc] = "-H";
        argc += 1;
        argv_buf[argc] = headers_arg;
        argc += 1;
    }

    argv_buf[argc] = "--data-binary";
    argc += 1;
    argv_buf[argc] = "@-";
    argc += 1;
    argv_buf[argc] = "--config";
    argc += 1;
    argv_buf[argc] = curl_config.path();
    argc += 1;

    var child = std_compat.process.Child.init(argv_buf[0..argc], allocator);
    child.stdin_behavior = .Pipe;
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Ignore;

    try child.spawn();

    if (child.stdin) |stdin_file| {
        stdin_file.writeAll(body) catch {
            stdin_file.close();
            child.stdin = null;
            _ = child.kill() catch {};
            _ = child.wait() catch {};
            return error.CurlWriteError;
        };
        stdin_file.close();
        child.stdin = null;
    } else {
        _ = child.kill() catch {};
        _ = child.wait() catch {};
        return error.CurlWriteError;
    }

    // Read stdout line by line, parse Anthropic SSE events
    var accumulated: std.ArrayListUnmanaged(u8) = .empty;
    defer accumulated.deinit(allocator);

    var line_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer line_buf.deinit(allocator);

    var current_event: []const u8 = "";
    var anthropic_usage: root.TokenUsage = .{};
    var saw_done = false;
    var tool_assembler = ToolCallAssembler{};
    defer tool_assembler.deinit(allocator);
    var thinking_state = AnthropicThinkingState{};
    defer thinking_state.deinit(allocator);

    const file = child.stdout.?;
    var read_buf: [4096]u8 = undefined;

    outer: while (true) {
        const n = file.read(&read_buf) catch break;
        if (n == 0) break;

        for (read_buf[0..n]) |byte| {
            if (byte == '\n') {
                try thinking_state.handleLine(allocator, current_event, line_buf.items);
                if (try applyAnthropicToolCallLine(allocator, &tool_assembler, current_event, line_buf.items)) {
                    line_buf.clearRetainingCapacity();
                    continue;
                }
                const result = parseAnthropicSseLine(allocator, line_buf.items, current_event) catch {
                    line_buf.clearRetainingCapacity();
                    continue;
                };
                switch (result) {
                    .event => |ev| {
                        // Dupe event name — it points into line_buf which we're about to clear
                        if (current_event.len > 0) allocator.free(@constCast(current_event));
                        current_event = allocator.dupe(u8, ev) catch "";
                    },
                    .delta => |text| {
                        defer allocator.free(text);
                        try accumulated.appendSlice(allocator, text);
                        callback(ctx, root.StreamChunk.textDelta(text));
                    },
                    .usage => |tokens| anthropic_usage.completion_tokens = tokens,
                    .done => {
                        saw_done = true;
                        line_buf.clearRetainingCapacity();
                        break :outer;
                    },
                    .skip => {},
                }
                line_buf.clearRetainingCapacity();
            } else {
                try line_buf.append(allocator, byte);
            }
        }
    }

    // Free owned event string
    if (current_event.len > 0) allocator.free(@constCast(current_event));

    // Drain remaining stdout to prevent deadlock on wait()
    while (true) {
        const n = file.read(&read_buf) catch break;
        if (n == 0) break;
    }

    const term = child.wait() catch |err| {
        log.err("curlStreamAnthropic child.wait failed: {}", .{err});
        if (root.shouldRecoverPartialStream(accumulated.items.len, saw_done)) {
            log.warn("curlStreamAnthropic proceeding despite wait failure after partial stream output", .{});
            callback(ctx, root.StreamChunk.finalChunk());
            return finalizeStreamResult(allocator, accumulated.items, anthropic_usage, try tool_assembler.finishComplete(allocator), try thinking_state.blocks.toOwnedSlice(allocator));
        }
        return error.CurlWaitError;
    };
    switch (term) {
        .exited => |code| if (code != 0) {
            if (root.shouldRecoverPartialStream(accumulated.items.len, saw_done)) {
                log.warn("curlStreamAnthropic exit code {d} after partial stream output; returning accumulated output", .{code});
                callback(ctx, root.StreamChunk.finalChunk());
                return finalizeStreamResult(allocator, accumulated.items, anthropic_usage, try tool_assembler.finishComplete(allocator), try thinking_state.blocks.toOwnedSlice(allocator));
            }
            return error.CurlFailed;
        },
        else => {
            if (root.shouldRecoverPartialStream(accumulated.items.len, saw_done)) {
                log.warn("curlStreamAnthropic abnormal termination after partial stream output; returning accumulated output", .{});
                callback(ctx, root.StreamChunk.finalChunk());
                return finalizeStreamResult(allocator, accumulated.items, anthropic_usage, try tool_assembler.finishComplete(allocator), try thinking_state.blocks.toOwnedSlice(allocator));
            }
            return error.CurlFailed;
        },
    }

    try validateAnthropicStreamOutcome(accumulated.items.len, saw_done);
    callback(ctx, root.StreamChunk.finalChunk());
    return finalizeStreamResult(allocator, accumulated.items, anthropic_usage, try tool_assembler.finishComplete(allocator), try thinking_state.blocks.toOwnedSlice(allocator));
}

fn validateAnthropicStreamOutcome(accumulated_len: usize, saw_done: bool) !void {
    if (!root.shouldRecoverPartialStream(accumulated_len, saw_done)) {
        return error.CurlFailed;
    }
}

// ════════════════════════════════════════════════════════════════════════════
// Tests
// ════════════════════════════════════════════════════════════════════════════

test "parseSseLine valid delta" {
    const allocator = std.testing.allocator;
    const result = try parseSseLine(allocator, "data: {\"choices\":[{\"delta\":{\"content\":\"Hello\"}}]}");
    switch (result) {
        .delta => |d| {
            defer d.deinit(allocator);
            try std.testing.expectEqualStrings("Hello", d.text);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "parseSseLine valid delta without optional space" {
    const allocator = std.testing.allocator;
    const result = try parseSseLine(allocator, "data:{\"choices\":[{\"delta\":{\"content\":\"Hello\"}}]}");
    switch (result) {
        .delta => |d| {
            defer d.deinit(allocator);
            try std.testing.expectEqualStrings("Hello", d.text);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "appendCurlStallDetectionArgs appends curl speed flags in order" {
    // Regression: stalled SSE streams must trip curl's speed-limit instead of
    // hanging until --max-time expires with an idle-but-open connection.
    var argv_buf: [8][]const u8 = undefined;
    var argc: usize = 0;
    appendCurlStallDetectionArgs(argv_buf[0..], &argc);

    try std.testing.expectEqual(@as(usize, 4), argc);
    try std.testing.expectEqualStrings("--speed-limit", argv_buf[0]);
    try std.testing.expectEqualStrings("1", argv_buf[1]);
    try std.testing.expectEqualStrings("--speed-time", argv_buf[2]);
    try std.testing.expectEqualStrings("60", argv_buf[3]);
}

test "parseSseLine DONE sentinel" {
    const result = try parseSseLine(std.testing.allocator, "data: [DONE]");
    try std.testing.expect(result == .done);
}

test "parseSseLine DONE sentinel without optional space" {
    const result = try parseSseLine(std.testing.allocator, "data:[DONE]");
    try std.testing.expect(result == .done);
}

test "curlVersionSupportsFailWithBody rejects curl older than 7.76.0" {
    try std.testing.expect(!curlVersionSupportsFailWithBody("curl 7.68.0 (x86_64-pc-linux-gnu) libcurl/7.68.0"));
}

test "curlVersionSupportsFailWithBody accepts curl 7.76.0 and newer" {
    try std.testing.expect(curlVersionSupportsFailWithBody("curl 7.76.0 (x86_64-pc-linux-gnu) libcurl/7.76.0"));
    try std.testing.expect(curlVersionSupportsFailWithBody("curl 8.17.0 (x86_64-alpine-linux-musl) libcurl/8.17.0"));
}

test "curlVersionSupportsFailWithBody tolerates suffixes in version token" {
    try std.testing.expect(curlVersionSupportsFailWithBody("curl 8.17.0-DEV (x86_64) libcurl/8.17.0"));
}

test "parseSseLine empty line" {
    const result = try parseSseLine(std.testing.allocator, "");
    try std.testing.expect(result == .skip);
}

test "parseSseLine comment" {
    const result = try parseSseLine(std.testing.allocator, ":keep-alive");
    try std.testing.expect(result == .skip);
}

test "parseSseLine empty data field" {
    const result = try parseSseLine(std.testing.allocator, "data:");
    try std.testing.expect(result == .skip);
}

test "parseSseLine delta without content" {
    const result = try parseSseLine(std.testing.allocator, "data: {\"choices\":[{\"delta\":{}}]}");
    try std.testing.expect(result == .skip);
}

test "parseSseLine empty choices" {
    const result = try parseSseLine(std.testing.allocator, "data: {\"choices\":[]}");
    try std.testing.expect(result == .skip);
}

test "parseSseLine invalid JSON" {
    try std.testing.expectError(error.InvalidSseJson, parseSseLine(std.testing.allocator, "data: not-json{{{"));
}

test "extractDeltaContent with content" {
    const allocator = std.testing.allocator;
    const d = (try extractDeltaContent(allocator, "{\"choices\":[{\"delta\":{\"content\":\"world\"}}]}")).?;
    defer d.deinit(allocator);
    try std.testing.expectEqualStrings("world", d.text);
}

test "extractDeltaContent without content" {
    const result = try extractDeltaContent(std.testing.allocator, "{\"choices\":[{\"delta\":{\"role\":\"assistant\"}}]}");
    try std.testing.expect(result == null);
}

test "extractDeltaContent empty content" {
    const result = try extractDeltaContent(std.testing.allocator, "{\"choices\":[{\"delta\":{\"content\":\"\"}}]}");
    try std.testing.expect(result == null);
}

test "extractDeltaContent falls back to reasoning_content when content empty" {
    const allocator = std.testing.allocator;
    const d = (try extractDeltaContent(allocator, "{\"choices\":[{\"delta\":{\"content\":\"\",\"reasoning_content\":\"step by step\"}}]}")).?;
    defer d.deinit(allocator);
    try std.testing.expectEqualStrings("step by step", d.reasoning);
}

// Regression: OpenRouter's documented chat stream uses delta.reasoning.
test "extractDeltaContent falls back to reasoning when content missing" {
    const allocator = std.testing.allocator;
    const d = (try extractDeltaContent(allocator, "{\"choices\":[{\"delta\":{\"reasoning\":\"step by step\"}}]}")).?;
    defer d.deinit(allocator);
    try std.testing.expectEqualStrings("step by step", d.reasoning);
}

test "extractDeltaContent falls back to reasoning_content when content missing" {
    const allocator = std.testing.allocator;
    const d = (try extractDeltaContent(allocator, "{\"choices\":[{\"delta\":{\"reasoning_content\":\"step by step\"}}]}")).?;
    defer d.deinit(allocator);
    try std.testing.expectEqualStrings("step by step", d.reasoning);
}

// Regression: OpenRouter's current normalized streaming shape uses reasoning_details.
test "extractDeltaContent falls back to reasoning_details when content missing" {
    const allocator = std.testing.allocator;
    const d = (try extractDeltaContent(
        allocator,
        "{\"choices\":[{\"delta\":{\"reasoning_details\":[{\"type\":\"reasoning.summary\",\"summary\":\"plan\"},{\"type\":\"reasoning.text\",\"text\":\"step by step\"}]}}]}",
    )).?;
    defer d.deinit(allocator);
    try std.testing.expectEqualStrings("plan\nstep by step", d.reasoning);
}

test "extractDeltaContent prefers visible content over reasoning_content" {
    const allocator = std.testing.allocator;
    const d = (try extractDeltaContent(allocator, "{\"choices\":[{\"delta\":{\"content\":\"final answer\",\"reasoning_content\":\"private\"}}]}")).?;
    defer d.deinit(allocator);
    try std.testing.expectEqualStrings("final answer", d.text);
}

test "appendDeltaContent closes reasoning before final" {
    const Collector = struct {
        buf: std.ArrayListUnmanaged(u8) = .empty,
        saw_final: bool = false,

        fn callback(ctx: *anyopaque, chunk: root.StreamChunk) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (chunk.is_final) {
                self.saw_final = true;
                return;
            }
            self.buf.appendSlice(std.testing.allocator, chunk.delta) catch unreachable;
        }
    };

    const allocator = std.testing.allocator;
    var collector = Collector{};
    defer collector.buf.deinit(allocator);
    var accumulated: std.ArrayListUnmanaged(u8) = .empty;
    defer accumulated.deinit(allocator);

    var in_reasoning = false;
    const content = DeltaContent{ .reasoning = try allocator.dupe(u8, "private") };
    defer content.deinit(allocator);

    try appendDeltaContent(allocator, &accumulated, &in_reasoning, Collector.callback, @ptrCast(&collector), content);
    try closeReasoningBlock(allocator, &accumulated, &in_reasoning, Collector.callback, @ptrCast(&collector));
    Collector.callback(@ptrCast(&collector), root.StreamChunk.finalChunk());

    try std.testing.expect(collector.saw_final);
    try std.testing.expect(!in_reasoning);
    try std.testing.expectEqualStrings("<think>private</think>", accumulated.items);
    try std.testing.expectEqualStrings("<think>private</think>", collector.buf.items);
}

test "extractDeltaContent empty reasoning_content returns null" {
    const result = try extractDeltaContent(std.testing.allocator, "{\"choices\":[{\"delta\":{\"reasoning_content\":\"\"}}]}");
    try std.testing.expect(result == null);
}

test "StreamChunk textDelta token estimate" {
    const chunk = root.StreamChunk.textDelta("12345678");
    try std.testing.expect(chunk.token_count == 2);
    try std.testing.expect(!chunk.is_final);
    try std.testing.expectEqualStrings("12345678", chunk.delta);
}

test "StreamChunk finalChunk" {
    const chunk = root.StreamChunk.finalChunk();
    try std.testing.expect(chunk.is_final);
    try std.testing.expectEqualStrings("", chunk.delta);
    try std.testing.expect(chunk.token_count == 0);
}

// ── Anthropic SSE Tests ─────────────────────────────────────────

test "parseAnthropicSseLine event line returns event" {
    const result = try parseAnthropicSseLine(std.testing.allocator, "event: content_block_delta", "");
    switch (result) {
        .event => |ev| try std.testing.expectEqualStrings("content_block_delta", ev),
        else => return error.TestUnexpectedResult,
    }
}

test "parseAnthropicSseLine data with content_block_delta returns delta" {
    const allocator = std.testing.allocator;
    const json = "data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"Hello\"}}";
    const result = try parseAnthropicSseLine(allocator, json, "content_block_delta");
    switch (result) {
        .delta => |text| {
            defer allocator.free(text);
            try std.testing.expectEqualStrings("Hello", text);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "parseAnthropicSseLine data with message_delta returns usage" {
    const json = "data: {\"type\":\"message_delta\",\"delta\":{},\"usage\":{\"output_tokens\":42}}";
    const result = try parseAnthropicSseLine(std.testing.allocator, json, "message_delta");
    switch (result) {
        .usage => |tokens| try std.testing.expect(tokens == 42),
        else => return error.TestUnexpectedResult,
    }
}

test "parseAnthropicSseLine data with message_stop returns done" {
    const result = try parseAnthropicSseLine(std.testing.allocator, "data: {\"type\":\"message_stop\"}", "message_stop");
    try std.testing.expect(result == .done);
}

test "parseAnthropicSseLine empty line returns skip" {
    const result = try parseAnthropicSseLine(std.testing.allocator, "", "");
    try std.testing.expect(result == .skip);
}

test "parseAnthropicSseLine comment returns skip" {
    const result = try parseAnthropicSseLine(std.testing.allocator, ":keep-alive", "");
    try std.testing.expect(result == .skip);
}

test "parseAnthropicSseLine data with unknown event returns skip" {
    const json = "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_123\"}}";
    const result = try parseAnthropicSseLine(std.testing.allocator, json, "message_start");
    try std.testing.expect(result == .skip);
}

test "Anthropic stream rejects response without SSE progress" {
    // Regression: #767 JSON API errors and event:error have neither text
    // deltas nor message_stop and must trigger the non-streaming fallback.
    try std.testing.expectError(error.CurlFailed, validateAnthropicStreamOutcome(0, false));
    try validateAnthropicStreamOutcome(0, true);
    try validateAnthropicStreamOutcome(1, false);
}

test "extractAnthropicDelta correct JSON returns text" {
    const allocator = std.testing.allocator;
    const json = "{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"world\"}}";
    const result = (try extractAnthropicDelta(allocator, json)).?;
    defer allocator.free(result);
    try std.testing.expectEqualStrings("world", result);
}

test "extractAnthropicDelta without text returns null" {
    const json = "{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{}\"}}";
    const result = try extractAnthropicDelta(std.testing.allocator, json);
    try std.testing.expect(result == null);
}

test "extractAnthropicUsage correct JSON returns token count" {
    const json = "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":57}}";
    const result = (try extractAnthropicUsage(json)).?;
    try std.testing.expect(result == 57);
}

// ── Stream Usage Extraction Tests ───────────────────────────────

test "extractStreamUsage returns full usage from final chunk" {
    const json = "{\"id\":\"chatcmpl-abc\",\"choices\":[],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":263,\"total_tokens\":363}}";
    const usage = extractStreamUsage(json).?;
    try std.testing.expectEqual(@as(u32, 100), usage.prompt_tokens);
    try std.testing.expectEqual(@as(u32, 263), usage.completion_tokens);
    try std.testing.expectEqual(@as(u32, 363), usage.total_tokens);
}

test "extractStreamUsage returns null for chunk without usage" {
    const json = "{\"id\":\"chatcmpl-abc\",\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}";
    try std.testing.expect(extractStreamUsage(json) == null);
}

test "extractStreamUsage returns null for invalid JSON" {
    try std.testing.expect(extractStreamUsage("not-json{{{") == null);
}

test "finalizeStreamResult separates think blocks into reasoning content" {
    const result = try finalizeStreamResult(
        std.testing.allocator,
        "<think>private trace</think>Visible answer",
        .{ .completion_tokens = 4, .total_tokens = 4 },
        &.{},
        &.{},
    );
    defer {
        if (result.content) |content| std.testing.allocator.free(content);
        if (result.reasoning_content) |reasoning| std.testing.allocator.free(reasoning);
    }

    try std.testing.expectEqualStrings("Visible answer", result.content.?);
    try std.testing.expectEqualStrings("private trace", result.reasoning_content.?);
}

test "parseSseLine extracts usage from final chunk" {
    const allocator = std.testing.allocator;
    const line = "data: {\"id\":\"chatcmpl-abc\",\"choices\":[],\"usage\":{\"prompt_tokens\":50,\"completion_tokens\":20,\"total_tokens\":70}}";
    const result = try parseSseLine(allocator, line);
    switch (result) {
        .usage => |u| {
            try std.testing.expectEqual(@as(u32, 50), u.prompt_tokens);
            try std.testing.expectEqual(@as(u32, 20), u.completion_tokens);
            try std.testing.expectEqual(@as(u32, 70), u.total_tokens);
        },
        else => return error.TestUnexpectedResult,
    }
}

// Regression: OpenAI usage chunks contain nested objects (prompt_tokens_details,
// completion_tokens_details) that exceeded the old 4096-byte FixedBufferAllocator,
// silently returning null from extractStreamUsage and causing prompt_tokens=0.
test "parseSseLine extracts usage from OpenAI nested usage chunk" {
    const allocator = std.testing.allocator;
    const line = "data: {\"id\":\"chatcmpl-De08d\",\"object\":\"chat.completion.chunk\"," ++
        "\"created\":1778426023,\"model\":\"gpt-4o-2024-08-06\"," ++
        "\"service_tier\":\"default\",\"system_fingerprint\":\"fp_5acb5510d6\"," ++
        "\"choices\":[],\"usage\":{\"prompt_tokens\":9,\"completion_tokens\":9,\"total_tokens\":18," ++
        "\"prompt_tokens_details\":{\"cached_tokens\":0,\"audio_tokens\":0}," ++
        "\"completion_tokens_details\":{\"reasoning_tokens\":0,\"audio_tokens\":0," ++
        "\"accepted_prediction_tokens\":0,\"rejected_prediction_tokens\":0}}}";
    const result = try parseSseLine(allocator, line);
    switch (result) {
        .usage => |u| {
            try std.testing.expectEqual(@as(u32, 9), u.prompt_tokens);
            try std.testing.expectEqual(@as(u32, 9), u.completion_tokens);
            try std.testing.expectEqual(@as(u32, 18), u.total_tokens);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "extractStreamUsage returns null for null usage field" {
    // Intermediate OpenAI chunks have "usage":null — must not produce a zero struct.
    const json =
        \\{"id":"chatcmpl-abc","choices":[{"delta":{"content":"Hi"}}],"usage":null}
    ;
    try std.testing.expect(extractStreamUsage(json) == null);
}

test "sse: assembles streamed openai tool call deltas" {
    const allocator = std.testing.allocator;
    var assembler = ToolCallAssembler{};
    defer assembler.deinit(allocator);

    const lines = [_][]const u8{
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_a\",\"type\":\"function\",\"function\":{\"name\":\"file_read\",\"arguments\":\"{\\\"pa\"}}]}}]}",
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"th\\\":\\\"README.md\\\"}\"}}]}}]}",
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"call_b\",\"type\":\"function\",\"function\":{\"name\":\"file_read\",\"arguments\":\"{\\\"path\\\":\\\"src/main.zig\\\"}\"}}]}}]}",
        "data: [DONE]",
    };
    for (lines) |line| {
        _ = try applyOpenAiToolCallLine(allocator, &assembler, line);
    }
    const calls = try assembler.finish(allocator);
    defer {
        for (calls) |tc| {
            allocator.free(tc.id);
            allocator.free(tc.name);
            allocator.free(tc.arguments);
        }
        allocator.free(calls);
    }
    try std.testing.expectEqual(@as(usize, 2), calls.len);
    try std.testing.expectEqualStrings("call_a", calls[0].id);
    try std.testing.expectEqualStrings("file_read", calls[0].name);
    try std.testing.expectEqualStrings("{\"path\":\"README.md\"}", calls[0].arguments);
    try std.testing.expectEqualStrings("call_b", calls[1].id);
    try std.testing.expectEqualStrings("{\"path\":\"src/main.zig\"}", calls[1].arguments);
}

test "sse: recovery excludes unfinished tool calls" {
    const allocator = std.testing.allocator;
    var assembler = ToolCallAssembler{};
    defer assembler.deinit(allocator);

    _ = try applyOpenAiToolCallLine(
        allocator,
        &assembler,
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_x\",\"function\":{\"name\":\"screenshot\",\"arguments\":\"{\\\"pa\"}}]}}]}",
    );
    // No finish_reason yet: recovery must not surface the unfinished call.
    const incomplete = try assembler.finishComplete(allocator);
    defer allocator.free(incomplete);
    try std.testing.expectEqual(@as(usize, 0), incomplete.len);

    // Once finish_reason arrives the call is complete.
    _ = try applyOpenAiToolCallLine(
        allocator,
        &assembler,
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"th\\\":\\\"a.png\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}",
    );
    const complete = try assembler.finishComplete(allocator);
    defer {
        for (complete) |tc| {
            allocator.free(tc.id);
            allocator.free(tc.name);
            allocator.free(tc.arguments);
        }
        allocator.free(complete);
    }
    try std.testing.expectEqual(@as(usize, 1), complete.len);
    try std.testing.expectEqualStrings("{\"path\":\"a.png\"}", complete[0].arguments);
}

test "sse: finish_reason chunk completes calls without deltas" {
    const allocator = std.testing.allocator;
    var assembler = ToolCallAssembler{};
    defer assembler.deinit(allocator);

    _ = try applyOpenAiToolCallLine(
        allocator,
        &assembler,
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_y\",\"function\":{\"name\":\"file_read\",\"arguments\":\"{\\\"path\\\":\\\"b.txt\\\"}\"}}]}}]}",
    );
    // Final chunk carries only the finish reason: completion must still be recorded.
    _ = try applyOpenAiToolCallLine(
        allocator,
        &assembler,
        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}",
    );
    const calls = try assembler.finishComplete(allocator);
    defer {
        for (calls) |tc| {
            allocator.free(tc.id);
            allocator.free(tc.name);
            allocator.free(tc.arguments);
        }
        allocator.free(calls);
    }
    try std.testing.expectEqual(@as(usize, 1), calls.len);
    try std.testing.expectEqualStrings("{\"path\":\"b.txt\"}", calls[0].arguments);
}

test "sse: length finish reason leaves calls incomplete" {
    const allocator = std.testing.allocator;
    var assembler = ToolCallAssembler{};
    defer assembler.deinit(allocator);

    _ = try applyOpenAiToolCallLine(
        allocator,
        &assembler,
        "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_z\",\"function\":{\"name\":\"file_read\",\"arguments\":\"{\\\"pa\"}}]}}]}",
    );
    _ = try applyOpenAiToolCallLine(
        allocator,
        &assembler,
        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"length\"}]}",
    );
    const calls = try assembler.finishComplete(allocator);
    defer allocator.free(calls);
    try std.testing.expectEqual(@as(usize, 0), calls.len);
}

test "sse: assembles anthropic input_json_delta" {
    const allocator = std.testing.allocator;
    var assembler = ToolCallAssembler{};
    defer assembler.deinit(allocator);

    _ = try applyAnthropicToolCallLine(
        allocator,
        &assembler,
        "content_block_start",
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"file_read\",\"input\":{}}}",
    );
    _ = try applyAnthropicToolCallLine(
        allocator,
        &assembler,
        "content_block_delta",
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"path\\\":\\\"file\"}}",
    );
    _ = try applyAnthropicToolCallLine(
        allocator,
        &assembler,
        "content_block_delta",
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"_read\\\"}\"}}",
    );
    const calls = try assembler.finish(allocator);
    defer {
        for (calls) |tc| {
            allocator.free(tc.id);
            allocator.free(tc.name);
            allocator.free(tc.arguments);
        }
        allocator.free(calls);
    }
    try std.testing.expectEqual(@as(usize, 1), calls.len);
    try std.testing.expectEqualStrings("toolu_1", calls[0].id);
    try std.testing.expectEqualStrings("file_read", calls[0].name);
    try std.testing.expectEqualStrings("{\"path\":\"file_read\"}", calls[0].arguments);
}

test "sse: assembles anthropic thinking signature_delta blocks" {
    const allocator = std.testing.allocator;
    var state = AnthropicThinkingState{};
    defer state.deinit(allocator);

    try state.handleLine(allocator, "content_block_start", "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\"}}");
    try state.handleLine(allocator, "content_block_delta", "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"plan \"}}");
    try state.handleLine(allocator, "content_block_delta", "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"step\"}}");
    try state.handleLine(allocator, "content_block_delta", "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"sig_abc\"}}");
    try state.handleLine(allocator, "content_block_stop", "data: {\"type\":\"content_block_stop\",\"index\":0}");

    try std.testing.expectEqual(@as(usize, 1), state.blocks.items.len);
    try std.testing.expectEqualStrings("plan step", state.blocks.items[0].thinking);
    try std.testing.expectEqualStrings("sig_abc", state.blocks.items[0].signature);
}
