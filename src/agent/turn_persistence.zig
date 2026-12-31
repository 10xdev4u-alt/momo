const std = @import("std");
const std_compat = @import("compat");
const commands = @import("commands.zig");
const memory_mod = @import("../memory/root.zig");
const Agent = @import("root.zig").Agent;
const providers = @import("../providers/root.zig");
const team_mod = @import("../team.zig");
const team_enabled = @import("../config_types.zig").TEAM_ENABLED;

pub const TurnPersistenceState = struct {
    history: []const Agent.OwnedMessage,
    total_tokens: u64,
};

fn persistedAssistantReply(history: []const Agent.OwnedMessage, response: []const u8) []const u8 {
    if (history.len == 0) return response;
    const last = history[history.len - 1];
    if (last.role != .assistant) return response;
    return last.content;
}

pub fn persistTurn(
    store: memory_mod.SessionStore,
    state: TurnPersistenceState,
    session_key: []const u8,
    content: []const u8,
    response: []const u8,
) void {
    const turn_input = commands.planTurnInput(content);

    if (turn_input.clear_session) {
        store.clearMessages(session_key) catch {};
        store.clearAutoSaved(session_key) catch {};
    }

    if (commands.persistedRuntimeCommand(content)) |runtime_command| {
        store.saveMessage(session_key, memory_mod.RUNTIME_COMMAND_ROLE, runtime_command) catch {};
    }

    if (turn_input.llm_user_message) |persisted_user| {
        // Persist canonical conversation history.
        // Local-only slash commands are skipped, but any input that
        // reached the LLM must persist with the exact same routing
        // decision used by Agent.turn().
        // When the turn ends with an assistant history message, prefer
        // that canonical text over the rendered reply so restored
        // sessions do not replay /usage footers or reasoning blocks.
        // Some degraded turns return a fallback response without
        // appending a final assistant history entry; in that case we
        // must persist the actual response instead of stale tool-step
        // assistant text from earlier in the turn.
        const persisted_assistant = persistedAssistantReply(state.history, response);
        store.saveMessage(session_key, "user", persisted_user) catch {};
        store.saveMessage(session_key, "assistant", persisted_assistant) catch {};
        store.saveUsage(session_key, state.total_tokens) catch {};
    }
}

test "persistTurn stores user and assistant messages in session history" {
    const allocator = std.testing.allocator;
    var mem = try memory_mod.SqliteMemory.init(allocator, ":memory:");
    defer mem.deinit();

    const store = mem.sessionStore();
    var history: std.ArrayListUnmanaged(Agent.OwnedMessage) = .empty;
    defer {
        for (history.items) |msg| msg.deinit(allocator);
        history.deinit(allocator);
    }

    try history.append(allocator, .{
        .role = .assistant,
        .content = try allocator.dupe(u8, "pong"),
    });

    persistTurn(store, .{ .history = history.items, .total_tokens = 42 }, "test-cli-session", "ping", "pong");

    const sessions = try store.listSessions(allocator, 10, 0);
    defer memory_mod.freeSessionInfos(allocator, sessions);
    try std.testing.expectEqual(@as(usize, 1), sessions.len);
    try std.testing.expectEqualStrings("test-cli-session", sessions[0].session_id);
    try std.testing.expectEqual(@as(u64, 2), sessions[0].message_count);

    const detailed = try store.loadMessagesDetailed(allocator, "test-cli-session", 10, 0);
    defer memory_mod.freeDetailedMessages(allocator, detailed);
    try std.testing.expectEqual(@as(usize, 2), detailed.len);
    try std.testing.expectEqualStrings("user", detailed[0].role);
    try std.testing.expectEqualStrings("ping", detailed[0].content);
    try std.testing.expectEqualStrings("assistant", detailed[1].role);
    try std.testing.expectEqualStrings("pong", detailed[1].content);
    try std.testing.expectEqual(@as(?u64, 42), try store.loadUsage("test-cli-session"));
}

test "persistTurn clears prior session history on reset" {
    const allocator = std.testing.allocator;
    var mem = try memory_mod.SqliteMemory.init(allocator, ":memory:");
    defer mem.deinit();

    const store = mem.sessionStore();
    try store.saveMessage("test-cli-session", "user", "old");
    try store.saveMessage("test-cli-session", "assistant", "history");

    var history: std.ArrayListUnmanaged(Agent.OwnedMessage) = .empty;
    defer {
        for (history.items) |msg| msg.deinit(allocator);
        history.deinit(allocator);
    }

    try history.append(allocator, .{
        .role = .assistant,
        .content = try allocator.dupe(u8, "fresh reply"),
    });

    // Regression: CLI turns with explicit session ids must update the session-store
    // history tables, not just the memories table, so `history list/show` stays populated.
    persistTurn(store, .{ .history = history.items, .total_tokens = 7 }, "test-cli-session", "/reset", "fresh reply");

    const detailed = try store.loadMessagesDetailed(allocator, "test-cli-session", 10, 0);
    defer memory_mod.freeDetailedMessages(allocator, detailed);
    try std.testing.expectEqual(@as(usize, 2), detailed.len);
    try std.testing.expectEqualStrings("user", detailed[0].role);
    try std.testing.expectEqualStrings(commands.BARE_SESSION_RESET_PROMPT, detailed[0].content);
    try std.testing.expectEqualStrings("assistant", detailed[1].role);
    try std.testing.expectEqualStrings("fresh reply", detailed[1].content);
}

