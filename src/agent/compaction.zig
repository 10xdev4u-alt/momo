//! History compaction — token estimation, auto-compaction, force-compression, trimming.
//!
//! Extracted from agent/root.zig. All functions operate on history slices
//! passed by the caller; no dependency on the Agent struct.

const std = @import("std");
const std_compat = @import("compat");
const builtin = @import("builtin");
const fs_compat = @import("../fs_compat.zig");
const log = std.log.scoped(.agent);
const providers = @import("../providers/root.zig");
const config_types = @import("../config_types.zig");
const path_prefix = @import("../path_prefix.zig");
const util = @import("../util.zig");
const redaction = @import("../redaction.zig");
const Provider = providers.Provider;
const ChatMessage = providers.ChatMessage;
const bootstrap_mod = @import("../bootstrap/root.zig");
const BootstrapProvider = bootstrap_mod.BootstrapProvider;
const pathStartsWith = path_prefix.pathStartsWith;

const Agent = @import("root.zig").Agent;
const OwnedMessage = Agent.OwnedMessage;

// ═══════════════════════════════════════════════════════════════════════════
// Constants
// ═══════════════════════════════════════════════════════════════════════════

/// Default: keep this many most-recent non-system messages after compaction.
pub const DEFAULT_COMPACTION_KEEP_RECENT: u32 = 20;

/// Default: max characters retained in stored compaction summary.
pub const DEFAULT_COMPACTION_MAX_SUMMARY_CHARS: u32 = 2_000;
/// Maximum characters appended from workspace critical rules.
const MAX_WORKSPACE_CONTEXT_CHARS: usize = 2_000;
/// Maximum AGENTS.md bytes read for critical rules extraction.
const MAX_AGENTS_FILE_BYTES: usize = 2 * 1024 * 1024;

/// Default: max characters in source transcript passed to the summarizer.
pub const DEFAULT_COMPACTION_MAX_SOURCE_CHARS: u32 = 12_000;

/// Default token limit for context window (used by token-based compaction trigger).
pub const DEFAULT_TOKEN_LIMIT: u64 = config_types.DEFAULT_AGENT_TOKEN_LIMIT;

/// Minimum history length before context exhaustion recovery is attempted.
pub const CONTEXT_RECOVERY_MIN_HISTORY: usize = 6;

/// Number of recent messages to keep during force compression.
pub const CONTEXT_RECOVERY_KEEP: usize = 4;

// ═══════════════════════════════════════════════════════════════════════════
// Config
// ═══════════════════════════════════════════════════════════════════════════

pub const CompactionConfig = struct {
    keep_recent: u32 = DEFAULT_COMPACTION_KEEP_RECENT,
    max_summary_chars: u32 = DEFAULT_COMPACTION_MAX_SUMMARY_CHARS,
    max_source_chars: u32 = DEFAULT_COMPACTION_MAX_SOURCE_CHARS,
    token_limit: u64 = DEFAULT_TOKEN_LIMIT,
    max_history_messages: u32 = 50,
    workspace_dir: ?[]const u8 = null,
    bootstrap_provider: ?BootstrapProvider = null,
};

/// Phase 3 compaction policy defaults (modelled on Pi).
pub const DEFAULT_RESERVE_TOKENS: u64 = 16_384;
pub const DEFAULT_KEEP_RECENT_TOKENS: u64 = 20_000;
pub const DEFAULT_STRUCTURED_SUMMARY_CHARS: u32 = 8_000;

/// Reserve tokens scaled so it never exceeds ~20% of a small context window.
pub fn effectiveReserve(window_tokens: u64, reserve_tokens: u64) u64 {
    if (window_tokens == 0) return reserve_tokens;
    return @min(reserve_tokens, window_tokens / 5);
}

/// Structured summary prompt (Pi's six required headings).
pub const SUMMARY_SYSTEM_PROMPT =
    "You are a context summarization assistant. Your task is to read a conversation between a user and an AI assistant, and produce a structured summary following the exact format specified.\n\n" ++
    "Do NOT continue the conversation. Do NOT respond to any questions in the conversation. ONLY output the structured summary.";

pub const SUMMARY_PROMPT =
    \\The messages above are a conversation to summarize. Create a structured context checkpoint summary that another LLM will use to continue the work.
    \\
    \\Use this EXACT format:
    \\
    \\## Goal
    \\[What is the user trying to accomplish? Can be multiple items if the session covers different tasks.]
    \\
    \\## Constraints & Preferences
    \\- [Any constraints, preferences, or requirements mentioned by user]
    \\- [Or "(none)" if none were mentioned]
    \\
    \\## Progress
    \\### Done
    \\- [x] [Completed tasks/changes]
    \\
    \\### In Progress
    \\- [ ] [Current work]
    \\
    \\### Blocked
    \\- [Issues preventing progress, if any]
    \\
    \\## Key Decisions
    \\- **[Decision]**: [Brief rationale]
    \\
    \\## Next Steps
    \\1. [Ordered list of what should happen next]
    \\
    \\## Critical Context
    \\- [Any data, examples, or references needed to continue]
    \\- [Or "(none)" if not applicable]
    \\
    \\Keep each section concise. Preserve exact file paths, function names, and error messages.
;

pub const SUMMARY_PREFIX = "The conversation history before this point was compacted into the following summary:\n\n";

/// Format a structured summary into the prompt message injected after compaction.
pub fn formatSummaryMessage(allocator: std.mem.Allocator, summary: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}<summary>\n{s}\n</summary>", .{ SUMMARY_PREFIX, summary });
}

pub const CompactionOutcome = struct {
    compacted: bool = false,
    /// Index (in the pre-compaction history) of the first kept message.
    cut_index: usize = 0,
    /// Owned raw summary string (caller frees with allocator).
    summary: ?[]u8 = null,
};

/// Estimate tokens for one owned message (char/4 heuristic).
pub fn messageTokenEstimate(msg: *const OwnedMessage) u64 {
    var total_chars: u64 = msg.content.len;
    if (msg.tool_call_id) |id| total_chars += id.len;
    if (msg.name) |name| total_chars += name.len;
    for (msg.tool_calls) |tc| {
        total_chars += tc.id.len + tc.name.len + tc.arguments.len;
    }
    return (total_chars + 3) / 4;
}

/// Context estimate anchored on the newest measured assistant usage, plus a
/// char/4 estimate for later messages and a planned system prompt delta.
pub fn estimateContextTokens(history: []const OwnedMessage, planned_system_delta_tokens: u64) u64 {
    var anchor_idx: ?usize = null;
    var i: usize = history.len;
    while (i > 0) {
        i -= 1;
        if (history[i].role == .assistant and history[i].usage_prompt_tokens > 0) {
            anchor_idx = i;
            break;
        }
    }
    if (anchor_idx) |idx| {
        var total: u64 = history[idx].usage_prompt_tokens;
        for (history[idx + 1 ..]) |*msg| {
            total +|= messageTokenEstimate(msg);
        }
        return total +| planned_system_delta_tokens;
    }
    return tokenEstimate(history) +| planned_system_delta_tokens;
}

/// Pick the index where the kept tail starts so that the tail covers at least
/// `keep_recent_tokens`. Never splits an assistant tool call from its results:
/// the cut is moved back until the first kept message is not a tool result.
pub fn selectCut(history: []const OwnedMessage, start: usize, keep_recent_tokens: u64) usize {
    if (history.len <= start) return start;
    var cut: usize = history.len;
    var accumulated: u64 = 0;
    while (cut > start) {
        cut -= 1;
        accumulated +|= messageTokenEstimate(&history[cut]);
        if (accumulated >= keep_recent_tokens) break;
    }
    // A kept tail must never begin with a tool result: pull the call in.
    while (cut > start and history[cut].role == .tool) cut -= 1;
    // Never begin the tail on a system message.
    while (cut < history.len and history[cut].role == .system) cut += 1;
    if (cut >= history.len) {
        // Keep at least the last group.
        cut = history.len - 1;
        while (cut > start and history[cut].role == .tool) cut -= 1;
    }
    return cut;
}

