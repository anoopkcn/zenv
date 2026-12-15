//! Writers that record a dependency added by `zenv add` into the project's
//! manifest files. Three destinations, each kept small and unit-testable:
//!   - requirements.txt  : append/replace a line.
//!   - pyproject.toml     : surgical text edit, preserving comments, key order
//!                          and unrelated tables (zig-toml's serializer would
//!                          drop comments and sort keys).
//!   - zenv.json          : JSONC; a text edit at spans found by `jsonc`, so
//!                          comments and layout stay.
//!
//! Each writer has a `removeFrom...` counterpart for `zenv remove`, which
//! takes every entry for the package out of the same place and reports
//! whether there was one.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = std.json;
const Value = json.Value;
const runtime = @import("runtime.zig");
const output = @import("output.zig");
const deps = @import("deps.zig");
const jsonc = @import("jsonc.zig");

pub const max_file_size = 10 * 1024 * 1024;

pub const Edit = struct {
    path: []const u8,
    original: ?[]const u8,
    updated: []const u8,

    fn check(self: Edit, ctx: runtime.Ctx, expected: ?[]const u8) !void {
        const current = Io.Dir.cwd().readFileAlloc(ctx.io, self.path, ctx.arena, .limited(max_file_size)) catch |err| switch (err) {
            error.FileNotFound => if (expected == null) return else return error.EnvironmentChanged,
            else => return err,
        };
        if (expected == null or !std.mem.eql(u8, current, expected.?)) return error.EnvironmentChanged;
    }

    pub fn apply(self: Edit, ctx: runtime.Ctx) !void {
        try self.check(ctx, self.original);
        try runtime.writeManifest(ctx.io, self.path, self.updated);
    }

    pub fn restore(self: Edit, ctx: runtime.Ctx) !void {
        try self.check(ctx, self.updated);
        if (self.original) |data| try runtime.writeManifest(ctx.io, self.path, data) else try Io.Dir.cwd().deleteFile(ctx.io, self.path);
    }
};

/// What a `removeFrom...` function does with the entries it finds: `check`
/// only reports them and leaves the file alone.
pub const Removal = union(enum) {
    check,
    remove,
    preview: *Edit,

    fn finish(mode: Removal, a: Allocator, io: Io, path: []const u8, original: []const u8, updated: []const u8) !void {
        switch (mode) {
            .check => {},
            .remove => try runtime.writeManifest(io, path, updated),
            .preview => |edit| edit.* = .{ .path = path, .original = try a.dupe(u8, original), .updated = try a.dupe(u8, updated) },
        }
    }
};

// =======================================================================
// requirements.txt
// =======================================================================

/// Appends `spec` to the requirements file at `path` (creating it if absent),
/// or replaces the existing line for the same package. Preserves all other
/// lines (comments, blanks, ordering) verbatim.
pub fn addToRequirementsTxt(allocator: Allocator, io: Io, path: []const u8, spec: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const edit = try prepareRequirements(arena.allocator(), io, path, spec);
    try runtime.writeManifest(io, path, edit.updated);
}

pub fn prepareRequirements(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    spec: []const u8,
) !Edit {
    const original = Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_file_size)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    const content = original orelse "";
    var out: std.ArrayList(u8) = .empty;

    var replaced = false;
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| {
        // Drop a pure trailing-empty segment so we don't accumulate blank lines
        // on every rewrite; real blank lines between entries are preserved.
        if (it.peek() == null and line.len == 0) break;

        const trimmed = std.mem.trim(u8, line, " \t\r");
        const value = deps.requirementValue(trimmed);
        if ((std.mem.endsWith(u8, value, "\\") or std.mem.find(u8, value, "--hash") != null) and deps.samePackage(value, spec)) {
            output.printError(io, "Cannot replace a continued or hashed requirement in {s}. Edit the full entry and its hashes together.", .{path});
            return error.RecordFailed;
        }
        if (!replaced and deps.samePackageAndMarker(value, spec)) {
            try out.appendSlice(allocator, spec);
            try out.appendSlice(allocator, trimmed[value.len..]);
            replaced = true;
        } else {
            try out.appendSlice(allocator, line);
        }
        try out.append(allocator, '\n');
    }

    if (!replaced) {
        try out.appendSlice(allocator, spec);
        try out.append(allocator, '\n');
    }

    return .{ .path = path, .original = original, .updated = out.items };
}

/// Removes every entry for `package` from the requirements file at `path`,
/// each with its `\\` continuation lines (the hashes of pip-compile output).
/// Returns whether there was one; false for a missing file. Entries of a
/// file it includes with `-r` are not looked at.
pub fn removeFromRequirementsTxt(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    package: []const u8,
    mode: Removal,
) !bool {
    const content = Io.Dir.cwd().readFileAlloc(
        io,
        path,
        allocator,
        .limited(max_file_size),
    ) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer allocator.free(content);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    var removed = false;
    // Inside a removed entry that a trailing backslash continues.
    var continued = false;
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| {
        if (it.peek() == null and line.len == 0) break;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        const is_entry = trimmed.len > 0 and trimmed[0] != '#';
        const drop = continued or (is_entry and deps.samePackage(trimmed, package));
        continued = drop and std.mem.endsWith(u8, trimmed, "\\");
        if (drop) {
            removed = true;
            continue;
        }
        try out.appendSlice(allocator, line);
        try out.append(allocator, '\n');
    }

    if (removed) try mode.finish(allocator, io, path, content, out.items);
    return removed;
}

// =======================================================================
// zenv.json
// =======================================================================

/// A zenv.json read for a text edit: the file as written, the same text with
/// its comments blanked, and the parsed tree of that.
pub const ZenvJson = struct {
    content: []const u8,
    text: []const u8,
    root: json.ObjectMap,

    /// Reads and parses the zenv.json at `path` into `a`, an arena.
    pub fn read(a: Allocator, io: Io, path: []const u8) !ZenvJson {
        return parse(a, try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_file_size)));
    }

    /// Parses `content`, a zenv.json's text, into `a`, an arena.
    fn parse(a: Allocator, content: []const u8) !ZenvJson {
        const text = try jsonc.strip(a, content);
        const doc = json.parseFromSliceLeaky(json.Value, a, text, .{}) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.InvalidFormat,
        };
        if (doc != .object) return error.InvalidFormat;
        return .{ .content = content, .text = text, .root = doc.object };
    }

    /// The top-level members, in the order of `root`.
    pub fn members(self: ZenvJson, a: Allocator) ![]jsonc.Member {
        return jsonc.members(a, self.text, jsonc.root(self.text));
    }

    /// Writes the file back atomically with `edit` applied.
    pub fn write(self: ZenvJson, a: Allocator, io: Io, path: []const u8, edit: jsonc.Edit) !void {
        try runtime.writeManifest(io, path, try jsonc.apply(a, self.content, edit));
    }
};

/// Records `spec` in the `dependencies` (or `dev_dependencies` when `dev`)
/// array of environment `env_name` inside the zenv.json at `path`. The file is
/// edited as text, so its comments and layout stay; the target array is
/// created if it does not yet exist.
pub fn addToZenvJson(allocator: Allocator, io: Io, path: []const u8, env_name: []const u8, spec: []const u8, dev: bool) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const edit = try prepareZenv(arena.allocator(), io, path, env_name, spec, dev);
    try runtime.writeManifest(io, path, edit.updated);
}