test "persistTurn falls back to rendered response when assistant history is absent" {
    const allocator = std.testing.allocator;
    var mem = try memory_mod.SqliteMemory.init(allocator, ":memory:");
    defer mem.deinit();

    const store = mem.sessionStore();
    var history: std.ArrayListUnmanaged(Agent.OwnedMessage) = .empty;
    defer history.deinit(allocator);

    // Regression: degraded turns can return a response without appending a final
    // assistant history message, so persistence must keep the rendered reply.
    persistTurn(store, .{ .history = history.items, .total_tokens = 9 }, "fallback-session", "hello", "fallback reply");

    const detailed = try store.loadMessagesDetailed(allocator, "fallback-session", 10, 0);
    defer memory_mod.freeDetailedMessages(allocator, detailed);
    try std.testing.expectEqual(@as(usize, 2), detailed.len);
    try std.testing.expectEqualStrings("assistant", detailed[1].role);
    try std.testing.expectEqualStrings("fallback reply", detailed[1].content);
}

test "persistTurn does not persist system prompt history entries" {
    const allocator = std.testing.allocator;
    var mem = try memory_mod.SqliteMemory.init(allocator, ":memory:");
    defer mem.deinit();

    const store = mem.sessionStore();
    var history: std.ArrayListUnmanaged(Agent.OwnedMessage) = .empty;
    defer {
        for (history.items) |msg| msg.deinit(allocator);
        history.deinit(allocator);
    }

    try history.append(allocator, .{
        .role = .system,
        .content = try allocator.dupe(u8, "ops contact admin@example.com token=sk-system-secret"),
    });
    try history.append(allocator, .{
        .role = .assistant,
        .content = try allocator.dupe(u8, "ok"),
    });

    persistTurn(store, .{ .history = history.items, .total_tokens = 1 }, "system-history-session", "hello", "ok");

    const detailed = try store.loadMessagesDetailed(allocator, "system-history-session", 10, 0);
    defer memory_mod.freeDetailedMessages(allocator, detailed);
    try std.testing.expectEqual(@as(usize, 2), detailed.len);
    for (detailed) |message| {
        try std.testing.expect(!std.mem.eql(u8, message.role, "system"));
        try std.testing.expect(std.mem.indexOf(u8, message.content, "admin@example.com") == null);
        try std.testing.expect(std.mem.indexOf(u8, message.content, "sk-system-secret") == null);
    }
}

// ════════════════════════════════════════════════════════════════════════════
// Durable transcript entries (W5)
// ════════════════════════════════════════════════════════════════════════════

pub const ProviderUsage = struct {
    prompt_tokens: u32 = 0,
    completion_tokens: u32 = 0,
    total_tokens: u32 = 0,
};

pub const AssistantEntry = struct {
    text: []const u8 = "",
    reasoning: []const u8 = "",
    tool_calls: []const providers.ToolCall = &.{},
    reasoning_blocks: []const providers.ReasoningBlock = &.{},
    usage: ProviderUsage = .{},
    stop_reason: []const u8 = "stop",
    partial: bool = false,
};

pub const SectionDelta = struct {
    key: []const u8,
    text: ?[]const u8,
};

pub const ReplayState = struct {
    messages: []Agent.OwnedMessage,
    total_tokens: u64 = 0,
};

pub fn freeReplayState(allocator: std.mem.Allocator, state: ReplayState) void {
    for (state.messages) |msg| msg.deinit(allocator);
    allocator.free(state.messages);
}

pub fn encodeUserEntry(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{ .text = text }, .{});
}