// ═══════════════════════════════════════════════════════════════════════════
// Public functions
// ═══════════════════════════════════════════════════════════════════════════

/// Estimate total tokens in conversation history using heuristic: (total_chars + 3) / 4.
pub fn tokenEstimate(history: []const OwnedMessage) u64 {
    var total_chars: u64 = 0;
    for (history) |*msg| {
        total_chars += msg.content.len;
        if (msg.tool_call_id) |id| total_chars += id.len;
        if (msg.name) |name| total_chars += name.len;
        for (msg.tool_calls) |tc| {
            total_chars += tc.id.len + tc.name.len + tc.arguments.len;
        }
    }
    return (total_chars + 3) / 4;
}

/// Legacy count/token-threshold auto-compaction (kept for direct callers and
/// tests). Uses the same structured summarizer and safe cut as the agent loop.
pub fn autoCompactHistory(
    allocator: std.mem.Allocator,
    history: *std.ArrayListUnmanaged(OwnedMessage),
    provider: Provider,
    model_name: []const u8,
    config: CompactionConfig,
    redactor: ?*redaction.Redactor,
) !bool {
    const has_system = history.items.len > 0 and history.items[0].role == .system;
    const start: usize = if (has_system) 1 else 0;
    const non_system_count = history.items.len - start;

    // Trigger on message count exceeding threshold
    const count_trigger = non_system_count > config.max_history_messages;

    // Trigger on token estimate exceeding 75% of token limit
    const token_threshold = (config.token_limit * 3) / 4;
    const token_trigger = config.token_limit > 0 and tokenEstimate(history.items) > token_threshold;

    if (!count_trigger and !token_trigger) return false;

    const keep_recent = @min(config.keep_recent, @as(u32, @intCast(non_system_count)));
    var compact_count = non_system_count - keep_recent;
    if (compact_count == 0) return false;

    const compact_end = adjustKeepStartForToolResultPair(history.items, start, start + compact_count);
    compact_count = compact_end - start;
    if (compact_count == 0) return false;

    const outcome = try compactAtCut(allocator, history, provider, model_name, config, redactor, start, compact_end, null, true);
    if (outcome.summary) |s| allocator.free(s);
    return outcome.compacted;
}

/// Phase 3 compaction: summarize everything before a safe cut derived from
/// `keep_recent_tokens`, keeping the recent tail intact.
pub fn compactHistory(
    allocator: std.mem.Allocator,
    history: *std.ArrayListUnmanaged(OwnedMessage),
    provider: Provider,
    model_name: []const u8,
    config: CompactionConfig,
    redactor: ?*redaction.Redactor,
    keep_recent_tokens: u64,
    summary_model: ?[]const u8,
) !CompactionOutcome {
    const has_system = history.items.len > 0 and history.items[0].role == .system;
    const start: usize = if (has_system) 1 else 0;
    if (history.items.len <= start + 1) return .{};

    var cut = selectCut(history.items, start, keep_recent_tokens);
    if (cut <= start) {
        // The whole history fits the keep budget, but we still need room:
        // compact roughly the older half and keep the recent half.
        const total_tokens = tokenEstimate(history.items[start..]);
        cut = selectCut(history.items, start, @max(@as(u64, 1), total_tokens / 2));
        while (cut > start and history.items[cut].role == .tool) cut -= 1;
    }
    if (cut <= start) {
        cut = start + 1;
        while (cut < history.items.len and history.items[cut].role == .tool) cut += 1;
    }
    if (cut <= start or cut >= history.items.len) return .{};

    return try compactAtCut(allocator, history, provider, model_name, config, redactor, start, cut, summary_model, false);
}

fn compactAtCut(
    allocator: std.mem.Allocator,
    history: *std.ArrayListUnmanaged(OwnedMessage),
    provider: Provider,
    model_name: []const u8,
    config: CompactionConfig,
    redactor: ?*redaction.Redactor,
    start: usize,
    cut: usize,
    summary_model: ?[]const u8,
    legacy_format: bool,
) !CompactionOutcome {
    if (cut <= start or cut > history.items.len) return .{};

    const transcript = try buildCompactionTranscript(allocator, history.items, start, cut, config.max_source_chars, redactor);
    defer allocator.free(transcript);

    const summary_raw = (try summarizeStructured(allocator, provider, summary_model orelse model_name, transcript, config, redactor)) orelse
        try fallbackTailSummary(allocator, transcript, config.max_summary_chars);
    defer allocator.free(summary_raw);

    const summary_for_storage = try allocator.dupe(u8, summary_raw);
    errdefer allocator.free(summary_for_storage);

    const summary_content = if (legacy_format)
        try std.fmt.allocPrint(allocator, "[Compaction summary]\n{s}", .{summary_for_storage})
    else
        try formatSummaryMessage(allocator, summary_for_storage);
    errdefer allocator.free(summary_content);

    // Free old messages being compacted
    for (history.items[start..cut]) |*msg| {
        msg.deinit(allocator);
    }

    // Replace compacted messages with the summary message.
    history.items[start] = .{
        .role = if (legacy_format) .assistant else .user,
        .content = summary_content,
    };

    // Shift remaining messages down.
    if (cut > start + 1) {
        const src = history.items[cut..];
        std.mem.copyForwards(OwnedMessage, history.items[start + 1 ..], src);
        history.items.len -= (cut - start - 1);
    }

    return .{ .compacted = true, .cut_index = cut, .summary = summary_for_storage };
}

fn adjustKeepStartForToolResultPair(
    history: []const OwnedMessage,
    start: usize,
    keep_start: usize,
) usize {
    var adjusted = keep_start;
    while (adjusted > start and adjusted < history.len and history[adjusted].role == .tool) {
        adjusted -= 1;
    }
    return adjusted;
}

/// Force-compress history for context exhaustion recovery.
/// Keeps system prompt (if any) + last CONTEXT_RECOVERY_KEEP messages. If the
/// keep window would start with a tool result, it is extended backward so the
/// result is not orphaned from the assistant turn that produced it.
/// Everything in between is dropped without LLM summarization (we can't call
/// the LLM since the context is exhausted). Returns true if compression was performed.
pub fn forceCompressHistory(
    allocator: std.mem.Allocator,
    history: *std.ArrayListUnmanaged(OwnedMessage),
) bool {
    const has_system = history.items.len > 0 and history.items[0].role == .system;
    const start: usize = if (has_system) 1 else 0;
    const non_system_count = history.items.len - start;

    if (non_system_count <= CONTEXT_RECOVERY_KEEP) return false;

    const keep_start = adjustKeepStartForToolResultPair(
        history.items,
        start,
        history.items.len - CONTEXT_RECOVERY_KEEP,
    );
    if (keep_start == start) return false;
    const to_remove = keep_start - start;

    // Free messages being removed
    for (history.items[start..keep_start]) |*msg| {
        msg.deinit(allocator);
    }

    // Shift remaining elements
    const src = history.items[keep_start..];
    std.mem.copyForwards(OwnedMessage, history.items[start..], src);
    history.items.len -= to_remove;

    return true;
}

