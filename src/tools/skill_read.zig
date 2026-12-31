const std = @import("std");
const root = @import("root.zig");
const Tool = root.Tool;
const ToolResult = root.ToolResult;
const JsonObjectMap = root.JsonObjectMap;
const skills_mod = @import("../skills.zig");
const config_paths = @import("../config_paths.zig");
const std_compat = @import("compat");

/// Read a skill's full instructions by name (SKILL.md body). Replaces preloading
/// always-on skill bodies into the system prompt.
pub const SkillReadTool = struct {
    workspace_dir: []const u8 = "",
    observer: ?@import("../observability.zig").Observer = null,

    pub const tool_name = "skill_read";
    pub const tool_description = "Load the full instructions (SKILL.md) for an available skill by name.";
    pub const tool_params =
        \\{"type":"object","properties":{"name":{"type":"string","description":"Skill name from the <available_skills> list"}},"required":["name"]}
    ;

    pub const vtable = root.ToolVTable(@This());

    pub fn tool(self: *SkillReadTool) Tool {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    pub fn execute(self: *SkillReadTool, allocator: std.mem.Allocator, args: JsonObjectMap) !ToolResult {
        const name = root.getString(args, "name") orelse {
            return ToolResult{ .success = false, .output = try allocator.dupe(u8, "skill_read requires a 'name' string"), .error_msg = try allocator.dupe(u8, "missing name") };
        };
        const community_base = config_paths.defaultConfigDir(allocator) catch null;
        defer if (community_base) |cb| allocator.free(cb);
        const skill_list = if (community_base) |cb|
            skills_mod.listSkillsMerged(allocator, cb, self.workspace_dir, self.observer) catch
                skills_mod.listSkills(allocator, self.workspace_dir, self.observer) catch return ToolResult{ .success = false, .output = try allocator.dupe(u8, "Failed to discover skills."), .error_msg = try allocator.dupe(u8, "discovery failed") }
        else
            skills_mod.listSkills(allocator, self.workspace_dir, self.observer) catch return ToolResult{ .success = false, .output = try allocator.dupe(u8, "Failed to discover skills."), .error_msg = try allocator.dupe(u8, "discovery failed") };
        defer skills_mod.freeSkills(allocator, skill_list);

        for (skill_list) |*skill| {
            if (!std.ascii.eqlIgnoreCase(skill.name, name)) continue;
            if (skill.available == false and skill.missing_deps.len > 0) {
                return ToolResult{ .success = false, .output = try std.fmt.allocPrint(allocator, "Skill '{s}' is unavailable: missing {s}", .{ skill.name, skill.missing_deps }), .error_msg = try allocator.dupe(u8, "skill unavailable") };
            }
            const body = if (skill.instructions.len > 0) try allocator.dupe(u8, skill.instructions) else blk: {
                if (skill.path.len == 0) break :blk try allocator.dupe(u8, "");
                const file_path = try std.fmt.allocPrint(allocator, "{s}/SKILL.md", .{skill.path});
                defer allocator.free(file_path);
                const file = if (std_compat.fs.path.isAbsolute(file_path))
                    std_compat.fs.openFileAbsolute(file_path, .{}) catch break :blk try allocator.dupe(u8, "")
                else
                    std_compat.fs.cwd().openFile(file_path, .{}) catch break :blk try allocator.dupe(u8, "");
                defer file.close();
                break :blk file.readToEndAlloc(allocator, 256 * 1024) catch try allocator.dupe(u8, "");
            };
            if (body.len == 0) {
                allocator.free(body);
                return ToolResult{ .success = true, .output = try std.fmt.allocPrint(allocator, "Skill '{s}' has no instructions.", .{skill.name}) };
            }
            defer allocator.free(body);
            return ToolResult{ .success = true, .output = try std.fmt.allocPrint(allocator, "# Skill: {s}\n\n{s}", .{ skill.name, body }) };
        }
        return ToolResult{ .success = false, .output = try std.fmt.allocPrint(allocator, "Skill '{s}' was not found.", .{name}), .error_msg = try allocator.dupe(u8, "not found") };
    }
};