pub fn prepareZenv(a: Allocator, io: Io, path: []const u8, env_name: []const u8, spec: []const u8, dev: bool) !Edit {
    const file = try ZenvJson.read(a, io, path);
    const env_index = file.root.getIndex(env_name) orelse return error.EnvironmentNotFound;
    const env = file.root.values()[env_index];
    if (env != .object) return error.InvalidFormat;
    const env_span = (try file.members(a))[env_index].value;

    const key: []const u8 = if (dev) "dev_dependencies" else "dependencies";
    const quoted = try json.Stringify.valueAlloc(a, spec, .{});
    const array = try std.mem.concat(a, u8, &.{ "[", quoted, "]" });

    const edit: jsonc.Edit = if (env.object.getIndex(key)) |i| edit: {
        const span = (try jsonc.members(a, file.text, env_span))[i].value;
        // A value of the wrong type is replaced.
        const deps_value = env.object.values()[i];
        if (deps_value != .array) break :edit .{ .span = span, .text = array };
        for (deps_value.array.items, 0..) |item, j| {
            if (item == .string and deps.samePackageAndMarker(item.string, spec)) break :edit .{
                .span = (try jsonc.items(a, file.text, span))[j],
                .text = quoted,
            };
        }
        break :edit try jsonc.append(a, file.content, file.text, span, quoted);
    } else try jsonc.append(
        a,
        file.content,
        file.text,
        env_span,
        try std.mem.concat(a, u8, &.{ "\"", key, "\": ", array }),
    );
    return .{ .path = path, .original = file.content, .updated = try jsonc.apply(a, file.content, edit) };
}

/// Removes every entry for `package` from the `dependencies` (or
/// `dev_dependencies` when `dev`) array of environment `env_name` inside the
/// zenv.json at `path`, as a text edit like addToZenvJson. Returns whether
/// there was one. The array stays, even when left empty.
pub fn removeFromZenvJson(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    env_name: []const u8,
    package: []const u8,
    dev: bool,
    mode: Removal,
) !bool {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const key: []const u8 = if (dev) "dev_dependencies" else "dependencies";
    var file = try ZenvJson.read(a, io, path);
    const original = file.content;
    var removed = false;
    // One entry per pass: each edit moves the spans of what follows it.
    while (true) {
        const env_index = file.root.getIndex(env_name) orelse return error.EnvironmentNotFound;
        const env = file.root.values()[env_index];
        if (env != .object) return error.InvalidFormat;
        const key_index = env.object.getIndex(key) orelse break;
        const list = env.object.values()[key_index];
        if (list != .array) break;
        const index = for (list.array.items, 0..) |item, j| {
            if (item == .string and deps.samePackage(item.string, package)) break j;
        } else null;
        const j = index orelse break;
        if (mode == .check) return true;
        removed = true;
        const env_span = (try file.members(a))[env_index].value;
        const span = (try jsonc.members(a, file.text, env_span))[key_index].value;
        const edit = try jsonc.removeItem(a, file.content, file.text, span, j);
        file = try ZenvJson.parse(a, try jsonc.apply(a, file.content, edit));
    }
    if (removed) try mode.finish(allocator, io, path, original, file.content);
    return removed;
}

/// Adds environment `env_name` to the zenv.json at `path`, copying its entry
/// from `template`, a zenv.json document that defines it (as `zenv init`
/// writes). Returns false, writing nothing, when the file already has that
/// environment. The file is edited as text, like addToZenvJson.
pub fn addEnvToZenvJson(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    env_name: []const u8,
    template: []const u8,
) !bool {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const file = try ZenvJson.read(a, io, path);
    if (file.root.contains(env_name)) return false;

    const tmpl = try json.parseFromSliceLeaky(json.Value, a, template, .{});
    if (tmpl != .object) return error.InvalidFormat;
    const index = tmpl.object.getIndex(env_name) orelse return error.InvalidFormat;
    const member = (try jsonc.members(a, template, jsonc.root(template)))[index];
    var entry = template[member.key.start..member.value.end];

    // Indent the entry like the file's own envs: one level is the indent of a
    // top-level key that starts its line.
    const members = try file.members(a);
    if (members.len > 0) if (jsonc.ownLineIndent(file.content, members[0].key.start)) |unit| {
        entry = try reindent(a, entry, unit);
    };

    const root = jsonc.root(file.text);
    try file.write(a, io, path, try jsonc.append(a, file.content, file.text, root, entry));
    return true;
}

/// `entry`, written with two spaces per level (as `zenv init` writes), with
/// `unit` per level instead.
fn reindent(a: Allocator, entry: []const u8, unit: []const u8) ![]const u8 {
    if (std.mem.eql(u8, unit, "  ")) return entry;
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, entry, '\n');
    try out.appendSlice(a, lines.first());
    while (lines.next()) |line| {
        const n = line.len - std.mem.trimStart(u8, line, " ").len;
        try out.append(a, '\n');
        for (0..n / 2) |_| try out.appendSlice(a, unit);
        try out.appendSlice(a, line[n - n % 2 ..]);
    }
    return out.toOwnedSlice(a);
}

// =======================================================================
// pyproject.toml
// =======================================================================

pub fn preparePyproject(a: Allocator, io: Io, path: []const u8, spec: []const u8, group: ?[]const u8) !?Edit {
    const original = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_file_size)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    const content = original orelse "";
    try checkPyproject(a, io, path, content, group);
    const section: []const u8 = if (group != null) "dependency-groups" else "project";
    const key: []const u8 = group orelse "dependencies";

    const new_content = (try editPyproject(
        a,
        content,
        section,
        key,
        spec,
        group != null,
    )) orelse return null;
    try checkPyproject(a, io, path, new_content, group);
    return .{ .path = path, .original = original, .updated = new_content };
}

fn checkPyproject(a: Allocator, io: Io, path: []const u8, content: []const u8, group: ?[]const u8) !void {
    const parsed = try deps.loadProject(a, io, content, path);
    defer parsed.deinit();
    if (group) |name| {
        const groups = parsed.value.get("dependency-groups") orelse return;
        if (groups != .table) return error.InvalidDependencyGroup;
        var keys = groups.table.keyIterator();
        var found = false;
        while (keys.next()) |key| {
            if (!deps.sameName(key.*, name)) continue;
            if (found) {
                output.printError(io, "Several dependency groups in {s} match '{s}'. Use one spelling.", .{ path, name });
                return error.RecordFailed;
            }
            found = true;
        }
    } else {
        const project = parsed.value.get("project") orelse return;
        if (project != .table) return error.InvalidPyproject;
        const dynamic = project.table.get("dynamic") orelse return;
        if (dynamic != .array) return error.InvalidPyproject;
        for (dynamic.array.items) |item| {
            if (item == .string and std.mem.eql(u8, item.string, "dependencies")) {
                output.printError(io, "{s} declares dynamic dependencies. Use --zenv to record the package in zenv.json.", .{path});
                return error.RecordFailed;
            }
        }
    }
}

pub fn removeFromPyproject(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    package: []const u8,
    group: ?[]const u8,
    mode: Removal,
) !bool {
    const content = Io.Dir.cwd().readFileAlloc(
        io,
        path,
        allocator,
        .limited(max_file_size),
    ) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer allocator.free(content);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const new_content = (try unlistPyproject(
        arena.allocator(),
        content,
        if (group != null) "dependency-groups" else "project",
        group orelse "dependencies",
        package,
    )) orelse return false;
    try checkPyproject(arena.allocator(), io, path, new_content, group);
    try mode.finish(allocator, io, path, content, new_content);
    return true;
}

const LineList = std.ArrayList([]const u8);

/// `content` as lines, and whether to end the joined result with a newline:
/// the final '\n' is re-added on join, and a new file gets one too.
fn splitLines(a: Allocator, content: []const u8) !struct { LineList, bool } {
    const body = std.mem.cutSuffix(u8, content, "\n") orelse content;
    var lines: LineList = .empty;
    if (body.len > 0) {
        var it = std.mem.splitScalar(u8, body, '\n');
        while (it.next()) |line| try lines.append(a, line);
    }
    return .{ lines, body.len != content.len or content.len == 0 };
}

