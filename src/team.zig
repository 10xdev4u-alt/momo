//! Team of agents / multi-node support (Phase 5).
//!
//! Everything in this module is compiled out of the default ReleaseSmall build
//! unless `-Denable_team=true` (tests always compile it). It provides:
//!   - durable node identity (`node_id`, `name`, `base_url`, `team_id`)
//!   - peer registry helpers and A2A cross-node delegation (`delegate_to_peer`)
//!   - a peer-qualified session namespace: `peer:<node>:agent:<agent>:<session>`
//!   - portable transcript export/import (`momo.session.v1`)
//!   - the shared memory namespace rule for team ids

const std = @import("std");
const std_compat = @import("compat");
const builtin = @import("builtin");
const build_options = @import("build_options");
const memory_mod = @import("memory/root.zig");
const http_util = @import("http_util.zig");
const config_mod = @import("config.zig");

pub const enabled = build_options.enable_team or builtin.is_test;
pub const SESSION_FORMAT = "momo.session.v1";
pub const NODE_DOC_SESSION = "__team_node__";
pub const NODE_DOC_KEY = "identity";

// ── Team config (kept out of Config so the flags-off build stays untouched) ──

pub const PeerConfig = struct {
    id: []const u8,
    url: []const u8,
    token: ?[]const u8 = null,
    agents: []const []const u8 = &.{},
};

pub const ServerConfig = struct {
    node_id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    base_url: ?[]const u8 = null,
    team_id: ?[]const u8 = null,
};

pub const TeamConfig = struct {
    server: ServerConfig = .{},
    peers: []const PeerConfig = &.{},

    pub fn deinit(self: *const TeamConfig, allocator: std.mem.Allocator) void {
        if (self.server.node_id) |v| allocator.free(v);
        if (self.server.name) |v| allocator.free(v);
        if (self.server.base_url) |v| allocator.free(v);
        if (self.server.team_id) |v| allocator.free(v);
        for (self.peers) |p| {
            allocator.free(p.id);
            allocator.free(p.url);
            if (p.token) |t| allocator.free(t);
            for (p.agents) |a| allocator.free(a);
            if (p.agents.len > 0) allocator.free(p.agents);
        }
        if (self.peers.len > 0) allocator.free(self.peers);
    }
};

/// Parse the `server` and `peers` sections of a config.json payload.
pub fn parseTeamConfigJson(allocator: std.mem.Allocator, content: []const u8) !TeamConfig {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, content, .{}) catch return error.InvalidConfig;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidConfig;
    const root_obj = parsed.value.object;

    var out = TeamConfig{};
    errdefer out.deinit(allocator);

    if (root_obj.get("server")) |sv| {
        if (sv == .object) {
            const o = sv.object;
            if (o.get("node_id")) |v| if (v == .string and v.string.len > 0) {
                out.server.node_id = try allocator.dupe(u8, v.string);
            };
            if (o.get("name")) |v| if (v == .string and v.string.len > 0) {
                out.server.name = try allocator.dupe(u8, v.string);
            };
            if (o.get("base_url")) |v| if (v == .string and v.string.len > 0) {
                out.server.base_url = try allocator.dupe(u8, v.string);
            };
            if (o.get("team_id")) |v| if (v == .string and v.string.len > 0) {
                out.server.team_id = try allocator.dupe(u8, v.string);
            };
        }
    }

    if (root_obj.get("peers")) |pv| {
        if (pv == .array) {
            var list: std.ArrayListUnmanaged(PeerConfig) = .empty;
            errdefer {
                for (list.items) |p| {
                    allocator.free(p.id);
                    allocator.free(p.url);
                    if (p.token) |t| allocator.free(t);
                    for (p.agents) |a| allocator.free(a);
                    if (p.agents.len > 0) allocator.free(p.agents);
                }
                list.deinit(allocator);
            }
            for (pv.array.items) |item| {
                if (item != .object) continue;
                const id_val = item.object.get("id") orelse continue;
                const url_val = item.object.get("url") orelse continue;
                if (id_val != .string or url_val != .string) continue;
                if (id_val.string.len == 0 or url_val.string.len == 0) continue;
                var peer = PeerConfig{
                    .id = try allocator.dupe(u8, id_val.string),
                    .url = try allocator.dupe(u8, url_val.string),
                };
                if (item.object.get("token")) |tv| {
                    if (tv == .string and tv.string.len > 0) peer.token = try allocator.dupe(u8, tv.string);
                }
                if (item.object.get("agents")) |av| {
                    if (av == .array) {
                        var agents: std.ArrayListUnmanaged([]const u8) = .empty;
                        errdefer {
                            for (agents.items) |a| allocator.free(a);
                            agents.deinit(allocator);
                        }
                        for (av.array.items) |a| {
                            if (a == .string) try agents.append(allocator, try allocator.dupe(u8, a.string));
                        }
                        peer.agents = try agents.toOwnedSlice(allocator);
                    }
                }
                try list.append(allocator, peer);
            }
            out.peers = try list.toOwnedSlice(allocator);
        }
    }
    return out;
}

