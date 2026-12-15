//! Starting a command inside an env, the way `zenv run` does.
//!
//! One interface, `start`, over three adapters, picked per env:
//!   - container: the env runs in a container image, so the runtime starts
//!     a shell there that sources the env's activate.sh and execs the command;
//!   - direct: this process's environment with `zenv-env.json` applied, the
//!     command resolved on the resulting PATH, no shell;
//!   - activate.sh: bash sources the env's activation script, then execs the
//!     command. Used when the direct launch cannot reproduce activation
//!     (activate hooks, a module cache that does not fit) or when
//!     ZENV_RUN_SHELL=1.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const activation = @import("activation.zig");
const container = @import("container.zig");
const envspec = @import("envspec.zig");
const output = @import("output.zig");
const runtime = @import("runtime.zig");
const Ctx = runtime.Ctx;

/// How `start` starts the command: as a child it waits for, or in place of
/// zenv (exec), in which case it returns only if the command did not start.
pub const Mode = enum { wait, replace };

/// Starts `command` inside the environment at `venv_path` with inherited stdio,
/// as `mode` says; with `.wait` it returns the command's `Term`. An env with
/// a container is started in its image (`execInContainer`). Otherwise uses the
/// direct launch when `zenv-env.json` can reproduce activation, else sources
/// activate.sh through bash.
pub fn start(
    ctx: Ctx,
    venv_path: []const u8,
    command: []const u8,
    command_args: []const []const u8,
    mode: Mode,
) !runtime.Term {
    const spec = try loadSpec(ctx, venv_path);
    if (spec.container) |img| {
        return execInContainer(ctx, img, venv_path, command, command_args, mode);
    }
    if (try execDirect(ctx, &spec, command, command_args, mode)) |term| return term;

    const activate_path = try Io.Dir.path.join(
        ctx.arena,
        &.{ venv_path, activation.fileName(.sh) },
    );
    const argv = try buildRunArgv(ctx.arena, activate_path, command, command_args);
    return startCommand(ctx.io, argv, .{}, mode);
}

pub fn loadSpec(ctx: Ctx, path: []const u8) !envspec.Spec {
    const parsed = envspec.read(ctx.arena, ctx.io, path) orelse {
        output.printError(ctx.io, "Cannot read {s}/{s}. Run 'zenv setup' before using this environment.", .{ path, envspec.file_name });
        return error.MissingEnvSpec;
    };
    const spec = parsed.value;
    if (!std.mem.eql(u8, path, spec.venv) or !std.mem.eql(u8, Io.Dir.path.basename(path), spec.name)) {
        output.printError(ctx.io, "The environment at '{s}' was built at '{s}'. Run 'zenv setup' again.", .{ path, spec.venv });
        return error.MissingEnvSpec;
    }
    const has_identity = for (spec.ops) |op| {
        if (op.op == .set and std.mem.eql(u8, op.name, "ZENV_ENV_DIR") and std.mem.eql(u8, op.value, path)) break true;
    } else false;
    if (!has_identity) {
        output.printError(ctx.io, "Missing environment identity at '{s}'. Run 'zenv setup {s}' again.", .{ path, spec.name });
        return error.MissingEnvSpec;
    }
    for (spec.ops) |op| {
        if (!std.mem.eql(u8, op.name, "VIRTUAL_ENV")) continue;
        const cfg = try @import("venv.zig").readCfg(ctx.arena, ctx.io, path);
        const py = try Io.Dir.path.join(ctx.arena, &.{ path, "bin", "python" });
        const in_image = spec.container != null;
        const has_python = if (in_image) runtime.lexists(ctx.io, py) else envspec.isExecutableFile(ctx.io, py);
        const wrong_interpreter = !in_image and cfg.executable != null and
            !std.mem.eql(u8, cfg.executable.?, Io.Dir.cwd().realPathFileAlloc(ctx.io, py, ctx.arena) catch "");
        if (!has_python or wrong_interpreter or cfg.version == null or cfg.home == null or cfg.system_site != in_image) {
            output.printError(ctx.io, "Incomplete Python environment at '{s}'. Rebuild it with 'zenv setup {s}'.", .{ path, spec.name });
            return error.NoPython;
        }
        break;
    }
    return spec;
}