pub fn encodeAssistantEntry(allocator: std.mem.Allocator, entry: AssistantEntry) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(allocator);

    const text_json = try std.json.Stringify.valueAlloc(allocator, entry.text, .{});
    defer allocator.free(text_json);
    const reasoning_json = try std.json.Stringify.valueAlloc(allocator, entry.reasoning, .{});
    defer allocator.free(reasoning_json);
    const stop_json = try std.json.Stringify.valueAlloc(allocator, entry.stop_reason, .{});
    defer allocator.free(stop_json);

    try buf.appendSlice(allocator, "{\"text\":");
    try buf.appendSlice(allocator, text_json);
    try buf.appendSlice(allocator, ",\"reasoning\":");
    try buf.appendSlice(allocator, reasoning_json);
    try buf.appendSlice(allocator, ",\"tool_calls\":[");
    for (entry.tool_calls, 0..) |call, i| {
        if (i > 0) try buf.append(allocator, ',');
        const id_json = try std.json.Stringify.valueAlloc(allocator, call.id, .{});
        defer allocator.free(id_json);
        const name_json = try std.json.Stringify.valueAlloc(allocator, call.name, .{});
        defer allocator.free(name_json);
        const args_json = try std.json.Stringify.valueAlloc(allocator, call.arguments, .{});
        defer allocator.free(args_json);
        try buf.appendSlice(allocator, "{\"id\":");
        try buf.appendSlice(allocator, id_json);
        try buf.appendSlice(allocator, ",\"name\":");
        try buf.appendSlice(allocator, name_json);
        try buf.appendSlice(allocator, ",\"arguments\":");
        try buf.appendSlice(allocator, args_json);
        try buf.append(allocator, '}');
    }
    try buf.appendSlice(allocator, "],\"reasoning_blocks\":[");
    for (entry.reasoning_blocks, 0..) |block, i| {
        if (i > 0) try buf.append(allocator, ',');
        const thinking_json = try std.json.Stringify.valueAlloc(allocator, block.thinking, .{});
        defer allocator.free(thinking_json);
        const sig_json = try std.json.Stringify.valueAlloc(allocator, block.signature, .{});
        defer allocator.free(sig_json);
        try buf.appendSlice(allocator, "{\"thinking\":");
        try buf.appendSlice(allocator, thinking_json);
        try buf.appendSlice(allocator, ",\"signature\":");
        try buf.appendSlice(allocator, sig_json);
        try buf.append(allocator, '}');
    }
    const usage_json = try std.fmt.allocPrint(allocator, "],\"usage\":{{\"prompt_tokens\":{d},\"completion_tokens\":{d},\"total_tokens\":{d}}},\"stop_reason\":", .{
        entry.usage.prompt_tokens,
        entry.usage.completion_tokens,
        entry.usage.total_tokens,
    });
    defer allocator.free(usage_json);
    try buf.appendSlice(allocator, usage_json);
    try buf.appendSlice(allocator, stop_json);
    try buf.appendSlice(allocator, if (entry.partial) ",\"partial\":true}" else ",\"partial\":false}");
    return try buf.toOwnedSlice(allocator);
}

pub fn encodeToolResultEntry(allocator: std.mem.Allocator, tool_call_id: []const u8, name: []const u8, output: []const u8, is_error: bool) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{
        .tool_call_id = tool_call_id,
        .name = name,
        .output = output,
        .is_error = is_error,
    }, .{});
}

pub fn encodeSystemEntry(allocator: std.mem.Allocator, baseline: bool, entries: []const SectionDelta) ![]u8 {
    var items: std.ArrayListUnmanaged(u8) = .empty;
    defer items.deinit(allocator);
    try items.append(allocator, '[');
    for (entries, 0..) |entry, i| {
        if (i > 0) try items.append(allocator, ',');
        const key_json = try std.json.Stringify.valueAlloc(allocator, entry.key, .{});
        defer allocator.free(key_json);
        try items.appendSlice(allocator, "{\"key\":");
        try items.appendSlice(allocator, key_json);
        try items.appendSlice(allocator, ",\"text\":");
        if (entry.text) |text| {
            const text_json = try std.json.Stringify.valueAlloc(allocator, text, .{});
            defer allocator.free(text_json);
            try items.appendSlice(allocator, text_json);
        } else {
            try items.appendSlice(allocator, "null");
        }
        try items.append(allocator, '}');
    }
    try items.append(allocator, ']');
    return std.fmt.allocPrint(allocator, "{{\"baseline\":{s},\"sections\":{s}}}", .{
        if (baseline) "true" else "false",
        items.items,
    });
}

pub fn encodeToolSurfaceEntry(allocator: std.mem.Allocator, tools_added: []const []const u8, tools_removed: []const []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{
        .baseline = false,
        .tools_added = tools_added,
        .tools_removed = tools_removed,
    }, .{});
}

pub fn encodeMarkerEntry(allocator: std.mem.Allocator, summary: []const u8, head: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{
        .summary = summary,
        .head = head,
    }, .{});
}

// ── Commit helpers (no-op when the store has no entry log) ────────────────

fn entryStoreSupported(store: ?memory_mod.SessionStore) bool {
    const s = store orelse return false;
    return s.supportsEntries();
}

/// Append an entry and return its id (caller frees with `allocator`).
pub fn commitEntry(allocator: std.mem.Allocator, store: ?memory_mod.SessionStore, session_key: ?[]const u8, kind: []const u8, data_json: []const u8) ?[]u8 {
    const s = store orelse return null;
    const sid = session_key orelse return null;
    if (!entryStoreSupported(s)) return null;
    var entry = s.appendEntry(sid, kind, data_json, null) catch return null;
    defer entry.deinit(allocator);
    return allocator.dupe(u8, entry.id) catch null;
}