/// Where a table is in a document's lines: its header at `start`, its body up
/// to `end`, and the line of its `key = ...` assignment, if it has one.
const Table = struct { start: usize, end: usize, key_line: ?usize };

/// Finds the `[section]` table and `key` in it; null without the table.
fn locate(lines: []const []const u8, section: []const u8, key: []const u8) ?Table {
    var start: ?usize = null;
    var end: usize = lines.len;
    for (lines, 0..) |line, i| {
        const t = code(line);
        if (!isHeader(t)) continue;
        if (start == null) {
            if (std.mem.eql(u8, headerName(t), section)) start = i;
        } else {
            end = i;
            break;
        }
    }
    const first = start orelse return null;
    const key_line = for (first + 1..end) |i| {
        if (isKeyLine(std.mem.trim(u8, lines[i], " \t\r"), key, std.mem.eql(u8, section, "dependency-groups"))) break i;
    } else null;
    return .{ .start = first, .end = end, .key_line = key_line };
}

/// The line and column of the `]` that closes a multi-line array opened on
/// line `kl`, looking no further than line `end`.
fn closingBracket(lines: []const []const u8, kl: usize, end: usize) ?struct { usize, usize } {
    for (kl + 1..end) |i| {
        if (findUnquoted(lines[i], 0, ']')) |col| return .{ i, col };
    }
    return null;
}

/// `line` trimmed, without a trailing `# comment`.
fn code(line: []const u8) []const u8 {
    const t = std.mem.trim(u8, line, " \t\r");
    return std.mem.trimEnd(u8, t[0 .. findUnquoted(t, 0, '#') orelse t.len], " \t");
}

/// True if `t` (see `code`) is a TOML table header like `[project]` or
/// `[[tool.x]]`. `headerName` returns the inner text (e.g. "project").
fn isHeader(t: []const u8) bool {
    return t.len >= 2 and t[0] == '[' and t[t.len - 1] == ']';
}
fn headerName(t: []const u8) []const u8 {
    return std.mem.trim(u8, t, "[] \t");
}

/// True if trimmed line `t` is the `key = ...` assignment for `key`.
fn isKeyLine(t: []const u8, key: []const u8, group: bool) bool {
    const lhs, _ = std.mem.cutScalar(u8, t, '=') orelse return false;
    const name = std.mem.trim(u8, lhs, " \t'\"");
    return if (group) deps.sameName(name, key) else std.mem.eql(u8, name, key);
}

/// Returns the leading-whitespace slice of `line`.
fn indentOf(line: []const u8) []const u8 {
    const end = std.mem.findNone(u8, line, " \t") orelse line.len;
    return line[0..end];
}

/// The first TOML string in `line` ("basic" with backslash escapes, or
/// 'literal'): `start`/`end` bound its text, so the opening quote is at
/// `start - 1` and the closing one at `end`. Null when there is none. Reads
/// array entries such as `    "flask>=2.0",  # why`.
const Quoted = struct { start: usize, end: usize };
fn quotedSpan(line: []const u8) ?Quoted {
    const open = std.mem.findAny(u8, line, "\"'") orelse return null;
    const q = line[open];
    var i = open + 1;
    while (i < line.len) : (i += 1) {
        if (q == '"' and line[i] == '\\') {
            i += 1;
        } else if (line[i] == q) {
            return .{ .start = open + 1, .end = i };
        }
    }
    return null;
}

/// Index of the first `target` in `s` at or after `from` that is outside TOML
/// strings, or null (also when a `#` comment starts first; with `target` '#'
/// that is the comment's start). Finds the `]` that
/// closes an array whose entries may hold brackets (`"uvicorn[standard]"`) and
/// the commas between entries that may hold commas (`"numpy>=1.26, <2"`).
fn findUnquoted(s: []const u8, from: usize, target: u8) ?usize {
    var quote: ?u8 = null;
    var i = from;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (quote) |q| {
            if (q == '"' and c == '\\') {
                i += 1;
            } else if (c == q) {
                quote = null;
            }
        } else if (c == '"' or c == '\'') {
            quote = c;
        } else if (c == target) {
            return i;
        } else if (c == '#') {
            return null;
        }
    }
    return null;
}

/// `spec` as a TOML basic string, quotes included: a marker such as
/// `python_version < "3.12"` holds double quotes. Zig's `{q}` escaping is the
/// same as TOML's for the text a requirement can hold.
fn tomlString(a: Allocator, spec: []const u8) ![]const u8 {
    return a.print("{q}", .{spec});
}

/// Core text edit. Returns the rewritten document (arena-owned) or null when the
/// runtime target is absent and must not be auto-created (caller falls back).
fn editPyproject(
    a: Allocator,
    content: []const u8,
    section: []const u8,
    key: []const u8,
    spec: []const u8,
    create_section: bool,
) !?[]const u8 {
    var lines, const trailing_newline = try splitLines(a, content);

    // 1. Locate the [section] table and the `key = ...` line in it.
    const table = locate(lines.items, section, key) orelse {
        if (!create_section) return null;
        // Append a fresh section + key block at EOF.
        try appendNewBlock(a, &lines, section, key, spec);
        return try joinLines(a, &lines, trailing_newline);
    };
    const sec_end = table.end;
    const key_line = table.key_line orelse {
        // Section exists but the array key doesn't: insert it right after header.
        try insertKeyBlock(a, &lines, table.start + 1, key, spec);
        return try joinLines(a, &lines, trailing_newline);
    };

    // 2. Edit the existing array (inline or multi-line).
    const kl = key_line;
    const lb = findUnquoted(lines.items[kl], 0, '[') orelse return null;
    if (findUnquoted(lines.items[kl], lb + 1, ']')) |rb| {
        try editInlineArray(a, &lines, kl, lb, rb, spec);
    } else {
        try editMultilineArray(a, &lines, kl, lb, sec_end, spec);
    }
    return try joinLines(a, &lines, trailing_newline);
}

/// Core text edit of a removal: the document without the entries for
/// `package` in the `key` array of `[section]` (arena-owned), or null when
/// there is none.
fn unlistPyproject(
    a: Allocator,
    content: []const u8,
    section: []const u8,
    key: []const u8,
    package: []const u8,
) !?[]const u8 {
    var lines, const trailing_newline = try splitLines(a, content);
    const table = locate(lines.items, section, key) orelse return null;
    const kl = table.key_line orelse return null;
    const lb = findUnquoted(lines.items[kl], 0, '[') orelse return null;
    const removed = if (findUnquoted(lines.items[kl], lb + 1, ']')) |rb|
        try unlistInlineArray(a, &lines, kl, lb, rb, package)
    else
        try unlistMultilineArray(a, &lines, kl, lb, table.end, package);
    return if (removed) try joinLines(a, &lines, trailing_newline) else null;
}

/// Removes the entries for `package` from the single-line array on line `kl`
/// (see `editInlineArray`). Returns whether there was one.
fn unlistInlineArray(
    a: Allocator,
    lines: *LineList,
    kl: usize,
    lb: usize,
    rb: usize,
    package: []const u8,
) !bool {
    const line = lines.items[kl];
    const inner = line[lb + 1 .. rb];

    var entries: std.ArrayList([]const u8) = .empty;
    var removed = false;
    var start: usize = 0;
    while (start <= inner.len) {
        const end = findUnquoted(inner, start, ',') orelse inner.len;
        const p = std.mem.trim(u8, inner[start..end], " \t");
        start = end + 1;
        if (p.len == 0) continue;
        var it = EntryIterator.init(p, 0, p.len);
        const val = if (it.next()) |q| p[q.start..q.end] else "";
        if (deps.samePackage(val, package)) removed = true else try entries.append(a, p);
    }
    if (!removed) return false;

    const joined = try std.mem.join(a, ", ", entries.items);
    lines.items[kl] = try a.print("{s}{s}{s}", .{ line[0 .. lb + 1], joined, line[rb..] });
    return true;
}