/// Load the `server` / `peers` sections from the configured config.json.
pub fn loadTeamConfig(allocator: std.mem.Allocator, cfg: *const config_mod.Config) !TeamConfig {
    const file = std_compat.fs.openFileAbsolute(cfg.config_path, .{}) catch return TeamConfig{};
    defer file.close();
    const content = file.readToEndAlloc(allocator, 1024 * 1024) catch return TeamConfig{};
    defer allocator.free(content);
    return parseTeamConfigJson(allocator, content);
}

fn jsonString(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, s, .{});
}

fn appendJ(allocator: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), value: []const u8) !void {
    const q = try jsonString(allocator, value);
    defer allocator.free(q);
    try buf.appendSlice(allocator, q);
}

fn appendSeq(allocator: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), seq: anytype) !void {
    var tmp: [24]u8 = undefined;
    const text = std.fmt.bufPrint(&tmp, "{d}", .{seq}) catch return error.OutOfMemory;
    try buf.appendSlice(allocator, text);
}

/// Mint a UUIDv7-shaped id (48-bit unix ms + random bits), lowercase hex.
pub fn mintUuidV7(allocator: std.mem.Allocator) ![]u8 {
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

// ── Node identity ────────────────────────────────────────────────

pub const NodeIdentity = struct {
    node_id: []const u8,
    name: []const u8,
    base_url: []const u8,
    team_id: ?[]const u8 = null,

    pub fn deinit(self: NodeIdentity, allocator: std.mem.Allocator) void {
        allocator.free(self.node_id);
        allocator.free(self.name);
        allocator.free(self.base_url);
        if (self.team_id) |t| allocator.free(t);
    }
};

fn storedNodeId(allocator: std.mem.Allocator, store: ?memory_mod.SessionStore) ?[]u8 {
    const s = store orelse return null;
    const doc = s.getDocument(allocator, NODE_DOC_SESSION, NODE_DOC_KEY) catch return null;
    const raw = doc orelse return null;
    defer allocator.free(raw);
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, raw, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const v = parsed.value.object.get("node_id") orelse return null;
    if (v != .string or v.string.len == 0) return null;
    return allocator.dupe(u8, v.string) catch null;
}

fn persistNodeId(allocator: std.mem.Allocator, store: ?memory_mod.SessionStore, node_id: []const u8) void {
    const s = store orelse return;
    const sid = jsonString(allocator, node_id) catch return;
    defer allocator.free(sid);
    const doc = std.fmt.allocPrint(allocator, "{{\"node_id\":{s}}}", .{sid}) catch return;
    defer allocator.free(doc);
    s.setDocument(NODE_DOC_SESSION, NODE_DOC_KEY, doc) catch {};
}

/// Resolve this node's identity: config override → persisted id → freshly minted id.
pub fn loadOrCreateNodeIdentity(allocator: std.mem.Allocator, cfg: *const config_mod.Config, store: ?memory_mod.SessionStore) !NodeIdentity {
    var tc = try loadTeamConfig(allocator, cfg);
    defer tc.deinit(allocator);
    return loadOrCreateNodeIdentityWithServer(allocator, cfg, tc.server, store);
}

pub fn loadOrCreateNodeIdentityWithServer(allocator: std.mem.Allocator, cfg: *const config_mod.Config, server: ServerConfig, store: ?memory_mod.SessionStore) !NodeIdentity {
    const node_id = if (server.node_id) |configured|
        if (configured.len > 0) try allocator.dupe(u8, configured) else null
    else
        null;
    const resolved_id = node_id orelse blk: {
        if (storedNodeId(allocator, store)) |persisted| break :blk persisted;
        const minted = try mintUuidV7(allocator);
        persistNodeId(allocator, store, minted);
        break :blk minted;
    };
    errdefer allocator.free(resolved_id);

    const name = try allocator.dupe(u8, server.name orelse cfg.a2a.name);
    errdefer allocator.free(name);
    const base_url = try allocator.dupe(u8, server.base_url orelse cfg.a2a.url);
    errdefer allocator.free(base_url);
    const team_id: ?[]const u8 = if (server.team_id) |t|
        if (t.len > 0) try allocator.dupe(u8, t) else null
    else
        null;

    return .{
        .node_id = resolved_id,
        .name = name,
        .base_url = base_url,
        .team_id = team_id,
    };
}

/// Resolve just the node id (delegation metadata needs it per runtime).
pub fn resolveNodeId(allocator: std.mem.Allocator, cfg: *const config_mod.Config, store: ?memory_mod.SessionStore) ![]u8 {
    var tc = try loadTeamConfig(allocator, cfg);
    defer tc.deinit(allocator);
    if (tc.server.node_id) |configured| {
        if (configured.len > 0) return allocator.dupe(u8, configured);
    }
    if (storedNodeId(allocator, store)) |persisted| return persisted;
    const minted = try mintUuidV7(allocator);
    persistNodeId(allocator, store, minted);
    return minted;
}

pub fn nodeJson(allocator: std.mem.Allocator, cfg: *const config_mod.Config, identity: NodeIdentity) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(allocator);

    try buf.appendSlice(allocator, "{\"node_id\":");
    try appendJ(allocator, &buf, identity.node_id);
    try buf.appendSlice(allocator, ",\"name\":");
    try appendJ(allocator, &buf, identity.name);
    try buf.appendSlice(allocator, ",\"base_url\":");
    try appendJ(allocator, &buf, identity.base_url);
    if (identity.team_id) |tid| {
        try buf.appendSlice(allocator, ",\"team_id\":");
        try appendJ(allocator, &buf, tid);
    }

    // Capabilities: agents, models, channels.
    try buf.appendSlice(allocator, ",\"capabilities\":{\"agents\":[\"main\"");
    for (cfg.agents) |a| {
        try buf.appendSlice(allocator, ",");
        try appendJ(allocator, &buf, a.name);
    }
    try buf.appendSlice(allocator, "],\"models\":[");
    var first_model = true;
    if (cfg.default_model) |m| {
        try appendJ(allocator, &buf, m);
        first_model = false;
    }
    for (cfg.agents) |a| {
        if (!first_model) try buf.appendSlice(allocator, ",");
        try appendJ(allocator, &buf, a.model);
        first_model = false;
    }
    try buf.appendSlice(allocator, "],\"channels\":[");
    var first_channel = true;
    inline for (.{
        .{ "cli", build_options.enable_channel_cli },
        .{ "telegram", build_options.enable_channel_telegram },
        .{ "discord", build_options.enable_channel_discord },
        .{ "slack", build_options.enable_channel_slack },
        .{ "whatsapp", build_options.enable_channel_whatsapp },
        .{ "teams", build_options.enable_channel_teams },
        .{ "matrix", build_options.enable_channel_matrix },
        .{ "mattermost", build_options.enable_channel_mattermost },
        .{ "irc", build_options.enable_channel_irc },
        .{ "imessage", build_options.enable_channel_imessage },
        .{ "email", build_options.enable_channel_email },
        .{ "lark", build_options.enable_channel_lark },
        .{ "dingtalk", build_options.enable_channel_dingtalk },
        .{ "wechat", build_options.enable_channel_wechat },
        .{ "wecom", build_options.enable_channel_wecom },
        .{ "line", build_options.enable_channel_line },
        .{ "onebot", build_options.enable_channel_onebot },
        .{ "qq", build_options.enable_channel_qq },
        .{ "maixcam", build_options.enable_channel_maixcam },
        .{ "signal", build_options.enable_channel_signal },
        .{ "nostr", build_options.enable_channel_nostr },
        .{ "web", build_options.enable_channel_web },
        .{ "max", build_options.enable_channel_max },
    }) |entry| {
        if (entry[1]) {
            if (!first_channel) try buf.appendSlice(allocator, ",");
            try buf.appendSlice(allocator, "\"");
            try buf.appendSlice(allocator, entry[0]);
            try buf.appendSlice(allocator, "\"");
            first_channel = false;
        }
    }
    try buf.appendSlice(allocator, "]}}");
    return buf.toOwnedSlice(allocator);
}