pub fn commitUserEntry(allocator: std.mem.Allocator, store: ?memory_mod.SessionStore, session_key: ?[]const u8, text: []const u8) ?[]u8 {
    const json = encodeUserEntry(allocator, text) catch return null;
    defer allocator.free(json);
    if (comptime team_enabled) {
        // Team (Phase 5): entries arriving on a peer-qualified session carry a
        // sender descriptor (`kind="agent"` + origin node).
        if (team_mod.senderJsonForSession(allocator, session_key)) |sender| {
            defer allocator.free(sender);
            const s = store orelse return null;
            const sid = session_key orelse return null;
            if (!entryStoreSupported(s)) return null;
            var entry = s.appendEntry(sid, "user", json, sender) catch return null;
            defer entry.deinit(allocator);
            return allocator.dupe(u8, entry.id) catch null;
        }
    }
    return commitEntry(allocator, store, session_key, "user", json);
}

pub fn commitAssistantEntry(allocator: std.mem.Allocator, store: ?memory_mod.SessionStore, session_key: ?[]const u8, entry: AssistantEntry) ?[]u8 {
    const json = encodeAssistantEntry(allocator, entry) catch return null;
    defer allocator.free(json);
    return commitEntry(allocator, store, session_key, "assistant", json);
}

pub fn updateAssistantEntry(allocator: std.mem.Allocator, store: ?memory_mod.SessionStore, entry_id: ?[]const u8, entry: AssistantEntry) void {
    const s = store orelse return;
    const id = entry_id orelse return;
    if (s.vtable.updateSessionEntry == null) return;
    const json = encodeAssistantEntry(allocator, entry) catch return;
    defer allocator.free(json);
    s.updateEntry(id, json) catch {};
}

pub fn commitToolResultEntry(allocator: std.mem.Allocator, store: ?memory_mod.SessionStore, session_key: ?[]const u8, tool_call_id: []const u8, name: []const u8, output: []const u8, is_error: bool) ?[]u8 {
    const json = encodeToolResultEntry(allocator, tool_call_id, name, output, is_error) catch return null;
    defer allocator.free(json);
    return commitEntry(allocator, store, session_key, "tool_result", json);
}

pub fn deleteEntry(store: ?memory_mod.SessionStore, entry_id: ?[]const u8) void {
    const s = store orelse return;
    const id = entry_id orelse return;
    if (s.vtable.deleteSessionEntry == null) return;
    s.deleteEntry(id) catch {};
}

fn jsonString(allocator: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8) !?[]const u8 {
    const value = obj.get(key) orelse return null;
    if (value != .string) return null;
    return try allocator.dupe(u8, value.string);
}

fn jsonBool(obj: std.json.ObjectMap, key: []const u8, default: bool) bool {
    const value = obj.get(key) orelse return default;
    if (value == .bool) return value.bool;
    return default;
}

fn parseIntField(obj: std.json.ObjectMap, key: []const u8) u32 {
    const value = obj.get(key) orelse return 0;
    if (value == .integer and value.integer > 0) return @intCast(@min(value.integer, std.math.maxInt(u32)));
    return 0;
}