/// Removes the entries for `package` from the multi-line array opened at
/// column `lb` of line `kl`. An entry alone on its line takes the line, and a
/// comment on it, along; one that shares its line leaves the rest of it.
/// Returns whether there was one.
fn unlistMultilineArray(
    a: Allocator,
    lines: *LineList,
    kl: usize,
    lb: usize,
    sec_end: usize,
    package: []const u8,
) !bool {
    var close, var close_col = closingBracket(lines.items, kl, sec_end) orelse
        return error.UnterminatedArray; // leave the file alone

    var removed = false;
    var i = kl;
    while (i <= close) {
        const line = lines.items[i];
        const from = if (i == kl) lb + 1 else 0;
        var entries = EntryIterator.init(line, from, if (i == close) close_col else line.len);
        const q = while (entries.next()) |q| {
            if (deps.samePackage(line[q.start..q.end], package)) break q;
        } else {
            i += 1;
            continue;
        };
        removed = true;

        // The entry goes with its comma and the space after it. Without a
        // comma it is the array's last entry, and the one before it loses its.
        var head = line[0 .. q.start - 1];
        var tail = std.mem.trimStart(u8, line[q.end + 1 ..], " \t");
        if (std.mem.startsWith(u8, tail, ",")) {
            tail = std.mem.trimStart(u8, tail[1..], " \t");
        } else {
            const before = std.mem.trimEnd(u8, head, " \t");
            if (std.mem.endsWith(u8, before, ",")) head = before[0 .. before.len - 1];
        }
        // A comment keeps the space before it.
        const comment = std.mem.startsWith(u8, tail, "#");
        if (comment) head = std.mem.trimEnd(u8, head, " \t");
        const gap: []const u8 = if (comment) "  " else "";
        const rest = std.mem.trimEnd(u8, try a.print("{s}{s}{s}", .{ head, gap, tail }), " \t");

        if (i != kl and i != close and code(rest).len == 0) {
            _ = lines.orderedRemove(i);
            close -= 1;
            continue;
        }
        lines.items[i] = rest;
        if (i == close) {
            close_col = findUnquoted(rest, 0, ']').?;
            // A ']' left alone on its line lines up with the key.
            if (std.mem.trim(u8, rest[0..close_col], " \t").len == 0) {
                lines.items[i] = try a.print(
                    "{s}{s}",
                    .{ indentOf(lines.items[kl]), rest[close_col..] },
                );
                close_col = indentOf(lines.items[kl]).len;
            }
        }
        // The same line again: it may hold the package twice.
    }
    return removed;
}

fn joinLines(a: Allocator, lines: *LineList, trailing_newline: bool) ![]const u8 {
    const body = try std.mem.join(a, "\n", lines.items);
    if (trailing_newline) return a.print("{s}\n", .{body});
    return body;
}

/// Appends `\n[section]\nkey = [\n    "spec",\n]` at the end of the document.
fn appendNewBlock(
    a: Allocator,
    lines: *LineList,
    section: []const u8,
    key: []const u8,
    spec: []const u8,
) !void {
    if (lines.last()) |l| if (l.len != 0) try lines.append(a, ""); // blank separator line
    try lines.append(a, try a.print("[{s}]", .{section}));
    try insertKeyBlock(a, lines, lines.items.len, key, spec);
}

/// Inserts `key = [\n    "spec",\n]` at line index `at`.
fn insertKeyBlock(
    a: Allocator,
    lines: *LineList,
    at: usize,
    key: []const u8,
    spec: []const u8,
) !void {
    const lhs = if (std.mem.findScalar(u8, key, '.') != null) try tomlString(a, key) else key;
    try lines.insert(a, at, try a.print("{s} = [", .{lhs}));
    try lines.insert(a, at + 1, try a.print("    {s},", .{try tomlString(a, spec)}));
    try lines.insert(a, at + 2, "]");
}

/// Edits a single-line array `key = [ ... ]` on line `kl`; `lb`/`rb` are the
/// indexes of its brackets. Entries other than a replaced one keep their text.
fn editInlineArray(
    a: Allocator,
    lines: *LineList,
    kl: usize,
    lb: usize,
    rb: usize,
    spec: []const u8,
) !void {
    const line = lines.items[kl];
    const inner = line[lb + 1 .. rb];
    const new_entry = try tomlString(a, spec);

    var entries: std.ArrayList([]const u8) = .empty;
    var replaced = false;
    var start: usize = 0;
    while (start <= inner.len) {
        const end = findUnquoted(inner, start, ',') orelse inner.len;
        const p = std.mem.trim(u8, inner[start..end], " \t");
        start = end + 1;
        if (p.len == 0) continue;
        var it = EntryIterator.init(p, 0, p.len);
        const val = if (it.next()) |q| p[q.start..q.end] else "";
        if (!replaced and deps.samePackageAndMarker(val, spec)) {
            try entries.append(a, new_entry);
            replaced = true;
        } else {
            try entries.append(a, p);
        }
    }
    if (!replaced) try entries.append(a, new_entry);

    const joined = try std.mem.join(a, ", ", entries.items);
    lines.items[kl] = try a.print("{s}{s}{s}", .{ line[0 .. lb + 1], joined, line[rb..] });
}

/// The string entries of an array on one line, `line[from..to]`: the pieces
/// between unquoted commas that are a quoted string. Comments and inline
/// tables (`{include-group = "dev"}`) are not entries.
const EntryIterator = struct {
    line: []const u8,
    pos: usize,
    to: usize,

    /// Where an entry's text is in `line`, quotes excluded.
    const Span = struct { start: usize, end: usize };

    fn init(line: []const u8, from: usize, to: usize) EntryIterator {
        return .{
            .line = line,
            .pos = from,
            .to = @min(to, findUnquoted(line, from, '#') orelse line.len),
        };
    }

    fn next(it: *EntryIterator) ?Span {
        while (it.pos < it.to) {
            const piece_end = @min(findUnquoted(it.line, it.pos, ',') orelse it.to, it.to);
            const piece = it.line[it.pos..piece_end];
            const offset = it.pos;
            it.pos = piece_end + 1;
            const lead = piece.len - std.mem.trimStart(u8, piece, " \t").len;
            if (lead == piece.len or (piece[lead] != '"' and piece[lead] != '\'')) continue;
            const q = quotedSpan(piece[lead..]) orelse continue;
            return .{ .start = offset + lead + q.start, .end = offset + lead + q.end };
        }
        return null;
    }
};