/// Trim history to prevent unbounded growth.
/// Preserves the system prompt (first message) and the most recent messages.
pub fn trimHistory(
    allocator: std.mem.Allocator,
    history: *std.ArrayListUnmanaged(OwnedMessage),
    max_history_messages: u32,
) void {
    const max = max_history_messages;
    if (history.items.len <= max + 1) return; // +1 for system prompt

    const has_system = history.items.len > 0 and history.items[0].role == .system;
    const start: usize = if (has_system) 1 else 0;
    const non_system_count = history.items.len - start;

    if (non_system_count <= max) return;

    var to_remove = non_system_count - max;
    const keep_start = adjustKeepStartForToolResultPair(history.items, start, start + to_remove);
    to_remove = keep_start - start;
    if (to_remove == 0) return;
    // Free the messages being removed
    for (history.items[start .. start + to_remove]) |*msg| {
        msg.deinit(allocator);
    }

    // Shift remaining elements
    const src = history.items[start + to_remove ..];
    std.mem.copyForwards(OwnedMessage, history.items[start..], src);
    history.items.len -= to_remove;

    // Shrink backing array if capacity is much larger than needed
    if (history.capacity > history.items.len * 2 + 8) {
        history.shrinkAndFree(allocator, history.items.len);
    }
}

// ═══════════════════════════════════════════════════════════════════════════
// Internal helpers
// ═══════════════════════════════════════════════════════════════════════════

/// Maximum characters kept per message line in a compaction transcript.
const TRANSCRIPT_MESSAGE_MAX_CHARS: usize = 2_000;

fn appendRedactedLine(
    allocator: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    label: []const u8,
    content: []const u8,
    redactor: ?*redaction.Redactor,
) !void {
    const redacted_content = if (redactor) |r| try r.redact(allocator, content) else null;
    defer if (redacted_content) |owned| allocator.free(owned);
    const source = redacted_content orelse content;
    const truncated = if (source.len > TRANSCRIPT_MESSAGE_MAX_CHARS)
        util.truncateUtf8(source, TRANSCRIPT_MESSAGE_MAX_CHARS)
    else
        source;
    try buf.appendSlice(allocator, label);
    try buf.appendSlice(allocator, truncated);
    try buf.append(allocator, '\n');
}

/// Build a Pi-style compaction transcript: omits system/thinking, includes
/// assistant tool calls as `name(k=v)` and truncates each entry at 2000 chars.
fn buildCompactionTranscript(
    allocator: std.mem.Allocator,
    history_items: []const OwnedMessage,
    start: usize,
    end: usize,
    max_source_chars: u32,
    redactor: ?*redaction.Redactor,
) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);

    for (history_items[start..end]) |*msg| {
        switch (msg.role) {
            .system => continue,
            .user => try appendRedactedLine(allocator, &buf, "[User]: ", msg.content, redactor),
            .assistant => {
                if (msg.content.len > 0) {
                    try appendRedactedLine(allocator, &buf, "[Assistant]: ", msg.content, redactor);
                }
                if (msg.tool_calls.len > 0) {
                    var line: std.ArrayList(u8) = .empty;
                    defer line.deinit(allocator);
                    try line.appendSlice(allocator, "[Assistant tool calls]: ");
                    for (msg.tool_calls, 0..) |tc, i| {
                        if (i > 0) try line.appendSlice(allocator, ", ");
                        const args_redacted = if (redactor) |r| try r.redact(allocator, tc.arguments) else null;
                        defer if (args_redacted) |a| allocator.free(a);
                        try line.appendSlice(allocator, tc.name);
                        try line.append(allocator, '(');
                        try formatToolArguments(allocator, &line, args_redacted orelse tc.arguments);
                        try line.append(allocator, ')');
                    }
                    try line.append(allocator, '\n');
                    try buf.appendSlice(allocator, line.items);
                }
            },
            .tool => try appendRedactedLine(allocator, &buf, "[Tool result]: ", msg.content, redactor),
        }
    }

    if (buf.items.len > max_source_chars) {
        // Preserve the most recent part of the transcript (tail), on a UTF-8 boundary.
        const keep = util.truncateUtf8(buf.items, max_source_chars).len;
        var drop_start = buf.items.len - keep;
        while (drop_start < buf.items.len and (buf.items[drop_start] & 0xC0) == 0x80) drop_start += 1;
        const remaining = buf.items.len - drop_start;
        std.mem.copyForwards(u8, buf.items[0..remaining], buf.items[drop_start..]);
        buf.items.len = remaining;
    }

    return buf.toOwnedSlice(allocator);
}

/// Render a tool-call arguments JSON object as `k=v, k2=v2`.
fn formatToolArguments(allocator: std.mem.Allocator, out: *std.ArrayList(u8), arguments: []const u8) !void {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, arguments, .{}) catch {
        try out.appendSlice(allocator, arguments);
        return;
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        try out.appendSlice(allocator, arguments);
        return;
    }
    var it = parsed.value.object.iterator();
    var first = true;
    while (it.next()) |entry| {
        if (!first) try out.appendSlice(allocator, ", ");
        first = false;
        try out.appendSlice(allocator, entry.key_ptr.*);
        try out.append(allocator, '=');
        switch (entry.value_ptr.*) {
            .string => |s| try out.appendSlice(allocator, s),
            .integer => |n| {
                var num_buf: [32]u8 = undefined;
                try out.appendSlice(allocator, std.fmt.bufPrint(&num_buf, "{d}", .{n}) catch "");
            },
            .float => |f| {
                var num_buf: [64]u8 = undefined;
                try out.appendSlice(allocator, std.fmt.bufPrint(&num_buf, "{d}", .{f}) catch "");
            },
            .bool => |b| try out.appendSlice(allocator, if (b) "true" else "false"),
            .null => try out.appendSlice(allocator, "null"),
            else => try out.appendSlice(allocator, "<json>"),
        }
    }
}

/// Deterministic fallback when the summarizer fails: preserves the required
/// headings and the most recent tail of the transcript.
fn fallbackTailSummary(allocator: std.mem.Allocator, transcript: []const u8, max_summary_chars: u32) ![]u8 {
    const header =
        "## Goal\n[Summarizer unavailable - deterministic fallback]\n\n" ++
        "## Constraints & Preferences\n- (none)\n\n" ++
        "## Progress\n- Raw transcript tail preserved below.\n\n" ++
        "## Key Decisions\n- (none)\n\n" ++
        "## Next Steps\n- (none)\n\n" ++
        "## Critical Context\n";
    const budget = if (max_summary_chars > header.len) max_summary_chars - @as(u32, @intCast(header.len)) else 0;
    const tail_slice = if (transcript.len > budget) transcript[transcript.len - budget ..] else transcript;
    var tail_start: usize = 0;
    if (transcript.len > budget) {
        while (tail_start < tail_slice.len and (tail_slice[tail_start] & 0xC0) == 0x80) tail_start += 1;
    }
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ header, tail_slice[tail_start..] });
}

/// Structured summarizer with one retry; returns null when both attempts fail.
fn summarizeStructured(
    allocator: std.mem.Allocator,
    provider: Provider,
    model_name: []const u8,
    transcript: []const u8,
    config: CompactionConfig,
    redactor: ?*redaction.Redactor,
) !?[]u8 {
    const summarizer_user = try std.fmt.allocPrint(allocator, "{s}\n\n{s}", .{ SUMMARY_PROMPT, transcript });
    defer allocator.free(summarizer_user);

    var attempt: usize = 0;
    while (attempt < 2) : (attempt += 1) {
        var summary_messages: [2]ChatMessage = .{
            .{ .role = .system, .content = SUMMARY_SYSTEM_PROMPT },
            .{ .role = .user, .content = summarizer_user },
        };

        var summary_arena = std.heap.ArenaAllocator.init(allocator);
        defer summary_arena.deinit();
        const messages_slice: []ChatMessage = if (redactor) |r|
            try Agent.redactMessagesForProvider(summary_arena.allocator(), summary_messages[0..2], r)
        else
            summary_messages[0..2];

        const summary_resp = provider.chat(
            allocator,
            .{
                .messages = messages_slice,
                .model = model_name,
                .temperature = 0.2,
                .tools = null,
            },
            model_name,
            0.2,
        ) catch continue;

        defer {
            if (summary_resp.content) |c| {
                if (c.len > 0) allocator.free(c);
            }
            for (summary_resp.tool_calls) |tc| {
                if (tc.id.len > 0) allocator.free(tc.id);
                if (tc.name.len > 0) allocator.free(tc.name);
                if (tc.arguments.len > 0) allocator.free(tc.arguments);
            }
            if (summary_resp.tool_calls.len > 0) allocator.free(summary_resp.tool_calls);
            if (summary_resp.provider.len > 0) allocator.free(summary_resp.provider);
            if (summary_resp.model.len > 0) allocator.free(summary_resp.model);
            if (summary_resp.reasoning_content) |rc| {
                if (rc.len > 0) allocator.free(rc);
            }
        }

        const raw_summary = std.mem.trim(u8, summary_resp.contentOrEmpty(), " \t\r\n");
        if (raw_summary.len == 0) continue;
        const max_len = @min(raw_summary.len, config.max_summary_chars);
        return try allocator.dupe(u8, util.truncateUtf8(raw_summary, max_len));
    }
    return null;
}