/// Rebuild the message history from the append-only entry log, respecting the
/// active head marker (last compaction/reset entry).
pub fn replayEntries(allocator: std.mem.Allocator, entries: []const memory_mod.SessionEntry) !ReplayState {
    var start_seq: u64 = 0;
    var summary_text: ?[]const u8 = null;
    defer if (summary_text) |s| allocator.free(s);

    var marker_idx: ?usize = null;
    for (entries, 0..) |e, i| {
        if (std.mem.eql(u8, e.kind, "compaction") or std.mem.eql(u8, e.kind, "reset")) marker_idx = i;
    }
    if (marker_idx) |idx| {
        const marker = entries[idx];
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, marker.data_json, .{}) catch null;
        if (parsed) |p| {
            defer p.deinit();
            if (p.value == .object) {
                if (jsonString(allocator, p.value.object, "head") catch null) |head| {
                    defer allocator.free(head);
                    if (std.mem.eql(u8, head, "self")) {
                        start_seq = marker.seq + 1;
                    } else {
                        var found = false;
                        for (entries) |e| {
                            if (std.mem.eql(u8, e.id, head)) {
                                start_seq = e.seq;
                                found = true;
                                break;
                            }
                        }
                        if (!found) start_seq = marker.seq + 1;
                    }
                    if (std.mem.eql(u8, marker.kind, "compaction")) {
                        if (jsonString(allocator, p.value.object, "summary") catch null) |summary| {
                            summary_text = summary;
                        }
                    }
                } else {
                    start_seq = marker.seq + 1;
                }
            }
        }
    }

    var messages: std.ArrayListUnmanaged(Agent.OwnedMessage) = .empty;
    errdefer {
        for (messages.items) |m| m.deinit(allocator);
        messages.deinit(allocator);
    }
    var total_tokens: u64 = 0;

    var pending: std.ArrayListUnmanaged(PendingCall) = .empty;
    defer {
        for (pending.items) |p| {
            allocator.free(p.id);
            allocator.free(p.name);
        }
        pending.deinit(allocator);
    }

    if (summary_text) |sum| {
        const wrapped = try std.fmt.allocPrint(allocator, "<summary>\n{s}\n</summary>", .{sum});
        try messages.append(allocator, .{ .role = .user, .content = wrapped });
    }

    for (entries) |e| {
        if (e.seq < start_seq) continue;
        if (std.mem.eql(u8, e.kind, "compaction") or std.mem.eql(u8, e.kind, "reset") or std.mem.eql(u8, e.kind, "system")) continue;

        const parsed = std.json.parseFromSlice(std.json.Value, allocator, e.data_json, .{}) catch continue;
        defer parsed.deinit();
        if (parsed.value != .object) continue;
        const obj = parsed.value.object;

        // Unanswered tool calls must be closed immediately after their assistant
        // entry; flush synthetic interrupted results before any later entry.
        if (pending.items.len > 0) {
            var matched_pending = false;
            if (std.mem.eql(u8, e.kind, "tool_result")) {
                if (obj.get("tool_call_id")) |id_val| {
                    if (id_val == .string) {
                        for (pending.items) |p| {
                            if (std.mem.eql(u8, p.id, id_val.string)) matched_pending = true;
                        }
                    }
                }
            }
            if (!matched_pending) {
                try flushPendingInterrupted(allocator, &messages, &pending);
            }
        }

        if (std.mem.eql(u8, e.kind, "user")) {
            const text = (jsonString(allocator, obj, "text") catch null) orelse try allocator.dupe(u8, "");
            try messages.append(allocator, .{ .role = .user, .content = text, .entry_id = try allocator.dupe(u8, e.id) });
        } else if (std.mem.eql(u8, e.kind, "assistant")) {
            _ = jsonBool(obj, "partial", false);
            const text = (jsonString(allocator, obj, "text") catch null) orelse try allocator.dupe(u8, "");

            var calls: std.ArrayListUnmanaged(providers.ToolCall) = .empty;
            if (obj.get("tool_calls")) |tc_val| {
                if (tc_val == .array) {
                    for (tc_val.array.items) |item| {
                        if (item != .object) continue;
                        const id = (jsonString(allocator, item.object, "id") catch null) orelse try allocator.dupe(u8, "");
                        const name = (jsonString(allocator, item.object, "name") catch null) orelse try allocator.dupe(u8, "");
                        const args = (jsonString(allocator, item.object, "arguments") catch null) orelse try allocator.dupe(u8, "{}");
                        try calls.append(allocator, .{ .id = id, .name = name, .arguments = args });
                    }
                }
            }
            var blocks: std.ArrayListUnmanaged(providers.ReasoningBlock) = .empty;
            if (obj.get("reasoning_blocks")) |rb_val| {
                if (rb_val == .array) {
                    for (rb_val.array.items) |item| {
                        if (item != .object) continue;
                        const thinking = (jsonString(allocator, item.object, "thinking") catch null) orelse try allocator.dupe(u8, "");
                        const signature = (jsonString(allocator, item.object, "signature") catch null) orelse try allocator.dupe(u8, "");
                        try blocks.append(allocator, .{ .thinking = thinking, .signature = signature });
                    }
                }
            }
            var prompt_tokens: u32 = 0;
            if (obj.get("usage")) |usage_val| {
                if (usage_val == .object) {
                    total_tokens += parseIntField(usage_val.object, "total_tokens");
                    prompt_tokens = parseIntField(usage_val.object, "prompt_tokens");
                }
            }
            const owned_calls = try calls.toOwnedSlice(allocator);
            const owned_blocks = try blocks.toOwnedSlice(allocator);
            try messages.append(allocator, .{
                .role = .assistant,
                .content = text,
                .tool_calls = owned_calls,
                .reasoning_blocks = owned_blocks,
                .usage_prompt_tokens = prompt_tokens,
                .entry_id = try allocator.dupe(u8, e.id),
            });
            for (owned_calls) |call| {
                if (call.id.len == 0) continue;
                const id_copy = try allocator.dupe(u8, call.id);
                errdefer allocator.free(id_copy);
                const name_copy = try allocator.dupe(u8, call.name);
                errdefer allocator.free(name_copy);
                try pending.append(allocator, .{ .id = id_copy, .name = name_copy });
            }
        } else if (std.mem.eql(u8, e.kind, "tool_result")) {
            const call_id = jsonString(allocator, obj, "tool_call_id") catch null;
            const name = jsonString(allocator, obj, "name") catch null;
            const output = (jsonString(allocator, obj, "output") catch null) orelse try allocator.dupe(u8, "");
            if (call_id) |cid| {
                var pi: usize = 0;
                while (pi < pending.items.len) {
                    if (std.mem.eql(u8, pending.items[pi].id, cid)) {
                        const removed = pending.orderedRemove(pi);
                        allocator.free(removed.id);
                        allocator.free(removed.name);
                    } else {
                        pi += 1;
                    }
                }
            }
            try messages.append(allocator, .{
                .role = .tool,
                .content = output,
                .tool_call_id = call_id,
                .name = name,
                .entry_id = try allocator.dupe(u8, e.id),
            });
        }
    }
    if (pending.items.len > 0) {
        try flushPendingInterrupted(allocator, &messages, &pending);
    }

    return .{ .messages = try messages.toOwnedSlice(allocator), .total_tokens = total_tokens };
}