/// Edits a multi-line array opened at column `lb` of line `kl`: replaces the
/// entry for the same package in place (keeping its comma and comment), else
/// appends one before the `]`, which may share a line with the last entry.
fn editMultilineArray(
    a: Allocator,
    lines: *LineList,
    kl: usize,
    lb: usize,
    sec_end: usize,
    spec: []const u8,
) !void {
    const new_entry = try tomlString(a, spec);

    const close, const close_col = closingBracket(lines.items, kl, sec_end) orelse
        return error.UnterminatedArray; // leave the file alone

    // Try to replace an existing entry with the same package.
    var last: ?struct { line: usize, end: usize } = null;
    var i = kl;
    while (i <= close) : (i += 1) {
        const line = lines.items[i];
        const from = if (i == kl) lb + 1 else 0;
        var entries = EntryIterator.init(line, from, if (i == close) close_col else line.len);
        const part = std.mem.trimEnd(u8, line[from..entries.to], " \t\r");
        if (part.len > 0) last = .{ .line = i, .end = from + part.len - 1 };
        while (entries.next()) |q| {
            if (deps.samePackageAndMarker(line[q.start..q.end], spec)) {
                lines.items[i] = try a.print(
                    "{s}{s}{s}",
                    .{ line[0 .. q.start - 1], new_entry, line[q.end + 1 ..] },
                );
                return;
            }
        }
    }

    // No match: append a new entry. Use the indentation of an existing entry
    // on a line of its own, or the key-line indent + 4 spaces.
    const indent = if (last != null and last.?.line != kl and last.?.line != close)
        indentOf(lines.items[last.?.line])
    else
        try a.print("{s}    ", .{indentOf(lines.items[kl])});

    const close_line = lines.items[close];
    const head = std.mem.trimEnd(u8, close_line[0..close_col], " \t");
    if (std.mem.trim(u8, head, " \t").len > 0) {
        // The last entry shares its line with ']' (`    "b"]`): give the
        // bracket a line of its own after the new entry.
        lines.items[close] = if (std.mem.endsWith(u8, head, ",")) head else try a.print(
            "{s},",
            .{head},
        );
        try lines.insert(a, close + 1, try a.print("{s}{s},", .{ indent, new_entry }));
        try lines.insert(
            a,
            close + 2,
            try a.print("{s}{s}", .{ indentOf(lines.items[kl]), close_line[close_col..] }),
        );
        return;
    }

    // Ensure the previous last entry carries a trailing comma (before any
    // comment) so the array stays valid once another element follows it.
    if (last) |le| {
        const line = lines.items[le.line];
        const after = line[le.end + 1 ..];
        if (line[le.end] != ',') {
            lines.items[le.line] = try a.print("{s},{s}", .{ line[0 .. le.end + 1], after });
        }
    }

    try lines.insert(a, close, try a.print("{s}{s},", .{ indent, new_entry }));
}

// ============================ Tests ============================
const testing = std.testing;

test "pyproject: a commented-out entry is neither matched nor edited" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\[project]
        \\dependencies = [
        \\    "requests",
        \\    # "flask",
        \\]
        \\
    ;
    const out = (try editPyproject(a, src, "project", "dependencies", "flask>=3", false)).?;
    try testing.expectEqualStrings(
        \\[project]
        \\dependencies = [
        \\    "requests",
        \\    # "flask",
        \\    "flask>=3",
        \\]
        \\
    , out);
}

test "pyproject: entries on the bracket line and several per line are matched" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\[project]
        \\dependencies = ["requests",
        \\    "six", "idna",
        \\]
        \\
    ;
    const bumped = (try editPyproject(a, src, "project", "dependencies", "requests>=2", false)).?;
    try testing.expectEqualStrings(
        \\[project]
        \\dependencies = ["requests>=2",
        \\    "six", "idna",
        \\]
        \\
    , bumped);
    const idna = (try editPyproject(a, src, "project", "dependencies", "idna>=3", false)).?;
    try testing.expect(std.mem.find(u8, idna, "\"six\", \"idna>=3\",") != null);
    try testing.expect(std.mem.count(u8, idna, "idna") == 1);
}

// --- pyproject (pure, no I/O) ---

test "pyproject: appends a runtime dep to a multi-line [project].dependencies" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\[project]
        \\name = "demo"
        \\dependencies = [
        \\    "requests>=2.28",
        \\]
        \\
        \\[tool.ruff]
        \\line-length = 100
        \\
    ;
    const out = (try editPyproject(a, src, "project", "dependencies", "flask>=3.0", false)).?;
    try testing.expect(std.mem.find(u8, out, "\"flask>=3.0\",") != null);
    try testing.expect(std.mem.find(u8, out, "\"requests>=2.28\",") != null);
    // Unrelated table preserved.
    try testing.expect(std.mem.find(u8, out, "line-length = 100") != null);
    // Appended after the existing entry but still inside the [project] table
    // (before the [tool.ruff] section).
    try testing.expect(
        std.mem.find(u8, out, "requests>=2.28").? < std.mem.find(u8, out, "flask>=3.0").?,
    );
    try testing.expect(
        std.mem.find(u8, out, "flask>=3.0").? < std.mem.find(u8, out, "[tool.ruff]").?,
    );
}

test "pyproject keeps includes when adding and removing a package of the same name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "[dependency-groups]\n\"test-utils\" = [{include-group = \"leaf\"}]\nleaf = [\"widget\"]\n";
    const added = (try editPyproject(a, text, "dependency-groups", "test_utils", "leaf", true)).?;
    try testing.expect(std.mem.find(u8, added, "{include-group = \"leaf\"}, \"leaf\"") != null);
    const removed = (try unlistPyproject(a, added, "dependency-groups", "test.utils", "leaf")).?;
    try testing.expectEqualStrings(text, removed);
    const dotted = (try editPyproject(a, text, "dependency-groups", "new.group", "python", true)).?;
    try testing.expect(std.mem.find(u8, dotted, "\"new.group\" = [") != null);
}

test "pyproject: replaces an existing runtime dep (updates the pin)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\[project]
        \\dependencies = [
        \\    "flask>=2.0",
        \\    "numpy",
        \\]
        \\
    ;
    const out = (try editPyproject(a, src, "project", "dependencies", "flask==3.1", false)).?;
    try testing.expect(std.mem.find(u8, out, "flask==3.1") != null);
    try testing.expect(std.mem.find(u8, out, "flask>=2.0") == null);
    try testing.expect(std.mem.find(u8, out, "\"numpy\"") != null);
}

test "pyproject: fills an empty inline array" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\[project]
        \\dependencies = []
        \\
    ;
    const out = (try editPyproject(a, src, "project", "dependencies", "rich", false)).?;
    try testing.expect(std.mem.find(u8, out, "dependencies = [\"rich\"]") != null);
}

test "pyproject: dev dep creates [dependency-groups] at EOF when absent" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\[project]
        \\name = "demo"
        \\dependencies = []
        \\
    ;
    const out = (try editPyproject(a, src, "dependency-groups", "dev", "pytest>=8", true)).?;
    try testing.expect(std.mem.find(u8, out, "[dependency-groups]") != null);
    try testing.expect(std.mem.find(u8, out, "dev = [") != null);
    try testing.expect(std.mem.find(u8, out, "\"pytest>=8\",") != null);
}

test "pyproject: dev dep adds the dev key under an existing [dependency-groups]" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\[project]
        \\name = "demo"
        \\
        \\[dependency-groups]
        \\test = ["coverage"]
        \\
    ;
    const out = (try editPyproject(a, src, "dependency-groups", "dev", "pytest", true)).?;
    // Only one [dependency-groups] header (no duplicate table).
    const first = std.mem.find(u8, out, "[dependency-groups]").?;
    try testing.expect(std.mem.findPos(u8, out, first + 1, "[dependency-groups]") == null);
    try testing.expect(std.mem.find(u8, out, "dev = [") != null);
    try testing.expect(std.mem.find(u8, out, "coverage") != null);
}

test "pyproject: runtime fallback returns null when no [project] table" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\[build-system]
        \\requires = ["hatchling"]
        \\
    ;
    const out = try editPyproject(a, src, "project", "dependencies", "flask", false);
    try testing.expect(out == null);
}

test "pyproject: appends a comma to a comma-less last entry before inserting" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\[project]
        \\dependencies = [
        \\    "requests"
        \\]
        \\
    ;
    const out = (try editPyproject(a, src, "project", "dependencies", "flask", false)).?;
    try testing.expect(std.mem.find(u8, out, "\"requests\",") != null);
    try testing.expect(std.mem.find(u8, out, "\"flask\",") != null);
}