/// Summarize a slice of history messages via the LLM provider.
/// Returns an owned summary string. Falls back to tail-preserving truncation on error.
fn summarizeSlice(
    allocator: std.mem.Allocator,
    provider: Provider,
    model_name: []const u8,
    history_items: []const OwnedMessage,
    start: usize,
    end: usize,
    config: CompactionConfig,
    redactor: ?*redaction.Redactor,
) ![]u8 {
    const transcript = try buildCompactionTranscript(allocator, history_items, start, end, config.max_source_chars, redactor);
    defer allocator.free(transcript);

    if (try summarizeStructured(allocator, provider, model_name, transcript, config, redactor)) |summary| {
        return summary;
    }
    return try fallbackTailSummary(allocator, transcript, config.max_summary_chars);
}

const HeadingInfo = struct {
    level: u8,
    text: []const u8,
};

fn parseHeadingLine(line: []const u8) ?HeadingInfo {
    const trimmed_left = std.mem.trimStart(u8, line, " \t");
    if (trimmed_left.len < 4) return null;

    var level: u8 = 0;
    var idx: usize = 0;
    while (idx < trimmed_left.len and trimmed_left[idx] == '#') : (idx += 1) {
        level += 1;
    }
    if (level < 2 or level > 3) return null;
    if (idx >= trimmed_left.len) return null;
    if (trimmed_left[idx] != ' ' and trimmed_left[idx] != '\t') return null;
    const heading_text = std.mem.trim(u8, trimmed_left[idx + 1 ..], " \t");
    if (heading_text.len == 0) return null;
    return .{
        .level = level,
        .text = heading_text,
    };
}

fn appendSectionLine(
    allocator: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    has_any: *bool,
    line: []const u8,
) !void {
    if (has_any.*) {
        try out.append(allocator, '\n');
    }
    try out.appendSlice(allocator, line);
    has_any.* = true;
}

fn extractNamedSection(
    allocator: std.mem.Allocator,
    content: []const u8,
    section_name: []const u8,
) !?[]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);

    var in_section = false;
    var section_level: u8 = 0;
    var in_code_block = false;
    var has_any = false;

    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        const left_trimmed = std.mem.trimStart(u8, line, " \t");
        if (std.mem.startsWith(u8, left_trimmed, "```")) {
            in_code_block = !in_code_block;
            if (in_section) {
                try appendSectionLine(allocator, &out, &has_any, line);
            }
            continue;
        }

        if (!in_code_block) {
            if (parseHeadingLine(line)) |heading| {
                if (!in_section) {
                    if (std.ascii.eqlIgnoreCase(heading.text, section_name)) {
                        in_section = true;
                        section_level = heading.level;
                        try appendSectionLine(allocator, &out, &has_any, line);
                        continue;
                    }
                } else {
                    if (heading.level <= section_level) {
                        break;
                    }
                    try appendSectionLine(allocator, &out, &has_any, line);
                    continue;
                }
            }
        }

        if (in_section) {
            try appendSectionLine(allocator, &out, &has_any, line);
        }
    }

    if (out.items.len == 0) {
        out.deinit(allocator);
        return null;
    }

    const raw = try out.toOwnedSlice(allocator);
    errdefer allocator.free(raw);

    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) {
        allocator.free(raw);
        return null;
    }
    if (trimmed.len == raw.len) return raw;

    const duped = try allocator.dupe(u8, trimmed);
    allocator.free(raw);
    return duped;
}

fn extractSections(
    allocator: std.mem.Allocator,
    content: []const u8,
    section_names: []const []const u8,
) ![]u8 {
    var combined: std.ArrayListUnmanaged(u8) = .empty;
    errdefer combined.deinit(allocator);

    for (section_names) |section_name| {
        const maybe_section = try extractNamedSection(allocator, content, section_name);
        if (maybe_section) |section| {
            defer allocator.free(section);
            if (combined.items.len > 0) {
                try combined.appendSlice(allocator, "\n\n");
            }
            try combined.appendSlice(allocator, section);
        }
    }

    return try combined.toOwnedSlice(allocator);
}

fn openWorkspaceAgentsFileGuarded(
    allocator: std.mem.Allocator,
    workspace_dir: []const u8,
) ?std_compat.fs.File {
    const workspace_root = fs_compat.realpathAllocPath(allocator, workspace_dir) catch return null;
    defer allocator.free(workspace_root);

    const agents_candidate = std_compat.fs.path.join(allocator, &.{ workspace_root, "AGENTS.md" }) catch return null;
    defer allocator.free(agents_candidate);

    const agents_canonical = fs_compat.realpathAllocPath(allocator, agents_candidate) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return null,
    };
    defer allocator.free(agents_canonical);

    if (!pathStartsWith(agents_canonical, workspace_root)) return null;
    return std_compat.fs.openFileAbsolute(agents_canonical, .{}) catch null;
}

fn readWorkspaceContextForSummary(
    allocator: std.mem.Allocator,
    workspace_dir: ?[]const u8,
    bootstrap_provider: ?BootstrapProvider,
) ![]u8 {
    // Try bootstrap provider first when available.
    if (bootstrap_provider) |bp| {
        const bp_content = bp.load_excerpt(allocator, "AGENTS.md", MAX_AGENTS_FILE_BYTES) catch null;
        if (bp_content) |content| {
            defer allocator.free(content);
            const sections = try extractSections(allocator, content, &.{ "Session Startup", "Red Lines" });
            defer allocator.free(sections);
            if (sections.len == 0) return try allocator.dupe(u8, "");

            const safe_content = if (sections.len > MAX_WORKSPACE_CONTEXT_CHARS)
                try std.fmt.allocPrint(allocator, "{s}\n...[truncated]...", .{util.truncateUtf8(sections, MAX_WORKSPACE_CONTEXT_CHARS)})
            else
                try allocator.dupe(u8, sections);
            defer allocator.free(safe_content);

            return try std.fmt.allocPrint(
                allocator,
                "\n\n<workspace-critical-rules>\n{s}\n</workspace-critical-rules>",
                .{safe_content},
            );
        }
        return try allocator.dupe(u8, "");
    }

    // Fallback: direct file read.
    const dir = workspace_dir orelse return try allocator.dupe(u8, "");
    const file = openWorkspaceAgentsFileGuarded(allocator, dir) orelse return try allocator.dupe(u8, "");
    defer file.close();

    const content = file.readToEndAlloc(allocator, MAX_AGENTS_FILE_BYTES) catch return try allocator.dupe(u8, "");
    defer allocator.free(content);

    const sections = try extractSections(allocator, content, &.{ "Session Startup", "Red Lines" });
    defer allocator.free(sections);
    if (sections.len == 0) return try allocator.dupe(u8, "");

    const safe_content = if (sections.len > MAX_WORKSPACE_CONTEXT_CHARS)
        try std.fmt.allocPrint(allocator, "{s}\n...[truncated]...", .{util.truncateUtf8(sections, MAX_WORKSPACE_CONTEXT_CHARS)})
    else
        try allocator.dupe(u8, sections);
    defer allocator.free(safe_content);

    return try std.fmt.allocPrint(
        allocator,
        "\n\n<workspace-critical-rules>\n{s}\n</workspace-critical-rules>",
        .{safe_content},
    );
}