pub fn peersJson(allocator: std.mem.Allocator, cfg: *const config_mod.Config) ![]u8 {
    var tc = try loadTeamConfig(allocator, cfg);
    defer tc.deinit(allocator);
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, "{\"peers\":[");
    for (tc.peers, 0..) |p, i| {
        if (i > 0) try buf.appendSlice(allocator, ",");
        try buf.appendSlice(allocator, "{\"id\":");
        try appendJ(allocator, &buf, p.id);
        try buf.appendSlice(allocator, ",\"url\":");
        try appendJ(allocator, &buf, p.url);
        try buf.appendSlice(allocator, ",\"has_token\":");
        try buf.appendSlice(allocator, if (p.token != null and p.token.?.len > 0) "true" else "false");
        try buf.appendSlice(allocator, ",\"agents\":[");
        for (p.agents, 0..) |a, ai| {
            if (ai > 0) try buf.appendSlice(allocator, ",");
            try appendJ(allocator, &buf, a);
        }
        try buf.appendSlice(allocator, "]}");
    }
    try buf.appendSlice(allocator, "]}");
    return buf.toOwnedSlice(allocator);
}

// ── Peer-qualified session keys ──────────────────────────────────

/// Inbound session key on the target node: `peer:<origin>:agent:<agent>:<session>`.
pub fn inboundPeerSessionKey(allocator: std.mem.Allocator, origin_node: []const u8, agent: ?[]const u8, session: []const u8) ![]u8 {
    const agent_id = if (agent) |a| if (a.len > 0) a else "main" else "main";
    return std.fmt.allocPrint(allocator, "peer:{s}:agent:{s}:{s}", .{ origin_node, agent_id, session });
}

