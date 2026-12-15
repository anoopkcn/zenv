const std = @import("std");
const runtime = @import("runtime.zig");
const envspec = @import("envspec.zig");
const output = @import("output.zig");
const Dir = std.Io.Dir;
const Ctx = runtime.Ctx;

const Owner = struct {
    project_dir: []const u8,
    env_name: []const u8,
};

const marker = ".zenv.owner";

pub fn write(ctx: Ctx, path: []const u8, project: []const u8, name: []const u8) !void {
    const file = try Dir.path.join(ctx.arena, &.{ path, marker });
    try runtime.writeJsonAtomic(ctx.io, file, Owner{ .project_dir = project, .env_name = name }, true);
}

pub fn matches(ctx: Ctx, path: []const u8, project: []const u8, name: []const u8, allow_empty: bool) !bool {
    var dir = Dir.cwd().openDir(ctx.io, path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return !runtime.lexists(ctx.io, path),
        else => return err,
    };
    defer dir.close(ctx.io);
    if (allow_empty) {
        var iter = dir.iterate();
        if (try iter.next(ctx.io) == null) return true;
    }
    const raw = dir.readFileAlloc(ctx.io, marker, ctx.arena, .limited(64 * 1024)) catch |err| switch (err) {
        error.FileNotFound => {
            const parsed = envspec.read(ctx.arena, ctx.io, path) orelse return false;
            defer parsed.deinit();
            if (!std.mem.eql(u8, parsed.value.name, name) or !std.mem.eql(u8, parsed.value.venv, path)) return false;
            const stamp = try Dir.path.join(ctx.arena, &.{ path, ".zenv.stamp" });
            if (!runtime.isFile(ctx.io, stamp)) return false;
            const registry = try @import("Registry.zig").load(ctx.arena, ctx.io, ctx.env);
            for (registry.entries.items) |entry| {
                if (!std.mem.eql(u8, entry.env_name, name)) continue;
                if (std.mem.eql(u8, entry.venv_path, path) and !std.mem.eql(u8, entry.project_dir, project)) return false;
            }
            return true;
        },
        else => return err,
    };
    const owner = std.json.parseFromSliceLeaky(Owner, ctx.arena, raw, .{}) catch return false;
    return std.mem.eql(u8, owner.project_dir, project) and std.mem.eql(u8, owner.env_name, name);
}

pub fn check(ctx: Ctx, path: []const u8, project: []const u8, name: []const u8, allow_empty: bool) !void {
    if (try matches(ctx, path, project, name, allow_empty)) return;
    output.printError(ctx.io, "Refusing to use '{s}'. It does not belong to environment '{s}' in '{s}'. Check base_dir or choose a different name.", .{ path, name, project });
    return error.EnvDirOverlap;
}