fn flushPendingInterrupted(allocator: std.mem.Allocator, messages: *std.ArrayListUnmanaged(Agent.OwnedMessage), pending: *std.ArrayListUnmanaged(PendingCall)) !void {
    for (pending.items) |p| {
        try messages.append(allocator, .{
            .role = .tool,
            .content = try allocator.dupe(u8, "Interrupted: process exited before the tool result was recorded"),
            .tool_call_id = try allocator.dupe(u8, p.id),
            .name = try allocator.dupe(u8, p.name),
        });
        allocator.free(p.id);
        allocator.free(p.name);
    }
    pending.clearRetainingCapacity();
}

/// Cap a replayed history to roughly `max_messages`, cutting only at safe
/// group boundaries (never between an assistant tool call and its results).
pub fn boundReplayState(allocator: std.mem.Allocator, state: *ReplayState, max_messages: usize) void {
    if (max_messages == 0) return;
    var start: usize = 0;
    while (state.messages.len - start > max_messages) {
        var next = start + 1;
        while (next < state.messages.len and state.messages[next].role == .tool) : (next += 1) {}
        if (next >= state.messages.len) break;
        for (state.messages[start..next]) |msg| msg.deinit(allocator);
        start = next;
    }
    if (start == 0) return;
    const remaining = state.messages.len - start;
    std.mem.copyForwards(Agent.OwnedMessage, state.messages[0..remaining], state.messages[start..]);
    state.messages = allocator.realloc(state.messages, remaining) catch state.messages;
}

const PendingCall = struct { id: []const u8, name: []const u8 };
pub const MAX_TASK_RESTARTS: u32 = 5;

/// Append `interrupted` tool results for tool calls that never received a
/// result (crash while a tool was executing) and mark the session's running
/// generation tasks interrupted (or failed past the restart limit).
pub fn recoverInterruptedTasks(store: memory_mod.SessionStore, allocator: std.mem.Allocator, session_key: []const u8) bool {
    if (!store.supportsEntries()) return false;
    const tasks = store.listTasks(allocator, session_key, "running") catch return false;
    defer memory_mod.freeSessionTasks(allocator, tasks);

    const entries = store.loadEntries(allocator, session_key) catch return tasks.len > 0;
    defer memory_mod.freeSessionEntries(allocator, entries);

    var pending: std.ArrayListUnmanaged(PendingCall) = .empty;
    defer {
        for (pending.items) |p| {
            allocator.free(p.id);
            allocator.free(p.name);
        }
        pending.deinit(allocator);
    }
    var parse_arena = std.heap.ArenaAllocator.init(allocator);
    defer parse_arena.deinit();

    for (entries) |e| {
        const parsed = std.json.parseFromSlice(std.json.Value, parse_arena.allocator(), e.data_json, .{}) catch continue;
        if (parsed.value != .object) continue;
        if (std.mem.eql(u8, e.kind, "assistant")) {
            if (parsed.value.object.get("tool_calls")) |tc_val| {
                if (tc_val == .array) {
                    for (tc_val.array.items) |item| {
                        if (item != .object) continue;
                        const id_val = item.object.get("id") orelse continue;
                        if (id_val != .string or id_val.string.len == 0) continue;
                        const name_val = item.object.get("name");
                        const name = if (name_val) |v| (if (v == .string) v.string else "") else "";
                        const id_copy = allocator.dupe(u8, id_val.string) catch continue;
                        const name_copy = allocator.dupe(u8, name) catch {
                            allocator.free(id_copy);
                            continue;
                        };
                        pending.append(allocator, .{ .id = id_copy, .name = name_copy }) catch {
                            allocator.free(id_copy);
                            allocator.free(name_copy);
                        };
                    }
                }
            }
        } else if (std.mem.eql(u8, e.kind, "tool_result")) {
            const id_val = parsed.value.object.get("tool_call_id") orelse continue;
            if (id_val != .string) continue;
            var i: usize = 0;
            while (i < pending.items.len) {
                if (std.mem.eql(u8, pending.items[i].id, id_val.string)) {
                    const removed = pending.orderedRemove(i);
                    allocator.free(removed.id);
                    allocator.free(removed.name);
                } else {
                    i += 1;
                }
            }
        } else if (std.mem.eql(u8, e.kind, "compaction") or std.mem.eql(u8, e.kind, "reset")) {
            for (pending.items) |p| {
                allocator.free(p.id);
                allocator.free(p.name);
            }
            pending.clearRetainingCapacity();
        }
    }

    var recovered = false;
    for (pending.items) |p| {
        if (commitToolResultEntry(allocator, store, session_key, p.id, p.name, "Interrupted: process exited before the tool result was recorded", true)) |entry_id| {
            allocator.free(entry_id);
            recovered = true;
        }
    }

    for (tasks) |task| {
        const next_restarts = task.restarts + 1;
        const state: []const u8 = if (next_restarts >= MAX_TASK_RESTARTS) "failed" else "interrupted";
        store.updateTask(task.id, state, task.checkpoint_json, next_restarts) catch {};
        recovered = true;
    }
    return recovered;
}