/// The caller-side view of a remote session: `peer:<node>:agent:<agent>:<session>`.
pub fn remoteSessionKey(allocator: std.mem.Allocator, node_id: []const u8, agent: ?[]const u8, session: []const u8) ![]u8 {
    return inboundPeerSessionKey(allocator, node_id, agent, session);
}

/// Origin node of a peer-qualified session key, or null for local keys.
pub fn parseOriginNode(session_key: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, session_key, "peer:")) return null;
    const rest = session_key["peer:".len..];
    const end = std.mem.indexOfScalar(u8, rest, ':') orelse rest.len;
    if (end == 0) return null;
    return rest[0..end];
}

/// Agent id embedded in a peer-qualified session key (`...:agent:<agent>:...`).
pub fn parsePeerAgent(session_key: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, session_key, "peer:")) return null;
    const marker = ":agent:";
    const idx = std.mem.indexOf(u8, session_key, marker) orelse return null;
    const rest = session_key[idx + marker.len ..];
    const end = std.mem.indexOfScalar(u8, rest, ':') orelse rest.len;
    if (end == 0) return null;
    return rest[0..end];
}

/// Sender descriptor recorded on entries delivered by another node.
/// Returns null for local sessions (no sender block).
pub fn senderJsonForSession(allocator: std.mem.Allocator, session_key: ?[]const u8) ?[]u8 {
    const key = session_key orelse return null;
    const origin = parseOriginNode(key) orelse return null;
    const origin_json = jsonString(allocator, origin) catch return null;
    defer allocator.free(origin_json);
    return std.fmt.allocPrint(allocator, "{{\"kind\":\"agent\",\"node_id\":{s}}}", .{origin_json}) catch null;
}

// ── Portable session export / import ─────────────────────────────

pub fn exportSessionJson(allocator: std.mem.Allocator, store: memory_mod.SessionStore, session_key: []const u8, exporter_node_id: []const u8) ![]u8 {
    if (!store.supportsEntries()) return error.EntriesNotSupported;
    const entries = try store.loadEntries(allocator, session_key);
    defer memory_mod.freeSessionEntries(allocator, entries);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, "{\"format\":");
    try appendJ(allocator, &buf, SESSION_FORMAT);
    try buf.appendSlice(allocator, ",\"exported_by_node\":");
    try appendJ(allocator, &buf, exporter_node_id);
    try buf.appendSlice(allocator, ",\"session_key\":");
    try appendJ(allocator, &buf, session_key);
    try buf.appendSlice(allocator, ",\"entries\":[");
    for (entries, 0..) |e, i| {
        if (i > 0) try buf.appendSlice(allocator, ",");
        try buf.appendSlice(allocator, "{\"id\":");
        try appendJ(allocator, &buf, e.id);
        try buf.appendSlice(allocator, ",\"seq\":");
        try appendSeq(allocator, &buf, e.seq);
        try buf.appendSlice(allocator, ",\"kind\":");
        try appendJ(allocator, &buf, e.kind);
        try buf.appendSlice(allocator, ",\"origin_node_id\":");
        try appendJ(allocator, &buf, e.origin_node_id);
        try buf.appendSlice(allocator, ",\"sender\":");
        if (e.sender_json) |s| {
            // Embed the sender descriptor as a JSON value.
            try buf.appendSlice(allocator, s);
        } else {
            try buf.appendSlice(allocator, "null");
        }
        try buf.appendSlice(allocator, ",\"data\":");
        try buf.appendSlice(allocator, e.data_json);
        try buf.appendSlice(allocator, ",\"created_at\":");
        try appendJ(allocator, &buf, e.created_at);
        try buf.appendSlice(allocator, "}");
    }
    try buf.appendSlice(allocator, "]}");
    return buf.toOwnedSlice(allocator);
}