// ═══════════════════════════════════════════════════════════════════════════
// Tests
// ═══════════════════════════════════════════════════════════════════════════

const observability = @import("../observability.zig");
const ToolSpec = providers.ToolSpec;

fn makeTestAgent(allocator: std.mem.Allocator) !Agent {
    var noop = observability.NoopObserver{};
    return Agent{
        .allocator = allocator,
        .provider = undefined,
        .tools = &.{},
        .tool_specs = try allocator.alloc(ToolSpec, 0),
        .mem = null,
        .observer = noop.observer(),
        .model_name = "test-model",
        .temperature = 0.7,
        .workspace_dir = "/tmp",
        .max_tool_iterations = 10,
        .max_history_messages = 50,
        .auto_save = false,
        .history = .empty,
        .total_tokens = 0,
        .has_system_prompt = false,
    };
}

test "tokenEstimate empty history" {
    const allocator = std.testing.allocator;
    var agent = try makeTestAgent(allocator);
    defer agent.deinit();

    // Empty history: (0 + 3) / 4 = 0
    try std.testing.expectEqual(@as(u64, 0), tokenEstimate(agent.history.items));
}

test "tokenEstimate with messages" {
    const allocator = std.testing.allocator;
    var agent = try makeTestAgent(allocator);
    defer agent.deinit();

    // Add messages with known content lengths
    // "hello" = 5 chars, "world" = 5 chars => total 10 chars => (10 + 3) / 4 = 3
    try agent.history.append(allocator, .{
        .role = .user,
        .content = try allocator.dupe(u8, "hello"),
    });
    try agent.history.append(allocator, .{
        .role = .assistant,
        .content = try allocator.dupe(u8, "world"),
    });

    try std.testing.expectEqual(@as(u64, 3), tokenEstimate(agent.history.items));
}

test "tokenEstimate counts tool-call and tool-result metadata" {
    const allocator = std.testing.allocator;
    var agent = try makeTestAgent(allocator);
    defer agent.deinit();

    const calls = [_]providers.ToolCall{
        .{
            .id = try allocator.dupe(u8, "call_1"),
            .name = try allocator.dupe(u8, "read"),
            .arguments = try allocator.dupe(u8, "{\"path\":\"a\"}"),
        },
    };
    try agent.history.append(allocator, .{
        .role = .assistant,
        .content = try allocator.dupe(u8, "abcd"),
        .tool_calls = try allocator.dupe(providers.ToolCall, &calls),
    });
    try agent.history.append(allocator, .{
        .role = .tool,
        .content = try allocator.dupe(u8, "xy"),
        .tool_call_id = try allocator.dupe(u8, "call_1"),
        .name = try allocator.dupe(u8, "read"),
    });

    // 4 + 2 + (6+4+14) + (6+4) = 40 chars => (40 + 3) / 4 = 10
    try std.testing.expectEqual(@as(u64, 10), tokenEstimate(agent.history.items));
}

test "tokenEstimate heuristic accuracy" {
    const allocator = std.testing.allocator;
    var agent = try makeTestAgent(allocator);
    defer agent.deinit();

    // 400 chars should estimate ~100 tokens
    const content = try allocator.alloc(u8, 400);
    defer allocator.free(content);
    @memset(content, 'a');

    try agent.history.append(allocator, .{
        .role = .user,
        .content = try allocator.dupe(u8, content),
    });

    // (400 + 3) / 4 = 100
    try std.testing.expectEqual(@as(u64, 100), tokenEstimate(agent.history.items));
}

test "autoCompactHistory no-op below count and token thresholds" {
    const allocator = std.testing.allocator;
    var agent = try makeTestAgent(allocator);
    defer agent.deinit();

    // Add a few small messages — well below both thresholds
    try agent.history.append(allocator, .{
        .role = .system,
        .content = try allocator.dupe(u8, "system"),
    });
    try agent.history.append(allocator, .{
        .role = .user,
        .content = try allocator.dupe(u8, "hello"),
    });

    const compacted = try autoCompactHistory(allocator, &agent.history, agent.provider, agent.model_name, .{
        .token_limit = DEFAULT_TOKEN_LIMIT,
    }, null);
    try std.testing.expect(!compacted);
    try std.testing.expectEqual(@as(usize, 2), agent.history.items.len);
}

test "autoCompactHistory does not orphan leading tool result" {
    const SummarizingProvider = struct {
        const Self = @This();

        calls: usize = 0,

        fn chatWithSystem(_: *anyopaque, allocator: std.mem.Allocator, _: ?[]const u8, _: []const u8, _: []const u8, _: f64) anyerror![]const u8 {
            return allocator.dupe(u8, "");
        }

        fn chat(ptr: *anyopaque, allocator: std.mem.Allocator, _: providers.ChatRequest, _: []const u8, _: f64) anyerror!providers.ChatResponse {
            const self: *Self = @ptrCast(@alignCast(ptr));
            self.calls += 1;
            return .{
                .content = try allocator.dupe(u8, "auto summary"),
            };
        }

        fn supportsNativeTools(_: *anyopaque) bool {
            return false;
        }

        fn getName(_: *anyopaque) []const u8 {
            return "summarizing-test-provider";
        }

        fn deinit(_: *anyopaque) void {}
    };

    const provider_vtable = Provider.VTable{
        .chatWithSystem = SummarizingProvider.chatWithSystem,
        .chat = SummarizingProvider.chat,
        .supportsNativeTools = SummarizingProvider.supportsNativeTools,
        .getName = SummarizingProvider.getName,
        .deinit = SummarizingProvider.deinit,
    };

    const allocator = std.testing.allocator;
    var provider_state = SummarizingProvider{};
    const provider = Provider{
        .ptr = @ptrCast(&provider_state),
        .vtable = &provider_vtable,
    };
    var agent = try makeTestAgent(allocator);
    agent.provider = provider;
    defer agent.deinit();

    try agent.history.append(allocator, .{
        .role = .system,
        .content = try allocator.dupe(u8, "system prompt"),
    });
    for (0..7) |i| {
        try agent.history.append(allocator, .{
            .role = .user,
            .content = try std.fmt.allocPrint(allocator, "filler-{d}", .{i}),
        });
    }
    try agent.history.append(allocator, .{
        .role = .assistant,
        .content = try allocator.dupe(u8, "assistant tool-call"),
    });
    try agent.history.append(allocator, .{
        .role = .tool,
        .content = try allocator.dupe(u8, "tool result"),
    });
    try agent.history.append(allocator, .{
        .role = .user,
        .content = try allocator.dupe(u8, "after tool"),
    });
    try agent.history.append(allocator, .{
        .role = .assistant,
        .content = try allocator.dupe(u8, "final reply"),
    });
    try agent.history.append(allocator, .{
        .role = .user,
        .content = try allocator.dupe(u8, "next prompt"),
    });

    const compacted = try autoCompactHistory(allocator, &agent.history, provider, agent.model_name, .{
        .keep_recent = 4,
        .max_history_messages = 4,
        .workspace_dir = null,
    }, null);

    try std.testing.expect(compacted);
    try std.testing.expectEqual(@as(usize, 1), provider_state.calls);
    try std.testing.expectEqual(@as(usize, 7), agent.history.items.len);
    try std.testing.expect(agent.history.items[0].role == .system);
    try std.testing.expect(agent.history.items[1].role == .assistant);
    try std.testing.expect(std.mem.indexOf(u8, agent.history.items[1].content, "[Compaction summary]") != null);
    try std.testing.expect(std.mem.indexOf(u8, agent.history.items[1].content, "auto summary") != null);
    try std.testing.expect(agent.history.items[2].role == .assistant);
    try std.testing.expectEqualStrings("assistant tool-call", agent.history.items[2].content);
    try std.testing.expect(agent.history.items[3].role == .tool);
    try std.testing.expectEqualStrings("tool result", agent.history.items[3].content);
    try std.testing.expectEqualStrings("next prompt", agent.history.items[6].content);
}