test "pyproject: inline array entries may hold brackets and commas" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = "[project]\ndependencies = [\"uvicorn[standard]>=0.20\", 'numpy>=1.26, <2'] # pinned\n";

    const replaced = (try editPyproject(a, src, "project", "dependencies", "numpy>=2", false)).?;
    try testing.expectEqualStrings(
        "[project]\ndependencies = [\"uvicorn[standard]>=0.20\", \"numpy>=2\"] # pinned\n",
        replaced,
    );

    const extra = (try editPyproject(a, src, "project", "dependencies", "uvicorn>=0.30", false)).?;
    try testing.expectEqualStrings(
        "[project]\ndependencies = [\"uvicorn>=0.30\", 'numpy>=1.26, <2'] # pinned\n",
        extra,
    );

    const appended = (try editPyproject(a, src, "project", "dependencies", "flask", false)).?;
    try testing.expectEqualStrings(
        "[project]\ndependencies = [\"uvicorn[standard]>=0.20\", 'numpy>=1.26, <2', \"flask\"] # pinned\n",
        appended,
    );
}

test "pyproject: replacing a multi-line entry keeps its comma and comment" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\[project]
        \\dependencies = [
        \\    "torch==2.1",  # cu121 on this node
        \\    "numpy"  # last, no comma
        \\]
        \\
    ;
    const torch = (try editPyproject(a, src, "project", "dependencies", "torch==2.2", false)).?;
    try testing.expect(
        std.mem.find(u8, torch, "    \"torch==2.2\",  # cu121 on this node\n") != null,
    );

    // Appending gives the comma-less last entry a comma before its comment.
    const flask = (try editPyproject(a, src, "project", "dependencies", "flask", false)).?;
    try testing.expect(
        std.mem.find(u8, flask, "    \"numpy\",  # last, no comma\n    \"flask\",\n]") != null,
    );
}

test "pyproject: a ']' sharing the last entry's line gets its own line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = "[project]\ndependencies = [\n    \"requests\",\n    \"six\"]\n";
    const out = (try editPyproject(a, src, "project", "dependencies", "flask", false)).?;
    try testing.expectEqualStrings(
        "[project]\ndependencies = [\n    \"requests\",\n    \"six\",\n    \"flask\",\n]\n",
        out,
    );

    // An entry on the ']' line can still be replaced in place.
    const six = (try editPyproject(a, src, "project", "dependencies", "six>=1.16", false)).?;
    try testing.expectEqualStrings(
        "[project]\ndependencies = [\n    \"requests\",\n    \"six>=1.16\"]\n",
        six,
    );
}

test "pyproject: specs with double quotes are escaped" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = (try editPyproject(
        a,
        "[project]\ndependencies = []\n",
        "project",
        "dependencies",
        "tomli; python_version < \"3.11\"",
        false,
    )).?;
    try testing.expectEqualStrings(
        "[project]\ndependencies = [\"tomli; python_version < \\\"3.11\\\"\"]\n",
        out,
    );
}

test "pyproject: a table header may carry a comment" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\[project]
        \\name = "demo"
        \\
        \\[dependency-groups]  # PEP 735
        \\test = ["coverage"]
        \\
        \\[tool.foo] # tool config
        \\dependencies = ["bar"]
        \\
    ;
    const dev = (try editPyproject(a, src, "dependency-groups", "dev", "pytest", true)).?;
    // The existing table gets the key; no second [dependency-groups] table.
    try testing.expect(
        std.mem.findPos(
            u8,
            dev,
            std.mem.find(u8, dev, "[dependency-groups]").? + 1,
            "[dependency-groups]",
        ) == null,
    );
    try testing.expect(
        std.mem.find(
            u8,
            dev,
            "[dependency-groups]  # PEP 735\ndev = [\n    \"pytest\",\n]",
        ) != null,
    );

    // [project] ends at the commented header: [tool.foo] is not edited.
    const runtime_dep = (try editPyproject(a, src, "project", "dependencies", "flask", false)).?;
    try testing.expect(std.mem.find(u8, runtime_dep, "dependencies = [\"bar\"]") != null);
    try testing.expect(
        std.mem.find(
            u8,
            runtime_dep,
            "[project]\ndependencies = [\n    \"flask\",\n]\nname",
        ) != null,
    );
}

test "pyproject: a missing or empty file gets just the new table" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const out = (try editPyproject(
        arena.allocator(),
        "",
        "dependency-groups",
        "dev",
        "pytest",
        true,
    )).?;
    try testing.expectEqualStrings("[dependency-groups]\ndev = [\n    \"pytest\",\n]\n", out);
}

test "pyproject: an unterminated array is left alone" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const src = "[project]\ndependencies = [\n    \"requests\",\n";
    try testing.expectError(
        error.UnterminatedArray,
        editPyproject(arena.allocator(), src, "project", "dependencies", "flask", false),
    );
}

// --- requirements.txt (I/O via runtime) ---

test "requirements: append then replace de-dups by package name" {
    const a = testing.allocator;
    const io = testing.io;
    const cwd = Io.Dir.cwd();
    const path = ".zig-cache/tmp/zenv-manifest-req.txt";
    cwd.deleteFile(io, path) catch {};
    defer cwd.deleteFile(io, path) catch {};

    try cwd.writeFile(io, .{ .sub_path = path, .data = "# deps\nrequests\n" });
    try addToRequirementsTxt(a, io, path, "flask>=3.0");
    {
        const c = try cwd.readFileAlloc(io, path, a, .limited(max_file_size));
        defer a.free(c);
        try testing.expect(std.mem.find(u8, c, "# deps") != null);
        try testing.expect(std.mem.find(u8, c, "requests") != null);
        try testing.expect(std.mem.find(u8, c, "flask>=3.0") != null);
    }
    // Re-add flask with a different pin: replace, not duplicate.
    try addToRequirementsTxt(a, io, path, "flask==3.1");
    {
        const c = try cwd.readFileAlloc(io, path, a, .limited(max_file_size));
        defer a.free(c);
        try testing.expect(std.mem.find(u8, c, "flask==3.1") != null);
        try testing.expect(std.mem.find(u8, c, "flask>=3.0") == null);
        // exactly one flask line
        try testing.expect(std.mem.find(u8, c, "flask") == std.mem.findLast(u8, c, "flask"));
    }
}

test "requirements: a replaced line keeps its comment; names match per PEP 503" {
    const a = testing.allocator;
    const io = testing.io;
    const cwd = Io.Dir.cwd();
    const path = ".zig-cache/tmp/zenv-manifest-req-comment.txt";
    cwd.deleteFile(io, path) catch {};
    defer cwd.deleteFile(io, path) catch {};

    try cwd.writeFile(io, .{ .sub_path = path, .data = "Flask_Login==0.5  # auth\nrequests\n" });
    try addToRequirementsTxt(a, io, path, "flask-login>=0.6");
    const c = try cwd.readFileAlloc(io, path, a, .limited(max_file_size));
    defer a.free(c);
    try testing.expectEqualStrings("flask-login>=0.6  # auth\nrequests\n", c);
}

test "requirements: creates the file when missing" {
    const a = testing.allocator;
    const io = testing.io;
    const cwd = Io.Dir.cwd();
    const path = ".zig-cache/tmp/zenv-manifest-req-new.txt";
    cwd.deleteFile(io, path) catch {};
    defer cwd.deleteFile(io, path) catch {};

    try addToRequirementsTxt(a, io, path, "numpy");
    const c = try cwd.readFileAlloc(io, path, a, .limited(max_file_size));
    defer a.free(c);
    try testing.expectEqualStrings("numpy\n", c);

    // Blank lines are kept; a missing final newline is added.
    try cwd.writeFile(io, .{ .sub_path = path, .data = "a\n\nb" });
    try addToRequirementsTxt(a, io, path, "c");
    const c2 = try cwd.readFileAlloc(io, path, a, .limited(max_file_size));
    defer a.free(c2);
    try testing.expectEqualStrings("a\n\nb\nc\n", c2);
}