/// Validate a portable session document and return a normalized entries JSON
/// array (`[{id,seq,kind,origin_node_id,sender_json,data_json,created_at}]`).
pub fn normalizePortableEntries(allocator: std.mem.Allocator, portable_json: []const u8) ![]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, portable_json, .{}) catch return error.InvalidPortableSession;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidPortableSession;
    const obj = parsed.value.object;
    const format_v = obj.get("format") orelse return error.InvalidPortableSession;
    if (format_v != .string or !std.mem.eql(u8, format_v.string, SESSION_FORMAT)) return error.UnsupportedSessionFormat;
    const entries_v = obj.get("entries") orelse return error.InvalidPortableSession;
    if (entries_v != .array) return error.InvalidPortableSession;

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, "[");
    for (entries_v.array.items, 0..) |item, i| {
        if (item != .object) return error.InvalidPortableSession;
        const eo = item.object;
        const id_v = eo.get("id") orelse return error.InvalidPortableSession;
        const kind_v = eo.get("kind") orelse return error.InvalidPortableSession;
        const data_v = eo.get("data") orelse return error.InvalidPortableSession;
        if (id_v != .string or kind_v != .string) return error.InvalidPortableSession;
        const seq_v = eo.get("seq");
        const seq: i64 = if (seq_v) |v| (if (v == .integer) v.integer else 0) else 0;
        const origin = eo.get("origin_node_id");
        const origin_str: []const u8 = if (origin) |v| (if (v == .string) v.string else "") else "";
        const created = eo.get("created_at");
        const created_str: []const u8 = if (created) |v| (if (v == .string) v.string else "") else "";

        const sender_str: ?[]const u8 = if (eo.get("sender")) |sv| switch (sv) {
            .null => null,
            else => try std.json.Stringify.valueAlloc(allocator, sv, .{}),
        } else null;
        defer if (sender_str) |s| allocator.free(s);

        const data_str = try std.json.Stringify.valueAlloc(allocator, data_v, .{});
        defer allocator.free(data_str);

        if (i > 0) try buf.appendSlice(allocator, ",");
        try buf.appendSlice(allocator, "{\"id\":");
        try appendJ(allocator, &buf, id_v.string);
        try buf.appendSlice(allocator, ",\"seq\":");
        try appendSeq(allocator, &buf, seq);
        try buf.appendSlice(allocator, ",\"kind\":");
        try appendJ(allocator, &buf, kind_v.string);
        try buf.appendSlice(allocator, ",\"origin_node_id\":");
        try appendJ(allocator, &buf, origin_str);
        try buf.appendSlice(allocator, ",\"sender_json\":");
        if (sender_str) |s| {
            try appendJ(allocator, &buf, s);
        } else {
            try buf.appendSlice(allocator, "null");
        }
        try buf.appendSlice(allocator, ",\"data_json\":");
        try appendJ(allocator, &buf, data_str);
        try buf.appendSlice(allocator, ",\"created_at\":");
        try appendJ(allocator, &buf, created_str);
        try buf.appendSlice(allocator, "}");
    }
    try buf.appendSlice(allocator, "]");
    return buf.toOwnedSlice(allocator);
}

/// Import a portable session into `target_session_key`, preserving entry ids,
/// order, origin node and sender blocks. Returns the number of entries imported.
pub fn importSessionJson(allocator: std.mem.Allocator, store: memory_mod.SessionStore, target_session_key: []const u8, portable_json: []const u8) !usize {
    const normalized = try normalizePortableEntries(allocator, portable_json);
    defer allocator.free(normalized);
    return store.importEntries(target_session_key, normalized);
}

// ── A2A cross-node delegation ────────────────────────────────────

fn endpointUrl(allocator: std.mem.Allocator, base_url: []const u8) ![]u8 {
    const trimmed = std.mem.trimEnd(u8, base_url, "/");
    if (std.mem.endsWith(u8, trimmed, "/a2a")) return allocator.dupe(u8, trimmed);
    return std.fmt.allocPrint(allocator, "{s}/a2a", .{trimmed});
}

pub fn findPeer(peers: []const PeerConfig, peer_id: []const u8) ?PeerConfig {
    for (peers) |p| {
        if (std.mem.eql(u8, p.id, peer_id)) return p;
    }
    return null;
}

fn peerAllowsAgent(peer: PeerConfig, agent: ?[]const u8) bool {
    const a = agent orelse return true;
    if (peer.agents.len == 0) return true;
    for (peer.agents) |allowed| {
        if (std.mem.eql(u8, allowed, a)) return true;
    }
    return false;
}