pub fn containerOf(ctx: Ctx, venv_path: []const u8) !?container.Image {
    return (try loadSpec(ctx, venv_path)).container;
}

/// `run_runner` for a container: the activation script is "$1", the command
/// what follows. ZENV_CONTAINER tells activate.sh that it is sourced in the
/// image, where alone it activates a container env.
const container_runner = "[ -r \"$1\" ] || { echo \"zenv: cannot read $1\" >&2; exit 1; }; " ++
    "ZENV_CONTAINER=1; export ZENV_CONTAINER; . \"$1\" || exit $?; shift; " ++
    // The shell's own message would be about `exec`.
    "command -v \"$1\" >/dev/null 2>&1 || { echo \"zenv: $1: command not found\" >&2; exit 127; }; " ++
    "exec \"$@\"";

/// The argv the image runs for `command`: no zenv is needed in there.
fn containerArgv(
    a: Allocator,
    activate_path: []const u8,
    command: []const u8,
    command_args: []const []const u8,
) ![]const []const u8 {
    return std.mem.concat(a, []const u8, &.{
        &.{ "/bin/sh", "-c", container.pick_shell, container_runner, activate_path, command },
        command_args,
    });
}

/// Starts `command` in the env's container image, with the env applied there
/// by its activate.sh. The project, the env directory and the working
/// directory are bound; the host's Python settings stay outside
/// (`container.hostEnv`). Docker gets the terminal only when zenv has one, so
/// pipes into and out of the command keep working.
fn execInContainer(
    ctx: Ctx,
    img: container.Image,
    venv_path: []const u8,
    command: []const u8,
    command_args: []const []const u8,
    mode: Mode,
) !runtime.Term {
    const a = ctx.arena;
    const io = ctx.io;
    const activate_path = try Io.Dir.path.join(a, &.{ venv_path, activation.fileName(.sh) });
    var paths: std.ArrayList([]const u8) = .empty;
    try paths.appendSlice(a, &.{ img.project_dir, venv_path });
    var cmd: container.Command = .{
        .argv = try containerArgv(a, activate_path, command, command_args),
    };
    if (img.runtime == .docker) {
        // Apptainer starts in the host's working directory and binds it;
        // Docker has to be told both. "/" cannot be bound.
        const here = try Io.Dir.cwd().realPathFileAlloc(io, ".", a);
        if (!std.mem.eql(u8, here, "/")) {
            try paths.append(a, here);
            cmd.cwd = here;
        }
        cmd.stdin = true;
        cmd.tty = (Io.File.stdin().isTty(io) catch false) and (Io.File.stdout().isTty(io) catch false);
        if (cmd.tty and ctx.getEnv("TERM") != null) cmd.env = &.{"TERM"};
    }
    cmd.paths = paths.items;
    const argv = try container.hostArgv(a, io, img, cmd);
    var env = try container.hostEnv(a, ctx.env);
    const exe = try envspec.resolveCommand(a, io, argv[0], env.get("PATH")) orelse {
        output.printError(io, "{s}: command not found (the environment runs in {s})", .{ argv[0], img.image });
        return .{ .exited = 127 };
    };
    return startCommand(io, argv, .{ .environ_map = &env, .exe_path = exe }, mode);
}

fn startCommand(
    io: Io,
    argv: []const []const u8,
    opts: runtime.ExecOptions,
    mode: Mode,
) !runtime.Term {
    return switch (mode) {
        .wait => runtime.exec(io, argv, opts),
        .replace => runtime.replace(io, argv, opts),
    };
}