// --- zenv.json (I/O via runtime) ---

test "zenv.json: adds to dependencies and dev_dependencies, preserving order" {
    const a = testing.allocator;
    const io = testing.io;
    const cwd = Io.Dir.cwd();
    const path = ".zig-cache/tmp/zenv-manifest.json";
    cwd.deleteFile(io, path) catch {};
    defer cwd.deleteFile(io, path) catch {};

    try cwd.writeFile(io, .{ .sub_path = path, .data =
        \\{
        \\  "base_dir": ".zenv",
        \\  "demo": {
        \\    "target_machines": ["*"],
        \\    "dependencies": ["requests"]
        \\  }
        \\}
    });

    try addToZenvJson(a, io, path, "demo", "flask>=3.0", false);
    try addToZenvJson(a, io, path, "demo", "pytest", true);
    // Re-add flask with a new pin -> replace in place.
    try addToZenvJson(a, io, path, "demo", "flask==3.1", false);

    const c = try cwd.readFileAlloc(io, path, a, .limited(max_file_size));
    defer a.free(c);
    try testing.expect(std.mem.find(u8, c, "\"requests\"") != null);
    try testing.expect(std.mem.find(u8, c, "\"flask==3.1\"") != null);
    try testing.expect(std.mem.find(u8, c, "flask>=3.0") == null);
    try testing.expect(std.mem.find(u8, c, "\"dev_dependencies\"") != null);
    try testing.expect(std.mem.find(u8, c, "\"pytest\"") != null);
    // base_dir still precedes the env (key order preserved).
    try testing.expect(std.mem.find(u8, c, "base_dir").? < std.mem.find(u8, c, "demo").?);

    // Re-parse to confirm it's still valid JSON with the expected shape.
    var parsed = try json.parseFromSlice(json.Value, a, c, .{});
    defer parsed.deinit();
    const demo = parsed.value.object.get("demo").?;
    try testing.expectEqual(@as(usize, 2), demo.object.get("dependencies").?.array.items.len);
    try testing.expectEqual(@as(usize, 1), demo.object.get("dev_dependencies").?.array.items.len);
}

test "zenv.json: add and a new env keep comments and layout" {
    const a = testing.allocator;
    const io = testing.io;
    const cwd = Io.Dir.cwd();
    const path = ".zig-cache/tmp/zenv-manifest-comments.json";
    cwd.deleteFile(io, path) catch {};
    defer cwd.deleteFile(io, path) catch {};

    try cwd.writeFile(io, .{ .sub_path = path, .data =
        \\{
        \\    // envs live next to the code
        \\    "base_dir": ".zenv",
        \\    "demo": {
        \\        "target_machines": ["*"], // anywhere
        \\        "dependencies": [
        \\            "requests" /* http */
        \\        ]
        \\    } // demo
        \\}
        \\
    });

    try addToZenvJson(a, io, path, "demo", "flask", false);
    try addToZenvJson(a, io, path, "demo", "requests>=2", false);
    try addToZenvJson(a, io, path, "demo", "pytest", true);
    try testing.expect(try addEnvToZenvJson(a, io, path, "new",
        \\{
        \\  "base_dir": ".zenv",
        \\  "new": {
        \\    "target_machines": ["*"]
        \\  }
        \\}
    ));

    const c = try cwd.readFileAlloc(io, path, a, .limited(max_file_size));
    defer a.free(c);
    try testing.expectEqualStrings(
        \\{
        \\    // envs live next to the code
        \\    "base_dir": ".zenv",
        \\    "demo": {
        \\        "target_machines": ["*"], // anywhere
        \\        "dependencies": [
        \\            "requests>=2", /* http */
        \\            "flask"
        \\        ],
        \\        "dev_dependencies": ["pytest"]
        \\    }, // demo
        \\    "new": {
        \\        "target_machines": ["*"]
        \\    }
        \\}
        \\
    , c);
}

test "zenv.json: a non-array dependencies value is replaced by the new array" {
    const a = testing.allocator;
    const io = testing.io;
    const cwd = Io.Dir.cwd();
    const path = ".zig-cache/tmp/zenv-manifest-bad-deps.json";
    cwd.deleteFile(io, path) catch {};
    defer cwd.deleteFile(io, path) catch {};

    try cwd.writeFile(io, .{ .sub_path = path, .data =
        \\{ "base_dir": ".zenv", "demo": { "dependencies": "requests", "target_machines": ["*"] } }
    });
    try addToZenvJson(a, io, path, "demo", "flask", false);
    const c = try cwd.readFileAlloc(io, path, a, .limited(max_file_size));
    defer a.free(c);
    var parsed = try json.parseFromSlice(json.Value, a, c, .{});
    defer parsed.deinit();
    const demo = parsed.value.object.get("demo").?.object;
    try testing.expectEqualStrings("dependencies", demo.keys()[0]); // stays in place
    try testing.expectEqualStrings("flask", demo.get("dependencies").?.array.items[0].string);
}

test "zenv.json: addEnvToZenvJson appends a new env and refuses an existing one" {
    const a = testing.allocator;
    const io = testing.io;
    const cwd = Io.Dir.cwd();
    const path = ".zig-cache/tmp/zenv-manifest-add-env.json";
    cwd.deleteFile(io, path) catch {};
    defer cwd.deleteFile(io, path) catch {};

    const original =
        \\{ "base_dir": "envs", "old": { "target_machines": ["*"], "dependencies": ["requests"] } }
    ;
    try cwd.writeFile(io, .{ .sub_path = path, .data = original });
    const template =
        \\{ "base_dir": ".zenv", "new": { "target_machines": ["*"], "description": "d" } }
    ;

    try testing.expect(!try addEnvToZenvJson(a, io, path, "old", template));
    const unchanged = try cwd.readFileAlloc(io, path, a, .limited(max_file_size));
    defer a.free(unchanged);
    try testing.expectEqualStrings(original, unchanged);

    try testing.expect(try addEnvToZenvJson(a, io, path, "new", template));
    const c = try cwd.readFileAlloc(io, path, a, .limited(max_file_size));
    defer a.free(c);
    var parsed = try json.parseFromSlice(json.Value, a, c, .{});
    defer parsed.deinit();
    const keys = parsed.value.object.keys();
    try testing.expectEqual(@as(usize, 3), keys.len);
    try testing.expectEqualStrings("new", keys[2]); // appended after the existing envs
    try testing.expectEqualStrings(
        "envs",
        parsed.value.object.get("base_dir").?.string,
    ); // file's own base_dir kept
    try testing.expectEqualStrings(
        "d",
        parsed.value.object.get("new").?.object.get("description").?.string,
    );
    try testing.expectEqual(
        @as(usize, 1),
        parsed.value.object.get("old").?.object.get("dependencies").?.array.items.len,
    );

    try cwd.writeFile(io, .{ .sub_path = path, .data = "[1, 2]" });
    try testing.expectError(error.InvalidFormat, addEnvToZenvJson(a, io, path, "new", template));
}

// --- removal ---