pub fn buildDelegateRequestBody(
    allocator: std.mem.Allocator,
    request_id: []const u8,
    message_id: []const u8,
    node_id: []const u8,
    agent: ?[]const u8,
    session: []const u8,
    prompt: []const u8,
) ![]u8 {
    const rid_json = try jsonString(allocator, request_id);
    defer allocator.free(rid_json);
    const mid_json = try jsonString(allocator, message_id);
    defer allocator.free(mid_json);
    const ctx_json = try jsonString(allocator, session);
    defer allocator.free(ctx_json);
    const origin_json = try jsonString(allocator, node_id);
    defer allocator.free(origin_json);
    const text_json = try jsonString(allocator, prompt);
    defer allocator.free(text_json);

    var agent_part: []u8 = &.{};
    defer if (agent_part.len > 0) allocator.free(agent_part);
    if (agent) |a| {
        if (a.len > 0) {
            const a_json = try jsonString(allocator, a);
            defer allocator.free(a_json);
            agent_part = try std.fmt.allocPrint(allocator, ",\"agent\":{s}", .{a_json});
        }
    }

    return std.fmt.allocPrint(
        allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"method\":\"message/send\",\"params\":{{\"message\":{{\"messageId\":{s},\"role\":\"user\",\"contextId\":{s},\"metadata\":{{\"origin_node\":{s}{s}}},\"parts\":[{{\"kind\":\"text\",\"text\":{s}}}]}},\"configuration\":{{\"acceptedOutputModes\":[\"text/plain\"]}}}}}}",
        .{ rid_json, mid_json, ctx_json, origin_json, agent_part, text_json },
    );
}

pub fn extractTaskText(allocator: std.mem.Allocator, response_body: []const u8) ![]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, response_body, .{}) catch return error.InvalidA2aResponse;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidA2aResponse;
    const obj = parsed.value.object;
    if (obj.get("error")) |_| return error.A2aRpcError;
    const result = obj.get("result") orelse return error.InvalidA2aResponse;
    if (result != .object) return error.InvalidA2aResponse;
    // Preferred: artifacts[0].parts[0].text
    if (result.object.get("artifacts")) |arts| {
        if (arts == .array) {
            for (arts.array.items) |art| {
                if (art != .object) continue;
                const parts = art.object.get("parts") orelse continue;
                if (parts != .array) continue;
                for (parts.array.items) |part| {
                    if (part != .object) continue;
                    const t = part.object.get("text") orelse continue;
                    if (t == .string) return allocator.dupe(u8, t.string);
                }
            }
        }
    }
    // Fallback: status.message.parts[0].text
    if (result.object.get("status")) |st| {
        if (st == .object) {
            if (st.object.get("message")) |msg| {
                if (msg == .object) {
                    if (msg.object.get("parts")) |parts| {
                        if (parts == .array) {
                            for (parts.array.items) |part| {
                                if (part != .object) continue;
                                const t = part.object.get("text") orelse continue;
                                if (t == .string) return allocator.dupe(u8, t.string);
                            }
                        }
                    }
                }
            }
        }
    }
    if (result.object.get("status")) |st| {
        if (st == .object) {
            if (st.object.get("state")) |state_v| {
                if (state_v == .string and !std.mem.eql(u8, state_v.string, "completed")) {
                    return error.RemoteTaskIncomplete;
                }
            }
        }
    }
    return allocator.dupe(u8, "");
}

/// Delegate a prompt to a peer node over its A2A endpoint and return its report.
pub fn delegateToPeer(
    allocator: std.mem.Allocator,
    peers: []const PeerConfig,
    node_id: []const u8,
    peer_id: []const u8,
    agent: ?[]const u8,
    session: ?[]const u8,
    prompt: []const u8,
    context: ?[]const u8,
) ![]u8 {
    const peer = findPeer(peers, peer_id) orelse return error.UnknownPeer;
    if (!peerAllowsAgent(peer, agent)) return error.AgentNotAllowedOnPeer;

    const full_prompt = if (context) |ctx|
        if (ctx.len > 0)
            try std.fmt.allocPrint(allocator, "Context: {s}\n\n{s}", .{ ctx, prompt })
        else
            try allocator.dupe(u8, prompt)
    else
        try allocator.dupe(u8, prompt);
    defer allocator.free(full_prompt);

    const request_id = try mintUuidV7(allocator);
    defer allocator.free(request_id);
    const message_id = try mintUuidV7(allocator);
    defer allocator.free(message_id);
    const owned_session = if (session) |s| try allocator.dupe(u8, s) else try mintUuidV7(allocator);
    defer allocator.free(owned_session);

    const url = try endpointUrl(allocator, peer.url);
    defer allocator.free(url);

    const body = try buildDelegateRequestBody(allocator, request_id, message_id, node_id, agent, owned_session, full_prompt);
    defer allocator.free(body);

    var auth_header_buf: [256]u8 = undefined;
    var headers: [1][]const u8 = undefined;
    var header_count: usize = 0;
    if (peer.token) |token| {
        if (token.len > 0) {
            const hdr = std.fmt.bufPrint(&auth_header_buf, "Authorization: Bearer {s}", .{token}) catch return error.InvalidPeerToken;
            headers[header_count] = hdr;
            header_count += 1;
        }
    }

    const resp = try http_util.httpRequestWithStatus(
        allocator,
        .POST,
        url,
        body,
        headers[0..header_count],
        "application/json",
        null,
    );
    defer allocator.free(resp.body);
    if (resp.status_code < 200 or resp.status_code >= 300) return error.A2aHttpError;
    return extractTaskText(allocator, resp.body);
}