test "DEFAULT_TOKEN_LIMIT constant" {
    try std.testing.expectEqual(config_types.DEFAULT_AGENT_TOKEN_LIMIT, DEFAULT_TOKEN_LIMIT);
}

test "forceCompressHistory keeps system + last 4 messages" {
    const allocator = std.testing.allocator;
    var agent = try makeTestAgent(allocator);
    defer agent.deinit();

    // Add system prompt + 8 messages
    try agent.history.append(allocator, .{
        .role = .system,
        .content = try allocator.dupe(u8, "system prompt"),
    });
    for (0..8) |i| {
        try agent.history.append(allocator, .{
            .role = .user,
            .content = try std.fmt.allocPrint(allocator, "msg-{d}", .{i}),
        });
    }
    try std.testing.expectEqual(@as(usize, 9), agent.history.items.len);

    const compressed = forceCompressHistory(allocator, &agent.history);
    try std.testing.expect(compressed);

    // Should keep system + last 4
    try std.testing.expectEqual(@as(usize, 5), agent.history.items.len);
    try std.testing.expect(agent.history.items[0].role == .system);
    try std.testing.expectEqualStrings("system prompt", agent.history.items[0].content);
    try std.testing.expectEqualStrings("msg-4", agent.history.items[1].content);
    try std.testing.expectEqualStrings("msg-7", agent.history.items[4].content);
}

test "forceCompressHistory does not orphan leading tool result" {
    const allocator = std.testing.allocator;
    var agent = try makeTestAgent(allocator);
    defer agent.deinit();

    try agent.history.append(allocator, .{
        .role = .system,
        .content = try allocator.dupe(u8, "system prompt"),
    });
    for (0..7) |i| {
        try agent.history.append(allocator, .{
            .role = .user,
            .content = try std.fmt.allocPrint(allocator, "filler-{d}", .{i}),
        });
    }
    try agent.history.append(allocator, .{
        .role = .assistant,
        .content = try allocator.dupe(u8, "assistant tool-call"),
    });
    try agent.history.append(allocator, .{
        .role = .tool,
        .content = try allocator.dupe(u8, "tool result"),
    });
    try agent.history.append(allocator, .{
        .role = .user,
        .content = try allocator.dupe(u8, "after tool"),
    });
    try agent.history.append(allocator, .{
        .role = .assistant,
        .content = try allocator.dupe(u8, "final reply"),
    });
    try agent.history.append(allocator, .{
        .role = .user,
        .content = try allocator.dupe(u8, "next prompt"),
    });

    const compressed = forceCompressHistory(allocator, &agent.history);
    try std.testing.expect(compressed);

    try std.testing.expectEqual(@as(usize, 6), agent.history.items.len);
    try std.testing.expect(agent.history.items[0].role == .system);
    try std.testing.expect(agent.history.items[1].role == .assistant);
    try std.testing.expectEqualStrings("assistant tool-call", agent.history.items[1].content);
    try std.testing.expect(agent.history.items[2].role == .tool);
    try std.testing.expectEqualStrings("tool result", agent.history.items[2].content);
    try std.testing.expectEqualStrings("next prompt", agent.history.items[5].content);
}

test "trimHistory does not orphan leading tool result" {
    const allocator = std.testing.allocator;
    var agent = try makeTestAgent(allocator);
    defer agent.deinit();

    try agent.history.append(allocator, .{
        .role = .system,
        .content = try allocator.dupe(u8, "system prompt"),
    });
    for (0..7) |i| {
        try agent.history.append(allocator, .{
            .role = .user,
            .content = try std.fmt.allocPrint(allocator, "filler-{d}", .{i}),
        });
    }
    try agent.history.append(allocator, .{
        .role = .assistant,
        .content = try allocator.dupe(u8, "assistant tool-call"),
    });
    try agent.history.append(allocator, .{
        .role = .tool,
        .content = try allocator.dupe(u8, "tool result"),
    });
    try agent.history.append(allocator, .{
        .role = .user,
        .content = try allocator.dupe(u8, "after tool"),
    });
    try agent.history.append(allocator, .{
        .role = .assistant,
        .content = try allocator.dupe(u8, "final reply"),
    });
    try agent.history.append(allocator, .{
        .role = .user,
        .content = try allocator.dupe(u8, "next prompt"),
    });

    trimHistory(allocator, &agent.history, 4);

    try std.testing.expectEqual(@as(usize, 6), agent.history.items.len);
    try std.testing.expect(agent.history.items[0].role == .system);
    try std.testing.expect(agent.history.items[1].role == .assistant);
    try std.testing.expectEqualStrings("assistant tool-call", agent.history.items[1].content);
    try std.testing.expect(agent.history.items[2].role == .tool);
    try std.testing.expectEqualStrings("tool result", agent.history.items[2].content);
}

test "forceCompressHistory without system prompt" {
    const allocator = std.testing.allocator;
    var agent = try makeTestAgent(allocator);
    defer agent.deinit();

    // Add 8 messages (no system prompt)
    for (0..8) |i| {
        try agent.history.append(allocator, .{
            .role = .user,
            .content = try std.fmt.allocPrint(allocator, "msg-{d}", .{i}),
        });
    }

    const compressed = forceCompressHistory(allocator, &agent.history);
    try std.testing.expect(compressed);

    // Should keep last 4
    try std.testing.expectEqual(@as(usize, 4), agent.history.items.len);
    try std.testing.expectEqualStrings("msg-4", agent.history.items[0].content);
    try std.testing.expectEqualStrings("msg-7", agent.history.items[3].content);
}

test "forceCompressHistory no-op when history is small" {
    const allocator = std.testing.allocator;
    var agent = try makeTestAgent(allocator);
    defer agent.deinit();

    try agent.history.append(allocator, .{
        .role = .system,
        .content = try allocator.dupe(u8, "sys"),
    });
    try agent.history.append(allocator, .{
        .role = .user,
        .content = try allocator.dupe(u8, "hello"),
    });

    const compressed = forceCompressHistory(allocator, &agent.history);
    try std.testing.expect(!compressed);
    try std.testing.expectEqual(@as(usize, 2), agent.history.items.len);
}

test "CONTEXT_RECOVERY constants" {
    try std.testing.expectEqual(@as(usize, 6), CONTEXT_RECOVERY_MIN_HISTORY);
    try std.testing.expectEqual(@as(usize, 4), CONTEXT_RECOVERY_KEEP);
}

test "extractSections captures Session Startup and Red Lines, ignoring code fences" {
    const content =
        \\## Intro
        \\hello
        \\
        \\```md
        \\## Session Startup
        \\this must be ignored
        \\```
        \\
        \\## Session Startup
        \\- read SOUL.md
        \\
        \\### Nested detail
        \\- keep this too
        \\
        \\## Red Lines
        \\- do not leak secrets
        \\
        \\## Other
        \\ignored
    ;

    const sections = try extractSections(std.testing.allocator, content, &.{ "Session Startup", "Red Lines" });
    defer std.testing.allocator.free(sections);

    try std.testing.expect(std.mem.indexOf(u8, sections, "## Session Startup") != null);
    try std.testing.expect(std.mem.indexOf(u8, sections, "### Nested detail") != null);
    try std.testing.expect(std.mem.indexOf(u8, sections, "## Red Lines") != null);
    try std.testing.expect(std.mem.indexOf(u8, sections, "this must be ignored") == null);
}