test "pyproject: removing an entry alone on its line takes the line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\[project]
        \\dependencies = [
        \\    "requests>=2.28",
        \\    "Flask[async]>=3",  # web
        \\    # "flask-login",
        \\    "numpy"
        \\]
        \\
        \\[dependency-groups]
        \\dev = ["pytest", "flask"]
        \\
    ;
    try testing.expectEqualStrings(
        \\[project]
        \\dependencies = [
        \\    "requests>=2.28",
        \\    # "flask-login",
        \\    "numpy"
        \\]
        \\
        \\[dependency-groups]
        \\dev = ["pytest", "flask"]
        \\
    , (try unlistPyproject(a, src, "project", "dependencies", "flask")).?);
    // The last entry has no comma; the one before it keeps its own.
    try testing.expectEqualStrings(
        \\[project]
        \\dependencies = [
        \\    "requests>=2.28",
        \\    "Flask[async]>=3",  # web
        \\    # "flask-login",
        \\]
        \\
        \\[dependency-groups]
        \\dev = ["pytest", "flask"]
        \\
    , (try unlistPyproject(a, src, "project", "dependencies", "numpy==2")).?);
    try testing.expect(std.mem.find(
        u8,
        (try unlistPyproject(a, src, "dependency-groups", "dev", "Flask")).?,
        "dev = [\"pytest\"]\n",
    ) != null);

    // Not recorded there: a commented-out entry, another table, a missing key.
    try testing.expect(try unlistPyproject(a, src, "project", "dependencies", "flask-login") == null);
    try testing.expect(try unlistPyproject(a, src, "project", "dependencies", "pytest") == null);
    try testing.expect(try unlistPyproject(a, src, "dependency-groups", "demo", "pytest") == null);
    try testing.expect(try unlistPyproject(a, src, "tool", "dependencies", "flask") == null);
}

test "pyproject: removing an entry that shares its line keeps the rest" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = "[project]\ndependencies = [\"requests\",\n    \"six\", \"idna\",  # misc\n    \"rich\", \"six\"]\n";
    try testing.expectEqualStrings(
        "[project]\ndependencies = [\n    \"six\", \"idna\",  # misc\n    \"rich\", \"six\"]\n",
        (try unlistPyproject(a, src, "project", "dependencies", "requests")).?,
    );
    try testing.expectEqualStrings(
        "[project]\ndependencies = [\"requests\",\n    \"six\",  # misc\n    \"rich\", \"six\"]\n",
        (try unlistPyproject(a, src, "project", "dependencies", "idna")).?,
    );
    // Both entries for the package go, and the entry left last loses its comma.
    try testing.expectEqualStrings(
        "[project]\ndependencies = [\"requests\",\n    \"idna\",  # misc\n    \"rich\"]\n",
        (try unlistPyproject(a, src, "project", "dependencies", "six")).?,
    );

    // A ']' left alone lines up with the key; an emptied array stays.
    try testing.expectEqualStrings(
        "[project]\ndependencies = [\n]\n",
        (try unlistPyproject(a, "[project]\ndependencies = [\n    \"six\"]\n", "project", "dependencies", "six")).?,
    );
    try testing.expectEqualStrings(
        "[project]\ndependencies = [] # none\n",
        (try unlistPyproject(a, "[project]\ndependencies = ['six>=1, <2'] # none\n", "project", "dependencies", "six")).?,
    );
    try testing.expectError(
        error.UnterminatedArray,
        unlistPyproject(a, "[project]\ndependencies = [\n    \"six\",\n", "project", "dependencies", "six"),
    );
}

test "requirements: remove drops every entry for the package, with its continuation lines" {
    const a = testing.allocator;
    const io = testing.io;
    const cwd = Io.Dir.cwd();
    const path = ".zig-cache/tmp/zenv-manifest-req-remove.txt";
    cwd.deleteFile(io, path) catch {};
    defer cwd.deleteFile(io, path) catch {};

    try testing.expect(!try removeFromRequirementsTxt(a, io, path, "flask", .remove));

    const original =
        \\# deps
        \\-r base.txt
        \\Flask_Login==0.5  # auth
        \\flask==3.0 \
        \\    --hash=sha256:aa \
        \\    --hash=sha256:bb
        \\
        \\numpy<2; python_version<'3.9'
        \\numpy>=2; python_version>='3.9'
        \\
    ;
    try cwd.writeFile(io, .{ .sub_path = path, .data = original });

    // A check finds the entry and leaves the file alone.
    try testing.expect(try removeFromRequirementsTxt(a, io, path, "flask", .check));
    try testing.expect(!try removeFromRequirementsTxt(a, io, path, "requests", .remove));
    {
        const c = try cwd.readFileAlloc(io, path, a, .limited(max_file_size));
        defer a.free(c);
        try testing.expectEqualStrings(original, c);
    }

    try testing.expect(try removeFromRequirementsTxt(a, io, path, "Flask>=2", .remove));
    try testing.expect(try removeFromRequirementsTxt(a, io, path, "numpy", .remove));
    const c = try cwd.readFileAlloc(io, path, a, .limited(max_file_size));
    defer a.free(c);
    try testing.expectEqualStrings("# deps\n-r base.txt\nFlask_Login==0.5  # auth\n\n", c);
}

test "zenv.json: remove keeps comments, layout and valid JSON" {
    const a = testing.allocator;
    const io = testing.io;
    const cwd = Io.Dir.cwd();
    const path = ".zig-cache/tmp/zenv-manifest-remove.json";
    cwd.deleteFile(io, path) catch {};
    defer cwd.deleteFile(io, path) catch {};

    const original =
        \\{
        \\    "base_dir": ".zenv",
        \\    "demo": {
        \\        "target_machines": ["*"], // anywhere
        \\        "dependencies": [
        \\            // http
        \\            "requests>=2", /* pinned */
        \\            "flask", // web
        \\            "rich"
        \\        ],
        \\        "dev_dependencies": ["pytest", "flask", "ruff"]
        \\    }
        \\}
        \\
    ;
    try cwd.writeFile(io, .{ .sub_path = path, .data = original });

    try testing.expect(!try removeFromZenvJson(a, io, path, "demo", "numpy", false, .remove));
    try testing.expect(try removeFromZenvJson(a, io, path, "demo", "flask", false, .check));
    {
        const c = try cwd.readFileAlloc(io, path, a, .limited(max_file_size));
        defer a.free(c);
        try testing.expectEqualStrings(original, c);
    }
    try testing.expectError(
        error.EnvironmentNotFound,
        removeFromZenvJson(a, io, path, "nope", "flask", false, .remove),
    );

    try testing.expect(try removeFromZenvJson(a, io, path, "demo", "Flask==3", false, .remove));
    try testing.expect(try removeFromZenvJson(a, io, path, "demo", "rich", false, .remove));
    try testing.expect(try removeFromZenvJson(a, io, path, "demo", "pytest", true, .remove));
    try testing.expect(try removeFromZenvJson(a, io, path, "demo", "ruff", true, .remove));
    {
        const c = try cwd.readFileAlloc(io, path, a, .limited(max_file_size));
        defer a.free(c);
        try testing.expectEqualStrings(
            \\{
            \\    "base_dir": ".zenv",
            \\    "demo": {
            \\        "target_machines": ["*"], // anywhere
            \\        "dependencies": [
            \\            // http
            \\            "requests>=2" /* pinned */
            \\        ],
            \\        "dev_dependencies": ["flask"]
            \\    }
            \\}
            \\
        , c);
    }

    // The last entry leaves an empty array; a comment keeps its place.
    try testing.expect(try removeFromZenvJson(a, io, path, "demo", "requests", false, .remove));
    try testing.expect(try removeFromZenvJson(a, io, path, "demo", "flask", true, .remove));
    const c = try cwd.readFileAlloc(io, path, a, .limited(max_file_size));
    defer a.free(c);
    try testing.expect(std.mem.find(u8, c, "\"dev_dependencies\": []\n") != null);
    try testing.expect(std.mem.find(u8, c, "// http\n") != null);
    const stripped = try jsonc.strip(a, c);
    defer a.free(stripped);
    var parsed = try json.parseFromSlice(json.Value, a, stripped, .{});
    defer parsed.deinit();
    const demo = parsed.value.object.get("demo").?.object;
    try testing.expectEqual(@as(usize, 0), demo.get("dependencies").?.array.items.len);
}