// ── Tests ────────────────────────────────────────────────────────

test "team: uuid v7 ids are unique and versioned" {
    const allocator = std.testing.allocator;
    const a = try mintUuidV7(allocator);
    defer allocator.free(a);
    const b = try mintUuidV7(allocator);
    defer allocator.free(b);
    try std.testing.expectEqual(@as(usize, 36), a.len);
    try std.testing.expect(!std.mem.eql(u8, a, b));
    try std.testing.expectEqual(@as(u8, '7'), a[14]);
}

test "team: peer session key parses origin and agent" {
    const allocator = std.testing.allocator;
    const key = try inboundPeerSessionKey(allocator, "node-a", "coder", "sess-1");
    defer allocator.free(key);
    try std.testing.expectEqualStrings("peer:node-a:agent:coder:sess-1", key);
    try std.testing.expectEqualStrings("node-a", parseOriginNode(key).?);
    try std.testing.expectEqualStrings("coder", parsePeerAgent(key).?);
    try std.testing.expect(parseOriginNode("agent:main:a2a:ctx") == null);

    const sender = senderJsonForSession(allocator, key).?;
    defer allocator.free(sender);
    try std.testing.expectEqualStrings("{\"kind\":\"agent\",\"node_id\":\"node-a\"}", sender);
}

test "team: node identity is minted once and persisted" {
    const allocator = std.testing.allocator;
    var mem = try memory_mod.SqliteMemory.init(allocator, ":memory:");
    defer mem.deinit();
    const store = mem.sessionStore();

    var cfg = config_mod.Config{
        .workspace_dir = "/tmp/team_test",
        .config_path = "/tmp/team_test/config.json",
        .allocator = allocator,
    };
    var first = try loadOrCreateNodeIdentityWithServer(allocator, &cfg, .{}, store);
    defer first.deinit(allocator);
    try std.testing.expect(first.node_id.len == 36);

    var second = try loadOrCreateNodeIdentityWithServer(allocator, &cfg, .{}, store);
    defer second.deinit(allocator);
    try std.testing.expectEqualStrings(first.node_id, second.node_id);
}

test "team: config node_id overrides persisted identity" {
    const allocator = std.testing.allocator;
    var cfg = config_mod.Config{
        .workspace_dir = "/tmp/team_test",
        .config_path = "/tmp/team_test/config.json",
        .allocator = allocator,
    };
    var id = try loadOrCreateNodeIdentityWithServer(allocator, &cfg, .{ .node_id = "node-fixed" }, null);
    defer id.deinit(allocator);
    try std.testing.expectEqualStrings("node-fixed", id.node_id);
}

test "team: config server and peers parse from config.json payload" {
    const allocator = std.testing.allocator;
    var tc = try parseTeamConfigJson(allocator,
        "{\"server\":{\"node_id\":\"node-a\",\"name\":\"A\",\"base_url\":\"http://127.0.0.1:9000\",\"team_id\":\"team-1\"},\"peers\":[{\"id\":\"b\",\"url\":\"http://127.0.0.1:9001\",\"token\":\"secret\",\"agents\":[\"coder\",\"writer\"]}]}"
    );
    defer tc.deinit(allocator);
    try std.testing.expectEqualStrings("node-a", tc.server.node_id.?);
    try std.testing.expectEqualStrings("team-1", tc.server.team_id.?);
    try std.testing.expectEqual(@as(usize, 1), tc.peers.len);
    try std.testing.expectEqualStrings("b", tc.peers[0].id);
    try std.testing.expectEqualStrings("secret", tc.peers[0].token.?);
    try std.testing.expectEqual(@as(usize, 2), tc.peers[0].agents.len);
}