test "readWorkspaceContextForSummary wraps AGENTS critical sections" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        const f = try @import("compat").fs.Dir.wrap(tmp.dir).createFile("AGENTS.md", .{});
        defer f.close();
        try f.writeAll(
            \\## Session Startup
            \\- read AGENTS.md
            \\- read SOUL.md
            \\
            \\## Red Lines
            \\- never leak tokens
        );
    }

    const workspace = try @import("compat").fs.Dir.wrap(tmp.dir).realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(workspace);

    const context = try readWorkspaceContextForSummary(std.testing.allocator, workspace, null);
    defer std.testing.allocator.free(context);

    try std.testing.expect(std.mem.indexOf(u8, context, "<workspace-critical-rules>") != null);
    try std.testing.expect(std.mem.indexOf(u8, context, "Session Startup") != null);
    try std.testing.expect(std.mem.indexOf(u8, context, "Red Lines") != null);
}

test "readWorkspaceContextForSummary returns empty when AGENTS missing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const workspace = try @import("compat").fs.Dir.wrap(tmp.dir).realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(workspace);

    const context = try readWorkspaceContextForSummary(std.testing.allocator, workspace, null);
    defer std.testing.allocator.free(context);

    try std.testing.expectEqual(@as(usize, 0), context.len);
}

test "readWorkspaceContextForSummary blocks AGENTS symlink escape" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;

    var ws_tmp = std.testing.tmpDir(.{});
    defer ws_tmp.cleanup();
    var outside_tmp = std.testing.tmpDir(.{});
    defer outside_tmp.cleanup();

    try @import("compat").fs.Dir.wrap(outside_tmp.dir).writeFile(.{
        .sub_path = "outside-agents.md",
        .data =
        \\## Session Startup
        \\- outside
        \\
        \\## Red Lines
        \\- outside
        ,
    });

    const outside_path = try @import("compat").fs.Dir.wrap(outside_tmp.dir).realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(outside_path);
    const outside_agents = try std_compat.fs.path.join(std.testing.allocator, &.{ outside_path, "outside-agents.md" });
    defer std.testing.allocator.free(outside_agents);

    try @import("compat").fs.Dir.wrap(ws_tmp.dir).symLink(outside_agents, "AGENTS.md", .{});

    const workspace = try @import("compat").fs.Dir.wrap(ws_tmp.dir).realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(workspace);

    const context = try readWorkspaceContextForSummary(std.testing.allocator, workspace, null);
    defer std.testing.allocator.free(context);

    try std.testing.expectEqual(@as(usize, 0), context.len);
}

test "buildCompactionTranscript keeps UTF-8 valid when truncating long message content" {
    const allocator = std.testing.allocator;
    const prefix = try allocator.alloc(u8, 1999);
    defer allocator.free(prefix);
    @memset(prefix, 'a');

    // Regression: the 2000-byte per-message cap must not split the emoji below.
    const content = try std.fmt.allocPrint(allocator, "{s}\xf0\x9f\x98\x80tail", .{prefix});
    defer allocator.free(content);

    const history = [_]OwnedMessage{
        .{ .role = .user, .content = content },
    };

    const transcript = try buildCompactionTranscript(allocator, &history, 0, history.len, 8_192, null);
    defer allocator.free(transcript);

    try std.testing.expect(std.unicode.utf8ValidateSlice(transcript));
    try std.testing.expect(std.mem.indexOf(u8, transcript, "tail") == null);
}

// Compaction-level redaction coverage. `summarizeSlice` is a separate
// `provider.chat` site, so this test guards against accidental regression.
test "autoCompactHistory redacts PII before sending to summarizer" {
    const SummaryCaptureProvider = struct {
        const Self = @This();
        captured_user: ?[]u8 = null,
        capture_alloc: std.mem.Allocator,

        fn chatWithSystem(_: *anyopaque, allocator: std.mem.Allocator, _: ?[]const u8, _: []const u8, _: []const u8, _: f64) anyerror![]const u8 {
            return allocator.dupe(u8, "");
        }

        fn chat(ptr: *anyopaque, allocator: std.mem.Allocator, request: providers.ChatRequest, _: []const u8, _: f64) anyerror!providers.ChatResponse {
            const self: *Self = @ptrCast(@alignCast(ptr));
            // Compaction summarizer call is system + user; capture the user
            // message — it embeds the transcript that may contain PII.
            for (request.messages) |msg| {
                if (msg.role == .user) {
                    if (self.captured_user) |old| self.capture_alloc.free(old);
                    self.captured_user = try self.capture_alloc.dupe(u8, msg.content);
                }
            }
            return .{
                .content = try allocator.dupe(u8, "auto summary"),
            };
        }

        fn supportsNativeTools(_: *anyopaque) bool {
            return false;
        }

        fn getName(_: *anyopaque) []const u8 {
            return "compaction-redact-capture";
        }

        fn deinit(_: *anyopaque) void {}
    };

    const provider_vtable = Provider.VTable{
        .chatWithSystem = SummaryCaptureProvider.chatWithSystem,
        .chat = SummaryCaptureProvider.chat,
        .supportsNativeTools = SummaryCaptureProvider.supportsNativeTools,
        .getName = SummaryCaptureProvider.getName,
        .deinit = SummaryCaptureProvider.deinit,
    };

    const allocator = std.testing.allocator;
    var provider_state = SummaryCaptureProvider{ .capture_alloc = allocator };
    defer if (provider_state.captured_user) |c| allocator.free(c);
    const provider = Provider{
        .ptr = @ptrCast(&provider_state),
        .vtable = &provider_vtable,
    };

    var redactor = redaction.Redactor.init(allocator, .{});
    defer redactor.deinit();

    var agent = try makeTestAgent(allocator);
    agent.provider = provider;
    defer agent.deinit();

    // History needs to exceed `max_history_messages = 4` to trigger compaction.
    try agent.history.append(allocator, .{
        .role = .system,
        .content = try allocator.dupe(u8, "system prompt"),
    });
    // PII-bearing message in the OLD part (will be summarized).
    try agent.history.append(allocator, .{
        .role = .user,
        .content = try allocator.dupe(u8, "contact me at user@example.com please"),
    });
    for (0..6) |i| {
        try agent.history.append(allocator, .{
            .role = .user,
            .content = try std.fmt.allocPrint(allocator, "filler-{d}", .{i}),
        });
    }

    const compacted = try autoCompactHistory(allocator, &agent.history, provider, agent.model_name, .{
        .keep_recent = 2,
        .max_history_messages = 4,
        .workspace_dir = null,
    }, &redactor);

    try std.testing.expect(compacted);
    try std.testing.expect(provider_state.captured_user != null);
    const captured = provider_state.captured_user.?;
    // Regression guard: raw email must not have reached the summarizer prompt.
    try std.testing.expect(std.mem.indexOf(u8, captured, "user@example.com") == null);
    try std.testing.expect(std.mem.indexOf(u8, captured, "[EMAIL_1]") != null);
}

test "summarizeSlice fallback uses redacted transcript" {
    const FailingSummaryProvider = struct {
        fn chatWithSystem(_: *anyopaque, allocator: std.mem.Allocator, _: ?[]const u8, _: []const u8, _: []const u8, _: f64) anyerror![]const u8 {
            return allocator.dupe(u8, "");
        }

        fn chat(_: *anyopaque, _: std.mem.Allocator, _: providers.ChatRequest, _: []const u8, _: f64) anyerror!providers.ChatResponse {
            return error.SummaryUnavailable;
        }

        fn supportsNativeTools(_: *anyopaque) bool {
            return false;
        }

        fn getName(_: *anyopaque) []const u8 {
            return "failing-summary";
        }

        fn deinit(_: *anyopaque) void {}
    };

    const provider_vtable = Provider.VTable{
        .chatWithSystem = FailingSummaryProvider.chatWithSystem,
        .chat = FailingSummaryProvider.chat,
        .supportsNativeTools = FailingSummaryProvider.supportsNativeTools,
        .getName = FailingSummaryProvider.getName,
        .deinit = FailingSummaryProvider.deinit,
    };

    const allocator = std.testing.allocator;
    var provider_state: u8 = 0;
    const provider = Provider{
        .ptr = @ptrCast(&provider_state),
        .vtable = &provider_vtable,
    };

    var redactor = redaction.Redactor.init(allocator, .{});
    defer redactor.deinit();

    const history = [_]OwnedMessage{
        .{ .role = .user, .content = "contact user@example.com before fallback" },
    };

    const summary = try summarizeSlice(allocator, provider, "test-model", &history, 0, history.len, .{
        .max_source_chars = 4_096,
        .max_summary_chars = 512,
    }, &redactor);
    defer allocator.free(summary);

    try std.testing.expect(std.mem.indexOf(u8, summary, "user@example.com") == null);
    try std.testing.expect(std.mem.indexOf(u8, summary, "[EMAIL_1]") != null);
}