/// Generate a UUIDv7-shaped id for entries/tasks/documents. Caller owns it.
pub fn newId(allocator: std.mem.Allocator) ![]u8 {
    var bytes: [16]u8 = undefined;
    std_compat.crypto.random.bytes(&bytes);
    const ms: u64 = @intCast(@max(0, std_compat.time.milliTimestamp()));
    bytes[0] = @intCast((ms >> 40) & 0xff);
    bytes[1] = @intCast((ms >> 32) & 0xff);
    bytes[2] = @intCast((ms >> 24) & 0xff);
    bytes[3] = @intCast((ms >> 16) & 0xff);
    bytes[4] = @intCast((ms >> 8) & 0xff);
    bytes[5] = @intCast(ms & 0xff);
    bytes[6] = (bytes[6] & 0x0f) | 0x70;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    const hex = std.fmt.bytesToHex(bytes, .lower);
    return std.fmt.allocPrint(allocator, "{s}-{s}-{s}-{s}-{s}", .{
        hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32],
    });
}

// ════════════════════════════════════════════════════════════════════════════
// Entry log tests
// ════════════════════════════════════════════════════════════════════════════

test "entries: append and replay after head" {
    const allocator = std.testing.allocator;
    var mem = try memory_mod.SqliteMemory.init(allocator, ":memory:");
    defer mem.deinit();
    const store = mem.sessionStore();
    const sid = "entries-head-session";

    const id1 = commitUserEntry(allocator, store, sid, "old question").?;
    defer allocator.free(id1);
    const a1 = commitAssistantEntry(allocator, store, sid, .{ .text = "old answer" }).?;
    defer allocator.free(a1);
    const id2 = commitUserEntry(allocator, store, sid, "kept question").?;
    defer allocator.free(id2);
    const a2 = commitAssistantEntry(allocator, store, sid, .{ .text = "kept answer" }).?;
    defer allocator.free(a2);

    const marker_json = try encodeMarkerEntry(allocator, "summary of old turns", id2);
    defer allocator.free(marker_json);
    const marker_id = commitEntry(allocator, store, sid, "compaction", marker_json).?;
    defer allocator.free(marker_id);

    const rows = try store.loadEntries(allocator, sid);
    defer memory_mod.freeSessionEntries(allocator, rows);
    try std.testing.expectEqual(@as(usize, 5), rows.len);
    try std.testing.expect(rows[0].seq < rows[1].seq);
    try std.testing.expectEqualStrings("compaction", rows[4].kind);

    const state = try replayEntries(allocator, rows);
    defer freeReplayState(allocator, state);
    try std.testing.expectEqual(@as(usize, 3), state.messages.len);
    try std.testing.expectEqual(providers.Role.user, state.messages[0].role);
    try std.testing.expect(std.mem.indexOf(u8, state.messages[0].content, "summary of old turns") != null);
    try std.testing.expectEqualStrings("kept question", state.messages[1].content);
    try std.testing.expectEqualStrings("kept answer", state.messages[2].content);
}

test "entries: restore preserves tool_call_id pairs" {
    const allocator = std.testing.allocator;
    var mem = try memory_mod.SqliteMemory.init(allocator, ":memory:");
    defer mem.deinit();
    const store = mem.sessionStore();
    const sid = "entries-tool-session";

    const u = commitUserEntry(allocator, store, sid, "open the file").?;
    defer allocator.free(u);
    const calls = [_]providers.ToolCall{
        .{ .id = "call_abc", .name = "file_read", .arguments = "{\"path\":\"README.md\"}" },
    };
    const blocks = [_]providers.ReasoningBlock{
        .{ .thinking = "need the readme", .signature = "sig_123" },
    };
    const a = commitAssistantEntry(allocator, store, sid, .{
        .text = "checking",
        .tool_calls = &calls,
        .reasoning_blocks = &blocks,
        .usage = .{ .prompt_tokens = 10, .completion_tokens = 5, .total_tokens = 15 },
        .stop_reason = "tool_calls",
    }).?;
    defer allocator.free(a);
    const t = commitToolResultEntry(allocator, store, sid, "call_abc", "file_read", "line one", false).?;
    defer allocator.free(t);

    const rows = try store.loadEntries(allocator, sid);
    defer memory_mod.freeSessionEntries(allocator, rows);
    const state = try replayEntries(allocator, rows);
    defer freeReplayState(allocator, state);

    try std.testing.expectEqual(@as(usize, 3), state.messages.len);
    try std.testing.expectEqual(@as(u64, 15), state.total_tokens);
    const assistant = state.messages[1];
    try std.testing.expectEqual(providers.Role.assistant, assistant.role);
    try std.testing.expectEqual(@as(usize, 1), assistant.tool_calls.len);
    try std.testing.expectEqualStrings("call_abc", assistant.tool_calls[0].id);
    try std.testing.expectEqualStrings("file_read", assistant.tool_calls[0].name);
    try std.testing.expectEqual(@as(usize, 1), assistant.reasoning_blocks.len);
    try std.testing.expectEqualStrings("sig_123", assistant.reasoning_blocks[0].signature);
    const tool_msg = state.messages[2];
    try std.testing.expectEqual(providers.Role.tool, tool_msg.role);
    try std.testing.expectEqualStrings("call_abc", tool_msg.tool_call_id.?);
    try std.testing.expectEqualStrings("line one", tool_msg.content);
}