test "team: peer registry rejects unknown peers and disallowed agents" {
    const allocator = std.testing.allocator;
    const peers = [_]PeerConfig{
        .{ .id = "b", .url = "http://127.0.0.1:9", .agents = &.{"coder"} },
    };
    try std.testing.expectError(error.UnknownPeer, delegateToPeer(allocator, &peers, "a", "zzz", null, null, "hi", null));
    try std.testing.expectError(error.AgentNotAllowedOnPeer, delegateToPeer(allocator, &peers, "a", "b", "chat", null, "hi", null));
}

test "team: delegate request body carries origin node, agent and prompt" {
    const allocator = std.testing.allocator;
    const body = try buildDelegateRequestBody(allocator, "req-1", "msg-1", "node-a", "coder", "sess-1", "do the thing");
    defer allocator.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"origin_node\":\"node-a\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"agent\":\"coder\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"contextId\":\"sess-1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"text\":\"do the thing\"") != null);
}

test "team: extractTaskText reads artifacts and rpc errors" {
    const allocator = std.testing.allocator;
    const ok = try extractTaskText(allocator, "{\"jsonrpc\":\"2.0\",\"id\":\"1\",\"result\":{\"status\":{\"state\":\"completed\"},\"artifacts\":[{\"parts\":[{\"kind\":\"text\",\"text\":\"report from B\"}]}]}}");
    defer allocator.free(ok);
    try std.testing.expectEqualStrings("report from B", ok);
    try std.testing.expectError(error.A2aRpcError, extractTaskText(allocator, "{\"jsonrpc\":\"2.0\",\"id\":\"1\",\"error\":{\"code\":-1,\"message\":\"no\"}}"));
}

test "team: session export/import replays identically" {
    const allocator = std.testing.allocator;
    var mem_a = try memory_mod.SqliteMemory.init(allocator, ":memory:");
    defer mem_a.deinit();
    const store_a = mem_a.sessionStore();

    const tp = @import("agent/turn_persistence.zig");
    const u = tp.commitUserEntry(allocator, store_a, "session-a", "hello from A").?;
    defer allocator.free(u);
    const asst = tp.AssistantEntry{ .text = "reply from A" };
    const a_id = tp.commitAssistantEntry(allocator, store_a, "session-a", asst).?;
    defer allocator.free(a_id);
    const tr = tp.commitToolResultEntry(allocator, store_a, "session-a", "call-1", "shell", "ok", false).?;
    defer allocator.free(tr);

    const portable = try exportSessionJson(allocator, store_a, "session-a", "node-a");
    defer allocator.free(portable);
    try std.testing.expect(std.mem.indexOf(u8, portable, "momo.session.v1") != null);

    var mem_b = try memory_mod.SqliteMemory.init(allocator, ":memory:");
    defer mem_b.deinit();
    const store_b = mem_b.sessionStore();
    const imported = try importSessionJson(allocator, store_b, "peer:node-a:agent:main:session-a", portable);
    try std.testing.expectEqual(@as(usize, 3), imported);

    const entries_a = try store_a.loadEntries(allocator, "session-a");
    defer memory_mod.freeSessionEntries(allocator, entries_a);
    const entries_b = try store_b.loadEntries(allocator, "peer:node-a:agent:main:session-a");
    defer memory_mod.freeSessionEntries(allocator, entries_b);
    try std.testing.expectEqual(entries_a.len, entries_b.len);
    for (entries_a, entries_b) |ea, eb| {
        try std.testing.expectEqualStrings(ea.id, eb.id);
        try std.testing.expectEqual(ea.seq, eb.seq);
        try std.testing.expectEqualStrings(ea.kind, eb.kind);
        try std.testing.expectEqualStrings(ea.data_json, eb.data_json);
    }

    const replay_a = try tp.replayEntries(allocator, entries_a);
    defer {
        for (replay_a.messages) |m| m.deinit(allocator);
        allocator.free(replay_a.messages);
    }
    const replay_b = try tp.replayEntries(allocator, entries_b);
    defer {
        for (replay_b.messages) |m| m.deinit(allocator);
        allocator.free(replay_b.messages);
    }
    try std.testing.expectEqual(replay_a.messages.len, replay_b.messages.len);
    for (replay_a.messages, replay_b.messages) |ma, mb| {
        try std.testing.expectEqualStrings(@tagName(ma.role), @tagName(mb.role));
        try std.testing.expectEqualStrings(ma.content, mb.content);
    }
}

test "team: imported entries reject foreign formats" {
    const allocator = std.testing.allocator;
    var mem = try memory_mod.SqliteMemory.init(allocator, ":memory:");
    defer mem.deinit();
    const store = mem.sessionStore();
    try std.testing.expectError(error.UnsupportedSessionFormat, importSessionJson(allocator, store, "s", "{\"format\":\"other.v9\",\"entries\":[]}"));
}