fn execDirect(
    ctx: Ctx,
    spec: *const envspec.Spec,
    command: []const u8,
    command_args: []const []const u8,
    mode: Mode,
) !?runtime.Term {
    const io = ctx.io;
    const allocator = ctx.arena;
    if (ctx.getEnv("ZENV_RUN_SHELL")) |v| {
        if (std.mem.eql(u8, v, "1")) {
            output.debug(io, "run: ZENV_RUN_SHELL=1, using activate.sh", .{});
            return null;
        }
    }
    var child_env = try directEnv(ctx, spec) orelse return null;

    const exe = try envspec.resolveCommand(allocator, io, command, child_env.get("PATH")) orelse {
        // Same status bash's `exec` gives for an unknown command.
        output.printError(io, "{s}: command not found", .{command});
        return .{ .exited = 127 };
    };
    output.debug(io, "run: direct launch of {s}", .{exe});

    const argv = try std.mem.concat(allocator, []const u8, &.{ &.{command}, command_args });
    return startCommand(io, argv, .{ .environ_map = &child_env, .exe_path = exe }, mode) catch |err| {
        if (err == error.InvalidExe) {
            const shell_args = try std.mem.concat(allocator, []const u8, &.{ &.{ "/bin/sh", exe }, command_args });
            return try startCommand(io, shell_args, .{ .environ_map = &child_env }, mode);
        }
        output.printError(io, "Cannot run '{s}': {t}", .{ command, err });
        return .{ .exited = if (err == error.FileNotFound) 127 else 126 };
    };
}

pub fn environ(ctx: Ctx, venv_path: []const u8) !?std.process.Environ.Map {
    const spec = try loadSpec(ctx, venv_path);
    return directEnv(ctx, &spec);
}

fn directEnv(ctx: Ctx, spec: *const envspec.Spec) !?std.process.Environ.Map {
    const io = ctx.io;
    const allocator = ctx.arena;
    const system: ?[]const u8 = if (spec.modules.len > 0) envspec.currentSystem(
        allocator,
        io,
        ctx.env,
    ) catch null else null;
    if (envspec.directReason(spec, system)) |reason| {
        output.debug(io, "run: {s}, using activate.sh", .{reason});
        return null;
    }

    var env = try ctx.env.clone(allocator);
    try envspec.apply(&env, spec);
    return env;
}

const run_runner = "[ -r \"$1\" ] || { echo \"zenv: cannot read $1\" >&2; exit 1; }; " ++
    "source \"$1\" || exit $?; shift; exec \"$@\"";

/// Builds the argv for `zenv run`: the user command and its arguments are passed
/// to `bash -c` as positional parameters, never interpolated into a script. Because
/// bash receives them as distinct argv entries it never re-parses them, so there is
/// no quoting/escaping or command-injection surface (e.g. a backtick or `$VAR` in an
/// argument stays literal). Caller owns the returned slice (free with `allocator.free`);
/// the element strings are borrowed from the inputs and must outlive it.
fn buildRunArgv(
    allocator: Allocator,
    activate_path: []const u8,
    command: []const u8,
    command_args: []const []const u8,
) ![]const []const u8 {
    // `zenv` becomes $0 (used only in any bash error message); activate_path is $1.
    return std.mem.concat(
        allocator,
        []const u8,
        &.{ &.{ "/bin/bash", "-c", run_runner, "zenv", activate_path, command }, command_args },
    );
}

test "buildRunArgv passes command and args through verbatim" {
    const allocator = std.testing.allocator;
    // An argument crafted to trigger shell expansion if it were ever re-parsed.
    const nasty = "`whoami`$HOME \"q\" ; rm -rf /";
    const args = [_][]const u8{ "pip", "install", nasty };
    const argv = try buildRunArgv(allocator, "/envs/foo/activate.sh", "uv", &args);
    defer allocator.free(argv);

    const expected = [_][]const u8{
        "/bin/bash", "-c", run_runner, "zenv",
        "/envs/foo/activate.sh", // $1: sourced
        "uv", // the command
        "pip", "install", nasty, // args, untouched
    };
    try std.testing.expectEqual(expected.len, argv.len);
    for (expected, argv) |e, a| try std.testing.expectEqualStrings(e, a);
}

test "buildRunArgv handles a command with no extra args" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{};
    const argv = try buildRunArgv(allocator, "/a.sh", "python", &args);
    defer allocator.free(argv);

    try std.testing.expectEqual(@as(usize, 6), argv.len);
    try std.testing.expectEqualStrings("python", argv[5]);
}