test "compaction: selectCut never splits tool call and result" {
    const allocator = std.testing.allocator;
    var history: std.ArrayListUnmanaged(OwnedMessage) = .empty;
    defer {
        for (history.items) |*m| m.deinit(allocator);
        history.deinit(allocator);
    }
    try history.append(allocator, .{ .role = .system, .content = try allocator.dupe(u8, "sys") });
    try history.append(allocator, .{ .role = .user, .content = try allocator.dupe(u8, "old question") });
    try history.append(allocator, .{ .role = .assistant, .content = try allocator.dupe(u8, "old answer") });
    // Assistant tool call followed by a large tool result that exceeds the keep budget.
    const calls = [_]providers.ToolCall{.{
        .id = try allocator.dupe(u8, "call_1"),
        .name = try allocator.dupe(u8, "shell"),
        .arguments = try allocator.dupe(u8, "{\"cmd\":\"ls\"}"),
    }};
    try history.append(allocator, .{
        .role = .assistant,
        .content = try allocator.dupe(u8, ""),
        .tool_calls = try allocator.dupe(providers.ToolCall, &calls),
    });
    const big = try allocator.alloc(u8, 800);
    @memset(big, 'x');
    try history.append(allocator, .{ .role = .tool, .content = big, .tool_call_id = try allocator.dupe(u8, "call_1"), .name = try allocator.dupe(u8, "shell") });

    const cut = selectCut(history.items, 1, 50);
    try std.testing.expect(cut < history.items.len);
    try std.testing.expect(history.items[cut].role != .tool);
    // The kept tail must include both the assistant tool call and its result.
    var has_call = false;
    var has_result = false;
    for (history.items[cut..]) |msg| {
        if (msg.role == .assistant and msg.tool_calls.len > 0) has_call = true;
        if (msg.role == .tool) has_result = true;
    }
    try std.testing.expect(has_call and has_result);
}

test "compaction: summary prompt has required headings" {
    const headings = [_][]const u8{
        "## Goal",
        "## Constraints & Preferences",
        "## Progress",
        "## Key Decisions",
        "## Next Steps",
        "## Critical Context",
    };
    for (headings) |heading| {
        try std.testing.expect(std.mem.indexOf(u8, SUMMARY_PROMPT, heading) != null);
    }
}

test "compaction: failed summarizer preserves recent tail" {
    const FailingProvider = struct {
        fn chatWithSystem(_: *anyopaque, allocator: std.mem.Allocator, _: ?[]const u8, _: []const u8, _: []const u8, _: f64) anyerror![]const u8 {
            return allocator.dupe(u8, "");
        }
        fn chat(_: *anyopaque, _: std.mem.Allocator, _: providers.ChatRequest, _: []const u8, _: f64) anyerror!providers.ChatResponse {
            return error.SummaryUnavailable;
        }
        fn supportsNativeTools(_: *anyopaque) bool {
            return false;
        }
        fn getName(_: *anyopaque) []const u8 {
            return "failing-summary";
        }
        fn deinit(_: *anyopaque) void {}
    };
    const vtable = Provider.VTable{
        .chatWithSystem = FailingProvider.chatWithSystem,
        .chat = FailingProvider.chat,
        .supportsNativeTools = FailingProvider.supportsNativeTools,
        .getName = FailingProvider.getName,
        .deinit = FailingProvider.deinit,
    };
    const allocator = std.testing.allocator;
    var state: u8 = 0;
    const provider = Provider{ .ptr = @ptrCast(&state), .vtable = &vtable };

    var history: std.ArrayListUnmanaged(OwnedMessage) = .empty;
    defer {
        for (history.items) |*m| m.deinit(allocator);
        history.deinit(allocator);
    }
    try history.append(allocator, .{ .role = .system, .content = try allocator.dupe(u8, "sys") });
    try history.append(allocator, .{ .role = .user, .content = try allocator.dupe(u8, "early-question-marker") });
    try history.append(allocator, .{ .role = .assistant, .content = try allocator.dupe(u8, "answer-one") });
    try history.append(allocator, .{ .role = .user, .content = try allocator.dupe(u8, "recent-tail-marker /tmp/keep.txt") });
    try history.append(allocator, .{ .role = .assistant, .content = try allocator.dupe(u8, "latest reply") });

    const outcome = try compactHistory(allocator, &history, provider, "test-model", .{
        .max_summary_chars = 2_000,
        .max_source_chars = 4_000,
    }, null, 20, null);
    defer if (outcome.summary) |s| allocator.free(s);
    try std.testing.expect(outcome.compacted);
    try std.testing.expect(outcome.summary != null);
    // Fallback keeps all six headings and the tail of the dropped transcript.
    try std.testing.expect(std.mem.indexOf(u8, outcome.summary.?, "## Critical Context") != null);
    try std.testing.expect(std.mem.indexOf(u8, outcome.summary.?, "early-question-marker") != null);
    // Recent kept tail is intact after the summary.
    var kept_latest = false;
    var kept_recent = false;
    for (history.items) |msg| {
        if (msg.role == .assistant and std.mem.eql(u8, msg.content, "latest reply")) kept_latest = true;
        if (msg.role == .user and std.mem.indexOf(u8, msg.content, "recent-tail-marker") != null) kept_recent = true;
    }
    try std.testing.expect(kept_latest);
    try std.testing.expect(kept_recent);
}

test "estimate: uses newest assistant usage" {
    const allocator = std.testing.allocator;
    var history: std.ArrayListUnmanaged(OwnedMessage) = .empty;
    defer {
        for (history.items) |*m| m.deinit(allocator);
        history.deinit(allocator);
    }
    try history.append(allocator, .{ .role = .user, .content = try allocator.dupe(u8, "hello") });
    try history.append(allocator, .{
        .role = .assistant,
        .content = try allocator.dupe(u8, "hi"),
        .usage_prompt_tokens = 5_000,
    });
    // 400 chars after the measured anchor ~= 100 tokens; 5000 + 100 = 5100.
    const later = try allocator.alloc(u8, 400);
    @memset(later, 'a');
    try history.append(allocator, .{ .role = .user, .content = later });

    const estimate = estimateContextTokens(history.items, 0);
    try std.testing.expectEqual(@as(u64, 5_100), estimate);
    // Planned system delta is added on top.
    try std.testing.expectEqual(@as(u64, 5_200), estimateContextTokens(history.items, 100));
    // Without any measured usage the heuristic covers the whole history.
    const heuristic = estimateContextTokens(history.items[0..1], 0);
    try std.testing.expectEqual(@as(u64, 2), heuristic);
}

test "compaction: effectiveReserve scales down for small windows" {
    try std.testing.expectEqual(@as(u64, 16_384), effectiveReserve(128_000, DEFAULT_RESERVE_TOKENS));
    try std.testing.expectEqual(@as(u64, 2_000), effectiveReserve(10_000, DEFAULT_RESERVE_TOKENS));
}