test "persistence: crash mid-request resumes or marks interrupted" {
    const allocator = std.testing.allocator;
    var mem = try memory_mod.SqliteMemory.init(allocator, ":memory:");
    defer mem.deinit();
    const store = mem.sessionStore();

    // Case 1: crash while a request was in flight (user entry + running task).
    const sid1 = "crash-mid-request";
    const user_entry1 = commitUserEntry(allocator, store, sid1, "hello").?;
    defer allocator.free(user_entry1);
    const task_id1 = try newId(allocator);
    defer allocator.free(task_id1);
    try store.saveTask(.{ .id = task_id1, .session_id = sid1, .kind = "generation", .state = "running" });
    try std.testing.expect(recoverInterruptedTasks(store, allocator, sid1));
    const tasks1 = try store.listTasks(allocator, sid1, null);
    defer memory_mod.freeSessionTasks(allocator, tasks1);
    try std.testing.expectEqual(@as(usize, 1), tasks1.len);
    try std.testing.expectEqualStrings("interrupted", tasks1[0].state);
    try std.testing.expectEqual(@as(u32, 1), tasks1[0].restarts);

    // Case 2: crash during a tool call (assistant tool call without a result).
    const sid2 = "crash-during-tool";
    const user_entry2 = commitUserEntry(allocator, store, sid2, "run a command").?;
    defer allocator.free(user_entry2);
    const calls = [_]providers.ToolCall{
        .{ .id = "call_sleep", .name = "shell", .arguments = "{\"command\":\"sleep 20\"}" },
    };
    const assistant_entry2 = commitAssistantEntry(allocator, store, sid2, .{
        .text = "",
        .tool_calls = &calls,
        .stop_reason = "tool_calls",
    }).?;
    defer allocator.free(assistant_entry2);
    const task_id2 = try newId(allocator);
    defer allocator.free(task_id2);
    try store.saveTask(.{ .id = task_id2, .session_id = sid2, .kind = "generation", .state = "running" });

    try std.testing.expect(recoverInterruptedTasks(store, allocator, sid2));
    const rows = try store.loadEntries(allocator, sid2);
    defer memory_mod.freeSessionEntries(allocator, rows);
    const state = try replayEntries(allocator, rows);
    defer freeReplayState(allocator, state);
    try std.testing.expectEqual(@as(usize, 3), state.messages.len);
    try std.testing.expectEqualStrings("call_sleep", state.messages[1].tool_calls[0].id);
    try std.testing.expectEqual(providers.Role.tool, state.messages[2].role);
    try std.testing.expectEqualStrings("call_sleep", state.messages[2].tool_call_id.?);
    try std.testing.expect(std.mem.startsWith(u8, state.messages[2].content, "Interrupted"));
}

test "retry: crash restarts limited to 5" {
    const allocator = std.testing.allocator;
    var mem = try memory_mod.SqliteMemory.init(allocator, ":memory:");
    defer mem.deinit();
    const store = mem.sessionStore();
    const sid = "restart-limit-session";
    const task_id = try newId(allocator);
    defer allocator.free(task_id);
    try store.saveTask(.{ .id = task_id, .session_id = sid, .kind = "generation", .state = "running" });

    var restarts_before_bail: u32 = 0;
    var saw_failed = false;
    var i: u32 = 0;
    while (i < 8) : (i += 1) {
        _ = recoverInterruptedTasks(store, allocator, sid);
        const tasks = try store.listTasks(allocator, sid, null);
        defer memory_mod.freeSessionTasks(allocator, tasks);
        try std.testing.expectEqual(@as(usize, 1), tasks.len);
        if (std.mem.eql(u8, tasks[0].state, "failed")) {
            saw_failed = true;
            try std.testing.expectEqual(MAX_TASK_RESTARTS, tasks[0].restarts);
            break;
        }
        try std.testing.expect(std.mem.eql(u8, tasks[0].state, "interrupted"));
        restarts_before_bail = tasks[0].restarts;
        // Simulate another crash while running (keeping the restart count).
        try store.updateTask(task_id, "running", null, tasks[0].restarts);
    }
    try std.testing.expectEqual(@as(u32, MAX_TASK_RESTARTS - 1), restarts_before_bail);
    try std.testing.expectEqual(@as(u32, 5), MAX_TASK_RESTARTS);
    try std.testing.expect(saw_failed);
}
