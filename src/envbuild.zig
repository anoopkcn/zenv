//! Builds an environment's venv: module loading, interpreter choice, venv
//! creation, pip/uv installs and the user's setup hooks.
//!
//! This replaces the bash setup script zenv used to generate and run. Two
//! steps still go through a shell, by necessity:
//!   - `module purge` / `module load`: `module` is a shell function. One
//!     `bash -c` loads the modules and writes `env -0` snapshots from before
//!     and after; their difference becomes the module cache.
//!   - the user's `setup.commands` / `setup.script`, which are shell code.
//! Child output (pip, uv, Lmod) is merged through one pipe and copied to the
//! terminal and the setup log, as the old script's `exec > >(tee ...) 2>&1` did.
//!
//! A container env is built from the host too. Every child then runs in the
//! image, started through the runtime (`Box`, `place`), and the files setup
//! writes itself go to the env directory, which the image has bound.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Map = std.process.Environ.Map;
const File = std.Io.File;
const runtime = @import("runtime.zig");
const Ctx = runtime.Ctx;
const output = @import("output.zig");
const envspec = @import("envspec.zig");
const venv = @import("venv.zig");
const shell = @import("shell.zig");
const python = @import("python.zig");
const deps = @import("deps.zig");
const config = @import("config.zig");
const cli = @import("cli.zig");
const container = @import("container.zig");
const validation = @import("validation.zig");
const sources = @import("sources.zig");
const Flags = cli.Flags;
const Installer = cli.Installer;

pub const Options = struct {
    env_config: *const config.Env,
    env_name: []const u8,
    /// Absolute venv directory.
    venv_dir: []const u8,
    /// Absolute project directory (where zenv.json is): the cwd for installs
    /// (`--editable` installs `.`) and hooks.
    project_dir: []const u8,
    /// Dependency lines, in requirements.txt syntax; run drops invalid and
    /// duplicate ones.
    deps: []const []const u8,
    flags: Flags,
    /// The project's requires-python, checked against the venv's interpreter
    /// before the venv is made. Null: no check.
    requires_python: ?RequiresPython = null,
    /// Path of the uv that installs run; null: pip. `run` sets it
    /// (`resolveUv`) before modules are purged and loaded: a uv from a module
    /// the env does not load would be gone by then.
    uv: ?[]const u8 = null,
    /// Set by `run` for a container env: its children run in the image.
    box: ?*const Box = null,
};

/// A container build: the image setup's children run in, and what they find
/// there. Such a build loads no modules, takes the image's Python as the base
/// interpreter and lets the venv see the image's packages.
const Box = struct {
    img: container.Image,
    /// Absolute venv directory on the host (bound into the image at the same path).
    venv_dir: []const u8,
    /// Image identity recorded in pyvenv.cfg (`zenv-image`), so a replaced
    /// image recreates the venv even when Python keeps the same path inside it.
    image_id: []const u8,
    /// Host paths bound into the image for every step.
    paths: []const []const u8,
    /// What the runtime itself is started with (`container.hostEnv`).
    host_env: Map,
    /// The environment a command finds in the image (`probe_script`).
    env: Map,
    /// The image's python3, else python; null when its PATH has neither.
    python: ?[]const u8,
};

/// The project's requires-python (see `sources.collect`).
pub const RequiresPython = sources.RequiresPython;

/// Builds the venv for `opts`. Failures are reported before returning
/// error.ProcessError (or a specific error `errors.report` explains).
/// Allocates with `c.arena`.
pub fn run(c: Ctx, options: Options) !void {
    const a = c.arena;
    var opts = options;
    const flags = opts.flags;
    const join = Io.Dir.path.join;

    const in_image = opts.env_config.container != null;
    const source: Source = if (in_image) .image else .modules;
    if (in_image and flags.use_default_python) return fail(
        c,
        "--python cannot be used for '{s}': its container image provides Python.",
        .{opts.env_name},
    );

    info(c, "Setting up environment '{s}' in '{s}'...", .{ opts.env_name, opts.venv_dir });
    const reqs = (try deps.validateDependencies(a, c.io, opts.deps, opts.env_name)).items;
    // A Python-free env installs nothing, so it gets no requirements.txt.
    if (opts.env_config.python) try writeRequirements(c, opts.venv_dir, reqs);

    banner(c, "started");

    // Copy the setup hook first so a bad path fails before any work is done.
    const setup_hook = try copySetupHook(c, opts);

    if (opts.env_config.python) {
        if (flags.use_default_python) info(c, "--python: using only the zenv-pinned Python", .{});
        if (flags.editable) info(c, "--editable: will install the project as an editable package", .{});
        if (flags.no_cache) info(c, "--no-cache: package caches are disabled", .{});
        opts.uv = if (in_image)
            try imageUv(c, flags.installer())
        else
            try resolveUv(c, flags.installer());
        // On the host also for a container build: the host's uv is what runs there.
        if (opts.uv) |uv| {
            info(
                c,
                "Using {s}",
                .{capture(c, null, &.{ uv, "--version" }, null) orelse "uv (version unknown)"},
            );
        } else if (flags.use_pip) {
            info(c, "--pip: installing with pip", .{});
        }
    }

    // The image's own uv settings would change what zenv installs; the
    // host's replace them, and its cache is bound.
    var box: Box = undefined;
    var host_uv: []const Entry = &.{};
    if (opts.env_config.container) |*ct| {
        const settings, const uv_cache = try hostUvSettings(c, opts.uv, flags.no_cache);
        host_uv = settings;
        box = try openBox(c, opts, ct, uv_cache);
        opts.box = &box;
    }

    if (!opts.env_config.python) return runWithoutPython(c, opts, setup_hook);
    const use_uv = opts.uv != null;

    const fallback = if (in_image) null else try fallbackPython(c, opts.env_config, flags);

    // Every child runs in `env`: zenv's own environment, then the module env;
    // for a container build, the image's.
    var env = try (if (opts.box) |b| &b.env else c.env).clone(a);
    if (opts.box != null) for (envspec.container_ops) |op| try envspec.applyOp(&env, op);
    if (in_image and use_uv) try useHostUvSettings(a, &env, host_uv);
    const module_path = try loadModules(c, opts, &env);

    // Packages the venv can use without installing them: the modules' or the
    // image's.
    var module_python: ?Interpreter = null;
    var provided_pkgs: []const Package = &.{};
    if (module_path) |added| {
        module_python = try workingPython(c, &env, added);
        provided_pkgs = try modulePackages(c, &env);
    }

    // The image's interpreter is described now: what the venv is made from
    // also tells whether an existing venv is kept.
    var image_python: ?venv.Interpreter = null;
    var chosen = if (opts.box) |b| blk: {
        const found = try imagePython(c, b, opts.venv_dir, &env);
        image_python = found.interpreter;
        break :blk found.chosen;
    } else try selectPython(
        c,
        &env,
        fallback,
        flags.use_default_python,
        if (module_python) |m| m.path else null,
    );
    info(c, "Selected Python for venv: {s} ({s})", .{ chosen.description, chosen.path });
    if (opts.box) |b| provided_pkgs = try imagePackages(c, b, &env, chosen.path);
    // The module Python's version was read when it was found, the image's
    // when it was described.
    const chosen_version = if (image_python) |i|
        try std.fmt.allocPrint(a, "Python {s}", .{i.version})
    else if (chosen.source == .module)
        module_python.?.version
    else
        capture(c, null, &.{ chosen.path, "--version" }, &env);
    if (chosen_version) |v| {
        chosen.version = std.mem.cutPrefix(u8, std.mem.trim(u8, v, " \n\t\r"), "Python ");
        info(c, "Version: {s}", .{v});
    }
    if (opts.requires_python) |rp| try checkRequiresPython(
        c,
        opts,
        &env,
        chosen,
        chosen_version,
        rp,
    );

    try ensureVenv(
        c,
        opts.venv_dir,
        chosen,
        &env,
        if (image_python) |*i| i else null,
        if (opts.box) |b| b.image_id else null,
    );

    // Activate for everything below.
    const venv_python = try join(a, &.{ opts.venv_dir, "bin", "python" });
    try env.put("VIRTUAL_ENV", opts.venv_dir);
    try env.put("ZENV_ENV_DIR", opts.venv_dir);
    try envspec.applyOp(
        &env,
        .{ .op = .prepend, .name = "PATH", .value = try join(a, &.{ opts.venv_dir, "bin" }) },
    );
    _ = env.orderedRemove("PYTHONHOME");
    // The env's own variables, so installs and hooks see what activation will.
    try applyUserEnv(a, opts, &env);
    keepBytecodeOutOfGit(c, opts.project_dir, env.get("PYTHONPYCACHEPREFIX"));

    if (!use_uv) try seedPip(c, opts.box, &env, venv_python, chosen);

    // Installs write no bytecode; the hooks get back whatever value the env
    // (or zenv.json's `env`) had, as activation will give it.
    const bytecode: ?[]const u8 = if (env.get(
        "PYTHONDONTWRITEBYTECODE",
    )) |v| try a.dupe(u8, v) else null;
    try env.put("PYTHONDONTWRITEBYTECODE", "1");
    // uv's build-isolation subprocesses would inherit the module stack's
    // PYTHONPATH and can pick up stale setuptools plugins from it (e.g. pbr ->
    // ModuleNotFoundError: pkg_resources). uv never needs module packages to
    // resolve or install, so it runs without PYTHONPATH. The pip path keeps it:
    // it uses --no-build-isolation and relies on module-provided build deps.
    var uv_env = try env.clone(a);
    _ = uv_env.orderedRemove("PYTHONPATH");
    const install_env = if (use_uv) &uv_env else &env;

    // uv installs pip only when it is missing (a new venv still gets the
    // current one): `--upgrade` would make uv ask the index for the newest pip
    // on every setup, about 0.1 s.
    info(c, "Ensuring pip is {s} the venv", .{if (use_uv) "in" else "up to date in"});
    const pip_args: []const []const u8 = if (use_uv) &.{"pip"} else &.{
        "--ignore-installed",
        "--upgrade",
        "pip",
    };
    try install(c, opts, venv_python, install_env, pip_args, "installing pip");

    const plan = try planInstall(a, reqs, provided_pkgs, flags.force_deps);
    const provided: []const Package = if (flags.force_deps) &.{} else provided_pkgs;
    try installRequirements(c, opts, venv_python, install_env, plan, provided, source);

    if (flags.editable) try installEditable(c, opts, venv_python, install_env);

    if (bytecode) |v| try env.put(
        "PYTHONDONTWRITEBYTECODE",
        v,
    ) else _ = env.orderedRemove("PYTHONDONTWRITEBYTECODE");
    try runHooks(c, opts, &env, setup_hook);

    // Resolving against the provided packages already reported those used.
    if (plan.overrides.len > 0 and !resolvesAgainstProvided(opts.uv, provided)) {
        try printOverrides(c, opts.box, &env, venv_python, plan.overrides, source);
    }

    banner(c, "completed");
}

/// Makes uv inside a container run with the host's settings `host`: an image
/// sets UV_* for its own build (a read-only cache, overrides, bytecode
/// compilation), which would change what zenv installs.
fn useHostUvSettings(a: Allocator, env: *Map, host: []const Entry) !void {
    var image_vars: std.ArrayList([]const u8) = .empty;
    for (env.keys()) |name| {
        if (std.mem.startsWith(u8, name, "UV_")) try image_vars.append(a, try a.dupe(u8, name));
    }
    for (image_vars.items) |name| _ = env.orderedRemove(name);
    for (host) |e| try env.put(e.name, e.value);
}

/// The host's uv settings for a build in a container: its UV_* variables,
/// and the cache directory uv uses when UV_CACHE_DIR is unset (the image may
/// set its own). Also returns that cache directory, which must be bound.
/// Nothing without `uv`: pip takes the image's settings.
fn hostUvSettings(c: Ctx, uv: ?[]const u8, no_cache: bool) !struct { []const Entry, ?[]const u8 } {
    if (uv == null) return .{ &.{}, null };
    var vars: std.ArrayList(Entry) = .empty;
    for (c.env.keys()) |name| {
        if (std.mem.startsWith(u8, name, "UV_")) try vars.append(c.arena, .{
            .name = name,
            .value = c.env.get(name).?,
        });
    }
    var cache = c.env.get("UV_CACHE_DIR");
    if (cache == null and !no_cache) if (uv) |exe| {
        cache = capture(c, null, &.{ exe, "cache", "dir" }, c.env);
        if (cache) |dir| try vars.append(c.arena, .{ .name = "UV_CACHE_DIR", .value = dir });
    };
    return .{ vars.items, cache };
}

/// The uv a container build installs with: the host's, bound into the image.
/// Only a Linux host's uv can run there; null installs with the image's pip.
fn imageUv(c: Ctx, choice: Installer) !?[]const u8 {
    if (choice == .pip) return null;
    if (builtin.os.tag != .linux) {
        info(c, "Installing with the image's pip: this host's uv cannot run in a Linux image", .{});
        return null;
    }
    return resolveUv(c, choice);
}

/// Prints what a command finds in the image into the file "$1": the image's
/// python3 (else python, else nothing) and the environment, as NUL-separated
/// tokens. Apptainer hands most of the host environment in and Docker none of
/// it, so the environment is read, not guessed.
const probe_script =
    \\py=$(command -v python3 2>/dev/null || command -v python 2>/dev/null) || py=
    \\{ printf 'ZENV:PYTHON\0%s\0ZENV:ENV\0' "$py" && env -0; } > "$1"
;

const Probe = struct { python: ?[]const u8, env: Map };

/// Parses `probe_script`'s file, leaving out the probing shell's own
/// bookkeeping and exported bash functions. SHLVL stays: without it a bash
/// started over ssh takes itself for a remote shell and reads ~/.bashrc.
fn parseProbe(a: Allocator, data: []const u8) !Probe {
    var it = std.mem.splitScalar(u8, data, 0);
    if (!std.mem.eql(u8, it.next() orelse "", "ZENV:PYTHON")) return error.InvalidProbe;
    const py = it.next() orelse return error.InvalidProbe;
    if (!std.mem.eql(u8, it.next() orelse "", "ZENV:ENV")) return error.InvalidProbe;
    var env = Map.init(a);
    while (it.next()) |tok| {
        if (tok.len == 0) continue;
        const eq = std.mem.findScalar(u8, tok, '=') orelse return error.InvalidProbe;
        const name = tok[0..eq];
        if (!Map.validateKeyForPut(name) or isOneOf(name, &.{ "_", "PWD", "OLDPWD" })) continue;
        if (std.mem.startsWith(u8, name, "BASH_FUNC_")) continue;
        try env.put(name, tok[eq + 1 ..]);
    }
    return .{ .python = if (py.len > 0) py else null, .env = env };
}

/// Starts the env's container image for the first time and reads what is in
/// it. `uv_cache` is the host's uv cache directory, bound with the uv binary
/// when uv installs. A Docker image that is not there yet is pulled here, by
/// `docker run`, with its progress shown.
fn openBox(c: Ctx, opts: Options, ct: *const config.Container, uv_cache: ?[]const u8) !Box {
    const a = c.arena;
    const cwd = Io.Dir.cwd();
    const img = try container.fromConfig(a, ct, opts.project_dir);
    info(c, "Building '{s}' in the container image {s} ({t})", .{ opts.env_name, img.image, img.runtime });

    try cwd.createDirPath(c.io, opts.venv_dir);
    var paths: std.ArrayList([]const u8) = .empty;
    try paths.appendSlice(a, &.{ opts.project_dir, opts.venv_dir });
    if (opts.uv) |uv| {
        try paths.append(a, uv);
        if (uv_cache) |dir| {
            // Bound, which needs it to exist.
            cwd.createDirPath(c.io, dir) catch {};
            try paths.append(a, dir);
        }
    }
    var box: Box = .{
        .img = img,
        .venv_dir = opts.venv_dir,
        .image_id = (try container.fingerprint(a, c.io, img.runtime, img.image)) orelse img.image,
        .paths = paths.items,
        .host_env = try container.hostEnv(a, c.env),
        .env = undefined,
        .python = null,
    };

    const out = try Io.Dir.path.join(a, &.{ opts.venv_dir, ".zenv_probe" });
    defer cwd.deleteFile(c.io, out) catch {};
    const argv = try container.hostArgv(a, c.io, img, .{
        .paths = box.paths,
        .cwd = opts.project_dir,
        .argv = &.{ "/bin/sh", "-c", probe_script, "zenv-probe", out },
    });
    const t = try runHere(c, argv, &box.host_env, null);
    if (!t.success()) return fail(
        c,
        "Could not run a command in the container image {s} ({f}); see the output above. zenv needs 'sh' and 'env' in the image.",
        .{ img.image, t },
    );
    const data = cwd.readFileAlloc(c.io, out, a, .limited(64 * 1024 * 1024)) catch |err|
        return fail(c, "Could not read what the container image reported: {t}", .{err});
    const probe = parseProbe(a, data) catch
        return fail(c, "The container image's report is malformed (its 'env' may lack -0).", .{});
    box.env = probe.env;
    box.python = probe.python;
    return box;
}

/// Setup for an env with `"python": false`: modules, a bin/ for the project's
/// own tools, and the hooks; no interpreter, venv or installs. A venv left
/// from when the env had Python is refused rather than taken apart, since its
/// bin/ mixes installed entry points with the user's own files.
fn runWithoutPython(c: Ctx, opts: Options, setup_hook: ?[]const u8) !void {
    const a = c.arena;
    const cwd = Io.Dir.cwd();
    info(c, "\"python\": false: building without a Python venv", .{});
    if (try hasPythonVenv(c, opts.venv_dir)) {
        return fail(
            c,
            "Environment '{s}' still has a Python venv in {s}, but zenv.json now says \"python\": false. Remove it with 'zenv rm {s}', then run 'zenv setup {s}'.",
            .{ opts.env_name, opts.venv_dir, opts.env_name, opts.env_name },
        );
    }

    var env = try (if (opts.box) |b| &b.env else c.env).clone(a);
    if (opts.box != null) for (envspec.container_ops) |op| try envspec.applyOp(&env, op);
    _ = try loadModules(c, opts, &env);

    const bin = try Io.Dir.path.join(a, &.{ opts.venv_dir, "bin" });
    cwd.createDirPath(c.io, bin) catch |err| return fail(
        c,
        "Could not create {s}: {t}",
        .{ bin, err },
    );
    // Keep the env out of git, as venv.create does for a Python env.
    try venv.writeGitignore(a, c.io, opts.venv_dir);
    for (try envspec.plainOps(a, opts.venv_dir)) |op| try envspec.applyOp(&env, op);
    try applyUserEnv(a, opts, &env);

    try runHooks(c, opts, &env, setup_hook);
    banner(c, "completed");
}

/// Applies the `env` entries of zenv.json to `env`, as activation will.
fn applyUserEnv(a: Allocator, opts: Options, env: *Map) !void {
    for (try envspec.userOps(
        a,
        opts.env_config,
        opts.venv_dir,
        opts.project_dir,
    )) |op| try envspec.applyOp(env, op);
}

/// Creates the bytecode directory `prefix` (the env's PYTHONPYCACHEPREFIX)
/// when it lies inside the project, and keeps it out of git as the env
/// directory is. A directory that has a .gitignore already keeps it.
fn keepBytecodeOutOfGit(c: Ctx, project_dir: []const u8, prefix: ?[]const u8) void {
    const dir = std.mem.trimEnd(u8, prefix orelse return, "/");
    if (!Io.Dir.path.isAbsolute(dir) or std.mem.eql(u8, dir, std.mem.trimEnd(u8, project_dir, "/"))) return;
    if (!container.covered(&.{project_dir}, dir)) return;
    const ignore = Io.Dir.path.join(c.arena, &.{ dir, ".gitignore" }) catch return;
    if (runtime.lexists(c.io, ignore)) return;
    Io.Dir.cwd().createDirPath(c.io, dir) catch return;
    venv.writeGitignore(c.arena, c.io, dir) catch {};
}

/// Whether `venv_dir` holds any part of a Python venv. bin/ alone does not
/// count: a Python-free env has one too.
fn hasPythonVenv(c: Ctx, venv_dir: []const u8) !bool {
    for (python_parts) |p| {
        if (runtime.lexists(c.io, try Io.Dir.path.join(c.arena, &.{ venv_dir, p }))) return true;
    }
    return false;
}

/// What venv creation adds besides bin/ (bin/python is its interpreter link).
const python_parts = [_][]const u8{ "bin/python", "lib", "lib64", "include", "pyvenv.cfg" };

// ---------------------------------------------------------------------------
// Output and process helpers
// ---------------------------------------------------------------------------

fn info(c: Ctx, comptime fmt: []const u8, args: anytype) void {
    output.print(c.io, fmt, args);
}

fn warn(c: Ctx, comptime fmt: []const u8, args: anytype) void {
    output.printWarning(c.io, fmt, args);
}

fn fail(c: Ctx, comptime fmt: []const u8, args: anytype) error{ProcessError} {
    output.printError(c.io, fmt, args);
    return error.ProcessError;
}

/// "=== Setup started at 2026-10-13 09:41:07 UTC ===" in the log and terminal.
fn banner(c: Ctx, what: []const u8) void {
    const es: std.time.epoch.EpochSeconds = .{
        .secs = @intCast(@max(0, Io.Clock.real.now(c.io).toSeconds())),
    };
    const day = es.getEpochDay().calculateYearDay();
    const md = day.calculateMonthDay();
    const ds = es.getDaySeconds();
    info(c, "=== Setup {s} at {d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} UTC ===", .{
        what,                 day.year,                md.month.numeric(),        md.day_index + 1,
        ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    });
}

/// What to start on the host so that `argv` runs in `env` from `cwd`.
const Placed = struct {
    argv: []const []const u8,
    env: *const Map,
    cwd: ?[]const u8,
    /// Temporary mode-0600 env file created for a container step, deleted after
    /// the child exits.
    env_file: ?[]const u8 = null,

    fn cleanup(self: Placed, io: Io) void {
        if (self.env_file) |p| Io.Dir.cwd().deleteFile(io, p) catch {};
    }
};

/// Container step runner: clears inherited vars via `env -i`, sources the
/// private env file (`$1`), shifts it off, and execs the real command (`$@`).
const container_env_runner = ". \"$1\" && shift && exec \"$@\"";

/// Where a setup child runs: `argv` itself on the host, or, for a container
/// build, the runtime that starts it in the image. There `env -i` clears
/// whatever the runtime passed through and `/bin/sh` sources a mode-0600 file
/// holding `env`, keeping values out of `argv` (`ps`) and below `ARG_MAX`.
fn place(c: Ctx, box: ?*const Box, argv: []const []const u8, env: *const Map, cwd: ?[]const u8) !Placed {
    const b = box orelse return .{ .argv = argv, .env = env, .cwd = cwd };
    const a = c.arena;
    var nonce: [8]u8 = undefined;
    c.io.random(&nonce);
    const env_file = try Io.Dir.path.join(
        a,
        &.{ b.venv_dir, try a.print(".zenv_step_env_{s}.sh", .{&std.fmt.bytesToHex(nonce, .lower)}) },
    );
    var buf: Io.Writer.Allocating = .init(a);
    for (env.keys()) |name| {
        if (!envspec.isIdentifier(name)) continue;
        try buf.writer.print("export {s}='{f}'\n", .{ name, shell.sq(env.get(name).?) });
    }
    try Io.Dir.cwd().writeFile(c.io, .{
        .sub_path = env_file,
        .data = buf.written(),
        .flags = .{ .exclusive = true, .permissions = .fromMode(0o600) },
    });
    errdefer Io.Dir.cwd().deleteFile(c.io, env_file) catch {};

    var inner: std.ArrayList([]const u8) = .empty;
    try inner.appendSlice(a, &.{
        "env", "-i", "/bin/sh", "-c", container_env_runner, "zenv", env_file,
    });
    try inner.appendSlice(a, argv);
    return .{
        .argv = try container.hostArgv(a, c.io, b.img, .{ .paths = b.paths, .cwd = cwd, .argv = inner.items }),
        .env = &b.host_env,
        .cwd = null,
        .env_file = env_file,
    };
}

/// Runs `argv` in `env` (cwd `cwd`), on the host or in `box`'s image, with
/// stdout and stderr merged into one pipe whose output goes to the terminal
/// and the setup log. On the host `argv[0]` is resolved against `env`'s PATH,
/// in an image against the PATH there.
fn runStep(
    c: Ctx,
    box: ?*const Box,
    argv: []const []const u8,
    env: *const Map,
    cwd: ?[]const u8,
) !runtime.Term {
    const p = try place(c, box, argv, env, cwd);
    defer p.cleanup(c.io);
    return runHere(c, p.argv, p.env, p.cwd);
}

/// `runStep` on the host.
fn runHere(
    c: Ctx,
    argv: []const []const u8,
    env: *const Map,
    cwd: ?[]const u8,
) !runtime.Term {
    const io = c.io;
    const exe = try findExecutable(c, argv[0], env.get("PATH")) orelse
        return fail(c, "{s}: command not found", .{argv[0]});

    // One pipe for both streams keeps their interleaving. std.Io has no pipe
    // of its own, nor a "stderr to stdout" option for spawn.
    const fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    const reader: File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    const writer: File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    defer reader.close(io);

    var child = std.process.spawn(io, .{
        .exe = .{ .explicit = .{ .dir = Io.Dir.cwd(), .path = exe } },
        .argv = argv,
        .cwd = if (cwd) |d| .{ .path = d } else .inherit,
        .environ_map = env,
        .stdout = .{ .file = writer },
        .stderr = .{ .file = writer },
    }) catch |err| {
        writer.close(io);
        return fail(c, "Failed to start {s}: {t}", .{ exe, err });
    };
    // The child holds its own copies; ours must close for EOF to arrive.
    writer.close(io);

    // EOF alone cannot end the copy loop: a background process the child
    // started (e.g. `daemon &` in setup.commands) inherits the pipe and keeps
    // it open after the child exits. So wait for the child concurrently and,
    // once it is gone, stop as soon as the pipe goes quiet.
    var exited: std.atomic.Value(bool) = .init(false);
    var waiting = io.concurrent(waitChild, .{ io, &child, &exited }) catch |err| {
        // Killing (not waiting) also reaps it: a child blocked on the full
        // pipe would never exit for a plain wait.
        child.kill(io);
        return err;
    };
    defer _ = waiting.cancel(io) catch {};

    var buf: [8192]u8 = undefined;
    var drained_after_exit: usize = 0;
    while (true) {
        const done = exited.load(.acquire);
        // Bounded drain after exit, so a chatty leftover process cannot keep us here.
        if (done) {
            drained_after_exit += 1;
            if (drained_after_exit > 1024) break;
        }
        const quiet: Io.Timeout = .{
            .duration = .{ .raw = .fromMilliseconds(if (done) 0 else 100), .clock = .awake },
        };
        const result = io.operateTimeout(
            .{ .file_read_streaming = .{ .file = reader, .data = &.{&buf} } },
            quiet,
        ) catch |err| switch (err) {
            error.Timeout => if (done) break else continue,
            else => break,
        };
        // EndOfStream once every holder of the write end has closed it.
        const n = result.file_read_streaming catch break;
        output.passthrough(io, buf[0..n]);
    }
    return waiting.await(io);
}

fn waitChild(
    io: Io,
    child: *std.process.Child,
    exited: *std.atomic.Value(bool),
) std.process.Child.WaitError!runtime.Term {
    defer exited.store(true, .release);
    return child.wait(io);
}

/// Stdout of `argv` (absolute argv[0]) without surrounding spaces and
/// newlines, when it exits 0; else null. Runs on the host in `env` (null:
/// zenv's own), or in `box`'s image, where `env` is required.
fn capture(c: Ctx, box: ?*const Box, argv: []const []const u8, env: ?*const Map) ?[]const u8 {
    var run_argv = argv;
    var run_env = env;
    var placed: ?Placed = null;
    defer if (placed) |p| p.cleanup(c.io);
    if (box != null) {
        const p = place(c, box, argv, env orelse return null, null) catch return null;
        placed = p;
        // The runtime is found on the host's PATH, which may not be zenv's own.
        const exe = (findExecutable(c, p.argv[0], p.env.get("PATH")) catch null) orelse return null;
        const full = c.arena.dupe([]const u8, p.argv) catch return null;
        full[0] = exe;
        run_argv = full;
        run_env = p.env;
    }
    const res = runtime.run(c.arena, c.io, run_argv, .{
        .stdout_limit = .limited(16 * 1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
        .environ_map = run_env,
    }) catch return null;
    if (!res.term.success()) return null;
    return std.mem.trim(u8, res.stdout, " \n");
}

/// Like `command -v`: a name with '/' must be an executable file; a bare name
/// is searched in `path_value`. Null when not found.
fn findExecutable(c: Ctx, name: []const u8, path_value: ?[]const u8) !?[]const u8 {
    if (std.mem.findScalar(u8, name, '/') != null) {
        return if (envspec.isExecutableFile(c.io, name)) name else null;
    }
    return envspec.resolveCommand(c.arena, c.io, name, path_value);
}

// ---------------------------------------------------------------------------
// Modules
// ---------------------------------------------------------------------------

/// Purges and loads the modules, recording `env -0` snapshots before and after
/// the loads into the file "$1". If `module` is not an exported bash function
/// but Lmod is initialised ($LMOD_CMD, e.g. for zsh users), it is defined the
/// way Lmod defines it. Exit 3: no module system.
const module_script =
    \\snap=$1; shift
    \\if ! command -v module >/dev/null 2>&1; then
    \\  if [ -n "${LMOD_CMD:-}" ]; then
    \\    module() { local code; code=$("$LMOD_CMD" bash "$@") || return $?; eval "$code"; }
    \\  else
    \\    exit 3
    \\  fi
    \\fi
    \\exec 3>"$snap"
    \\echo "INFO: Purging all modules"
    \\module --force purge || echo "WARNING: Failed to purge modules, continuing anyway" >&2
    \\printf 'ZENV:BASE\0' >&3; env -0 >&3
    \\for m in "$@"; do
    \\  echo "INFO: Loading module: '$m'"
    \\  if module load "$m"; then
    \\    echo "INFO: Successfully loaded module: $m"
    \\  else
    \\    echo "WARNING: Failed to load module '$m'" >&2
    \\    printf 'ZENV:FAILED\0%s\0' "$m" >&3
    \\  fi
    \\done
    \\printf 'ZENV:LOADED\0' >&3; env -0 >&3
    \\if [ "$#" -gt 0 ]; then
    \\  echo "INFO: Currently loaded modules:"
    \\  module list 2>&1
    \\fi
    \\exit 0
;

const Entry = struct { name: []const u8, value: []const u8 };

const Snapshot = struct {
    base: []const Entry,
    loaded: []const Entry,
    failed: []const []const u8,
};

/// Parses module_script's snapshot file: NUL-separated tokens, where the
/// markers `ZENV:BASE` / `ZENV:LOADED` start a list of `NAME=VALUE` entries and
/// `ZENV:FAILED` is followed by a module name. Entries always contain '=', so
/// they cannot be mistaken for markers.
fn parseSnapshot(a: Allocator, data: []const u8) !Snapshot {
    var base: std.ArrayList(Entry) = .empty;
    var loaded: std.ArrayList(Entry) = .empty;
    var failed: std.ArrayList([]const u8) = .empty;
    var target: ?*std.ArrayList(Entry) = null;
    var saw_loaded = false;

    var it = std.mem.splitScalar(u8, data, 0);
    while (it.next()) |tok| {
        if (tok.len == 0) continue;
        if (std.mem.eql(u8, tok, "ZENV:BASE")) {
            target = &base;
        } else if (std.mem.eql(u8, tok, "ZENV:LOADED")) {
            target = &loaded;
            saw_loaded = true;
        } else if (std.mem.eql(u8, tok, "ZENV:FAILED")) {
            try failed.append(a, it.next() orelse "");
        } else {
            const eq = std.mem.findScalar(u8, tok, '=') orelse return error.InvalidSnapshot;
            const list = target orelse return error.InvalidSnapshot;
            try list.append(a, .{ .name = tok[0..eq], .value = tok[eq + 1 ..] });
        }
    }
    if (!saw_loaded) return error.InvalidSnapshot;
    return .{ .base = base.items, .loaded = loaded.items, .failed = failed.items };
}

/// Shell bookkeeping that differs between any two snapshots; never cached and
/// never carried into the child environment.
const volatile_vars = [_][]const u8{
    "_",
    "SHLVL",
    "PWD",
    "OLDPWD",
    "PS1",
    "PPID",
    "BASHPID",
    "RANDOM",
    "SECONDS",
    "LINENO",
    "COLUMNS",
    "LINES",
};

/// Path lists replayed as prepends, so activation keeps the live login value.
const path_vars = [_][]const u8{
    "PATH",
    "LD_LIBRARY_PATH",
    "LIBRARY_PATH",
    "CPATH",
    "MANPATH",
    "PKG_CONFIG_PATH",
};

/// The PATH entries `ops` add, `:`-separated.
fn addedPath(a: Allocator, ops: []const envspec.Op) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    for (ops) |op| if (std.mem.eql(u8, op.name, "PATH") and op.op != .unset) {
        try parts.append(a, op.value);
    };
    return std.mem.join(a, ":", parts.items);
}

/// Whether directory `dir` is one of the entries of the `:`-separated `list`
/// (a trailing '/' ignored).
fn inPathList(dir: []const u8, list: []const u8) bool {
    const want = std.mem.trimEnd(u8, dir, "/");
    var it = std.mem.splitScalar(u8, list, ':');
    while (it.next()) |entry| {
        if (entry.len > 0 and std.mem.eql(u8, std.mem.trimEnd(u8, entry, "/"), want)) return true;
    }
    return false;
}

fn isOneOf(name: []const u8, list: []const []const u8) bool {
    for (list) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

const Delta = struct { ops: []const envspec.Op, untrusted: bool };

/// What `module load` changed, as replayable ops: for path lists, what was put
/// in front of the previous value becomes a prepend and what was put after it
/// an append (a list that no longer contains the previous value is prepended
/// whole); everything else a set. Exported shell functions are skipped.
/// A changed variable whose name is not a shell identifier cannot be replayed
/// by activate.sh, so it marks the capture untrusted. Variables that the load
/// removed are not recorded (as before).
fn moduleDelta(a: Allocator, base: []const Entry, loaded: []const Entry) !Delta {
    var before: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (base) |e| try before.put(a, e.name, e.value);

    var ops: std.ArrayList(envspec.Op) = .empty;
    var untrusted = false;
    for (loaded) |e| {
        if (std.mem.startsWith(u8, e.name, "BASH_FUNC_")) continue;
        if (isOneOf(e.name, &volatile_vars)) continue;
        const prev = if (before.fetchRemove(e.name)) |kv| kv.value else null;
        if (prev != null and std.mem.eql(u8, prev.?, e.value)) continue;
        if (!envspec.isIdentifier(e.name)) {
            untrusted = true;
            continue;
        }
        if (isOneOf(e.name, &path_vars)) {
            const split = splitAround(e.value, prev orelse "");
            if (split.before.len > 0) try ops.append(
                a,
                .{ .op = .prepend, .name = e.name, .value = split.before },
            );
            if (split.after.len > 0) try ops.append(
                a,
                .{ .op = .append, .name = e.name, .value = split.after },
            );
        } else {
            try ops.append(a, .{ .op = .set, .name = e.name, .value = e.value });
        }
    }
    for (base) |e| {
        if (!before.contains(e.name) or isOneOf(e.name, &volatile_vars) or std.mem.startsWith(u8, e.name, "BASH_FUNC_")) continue;
        if (!envspec.isIdentifier(e.name)) {
            untrusted = true;
            continue;
        }
        try ops.append(a, .{ .op = .unset, .name = e.name });
    }
    return .{ .ops = ops.items, .untrusted = untrusted };
}

/// Splits a path list around an earlier value of it: `X:base:Y` gives
/// before = X, after = Y. `base` must appear as whole components; when it does
/// not (or is empty), the whole value counts as `before`.
fn splitAround(
    value: []const u8,
    base: []const u8,
) struct { before: []const u8, after: []const u8 } {
    if (base.len == 0) return .{ .before = value, .after = "" };
    var from: usize = 0;
    while (std.mem.findPos(u8, value, from, base)) |i| : (from = i + 1) {
        const end = i + base.len;
        const starts_ok = i == 0 or value[i - 1] == ':';
        const ends_ok = end == value.len or value[end] == ':';
        if (!starts_ok or !ends_ok) continue;
        return .{
            .before = if (i == 0) "" else value[0 .. i - 1],
            .after = if (end == value.len) "" else value[end + 1 ..],
        };
    }
    return .{ .before = value, .after = "" };
}

fn moduleSystemAvailable(env: *const Map) bool {
    for ([_][]const u8{ "BASH_FUNC_module%%", "BASH_FUNC_module()", "LMOD_CMD" }) |name| {
        if (env.get(name)) |v| if (v.len > 0) return true;
    }
    return false;
}

/// Makes `env` the module environment: with --reuse-module-cache (what
/// auto-setup passes), reuses the cache when the module set and system are
/// unchanged; otherwise purges and loads in bash and captures a new cache, so
/// an explicit `zenv setup` picks up modules changed by site maintenance.
/// Returns the PATH entries the modules added (`:`-separated, maybe empty), or
/// null when there is no module system.
fn loadModules(c: Ctx, opts: Options, env: *Map) !?[]const u8 {
    const a = c.arena;
    // The host's modules are no use to the image's Python.
    if (opts.box != null) return null;
    if (!moduleSystemAvailable(env)) {
        info(c, "Module command not found, skipping module operations", .{});
        return null;
    }
    const cfg = opts.env_config;
    const modules = cfg.modules.items;
    const cache_active = cfg.module_cache and modules.len > 0;
    const sig = if (cache_active) try envspec.modulesSignature(a, modules) else "";
    const system: ?[]const u8 = envspec.currentSystem(a, c.io, c.env) catch null;

    // Reuse: same module set on the same system. Like activation, this does
    // not purge first.
    if (cache_active and opts.flags.reuse_module_cache and !opts.flags.force_deps) reuse: {
        const cache = envspec.readModuleCache(a, c.io, opts.venv_dir) orelse break :reuse;
        if (cache.unfitFor(system, sig) != null) break :reuse;
        for (cache.ops) |op| try envspec.applyOp(env, op);
        info(
            c,
            "Module set unchanged; reusing cached module environment (skipping module purge/load)",
            .{},
        );
        return try addedPath(a, cache.ops);
    }

    const snap_path = try Io.Dir.path.join(a, &.{ opts.venv_dir, ".zenv_module_snapshot" });
    defer Io.Dir.cwd().deleteFile(c.io, snap_path) catch {};
    const argv = try std.mem.concat(
        a,
        []const u8,
        &.{ &.{ "/bin/bash", "-c", module_script, "zenv-modules", snap_path }, modules },
    );

    const term = try runStep(c, null, argv, env, opts.project_dir);
    if (term == .exited and term.exited == 3) {
        info(c, "Module command not found, skipping module operations", .{});
        return null;
    }
    if (!term.success()) return fail(c, "Loading modules failed ({f}).", .{term});

    const data = Io.Dir.cwd().readFileAlloc(
        c.io,
        snap_path,
        a,
        .limited(64 * 1024 * 1024),
    ) catch |err|
        return fail(c, "Could not read the module environment snapshot: {t}", .{err});
    const snap = parseSnapshot(a, data) catch
        return fail(c, "The module environment snapshot is malformed.", .{});

    // The child environment becomes the loaded one, keeping zenv's own values
    // for shell bookkeeping variables. A name `Map.put` would reject (empty,
    // or holding '=') cannot come from `env -0`; skip it rather than assert.
    var next = Map.init(a);
    for (snap.loaded) |e| {
        if (Map.validateKeyForPut(e.name) and !isOneOf(
            e.name,
            &volatile_vars,
        )) try next.put(e.name, e.value);
    }
    for (volatile_vars) |name| if (env.get(name)) |v| try next.put(name, v);
    env.* = next;

    if (snap.failed.len > 0) {
        // A missing module would otherwise give a "working" env without it, and
        // every activation would retry (and re-report) the failed load.
        envspec.deleteModuleCache(a, c.io, opts.venv_dir);
        return fail(
            c,
            "Failed to load module(s): {s}. Check the names in zenv.json ('module spider <name>') and re-run setup.",
            .{try std.mem.join(a, ", ", snap.failed)},
        );
    }
    const delta = try moduleDelta(a, snap.base, snap.loaded);
    const added = try addedPath(a, delta.ops);
    if (!cache_active) return added;
    const cache = envspec.ModuleCache{
        .version = envspec.module_cache_version,
        .system = system orelse "",
        .untrusted = delta.untrusted or system == null,
        .modules_sig = sig,
        .ops = delta.ops,
    };
    envspec.writeModuleCache(a, c.io, opts.venv_dir, &cache) catch |err| {
        warn(c, "Failed to write the module cache: {t}", .{err});
        return added;
    };
    if (cache.untrusted) {
        info(
            c,
            "Module cache written but marked untrusted; activation will fall back to 'module load'.",
            .{},
        );
    } else {
        info(c, "Module environment cache written ({d} changes)", .{delta.ops.len});
    }
    return added;
}

/// An interpreter and its `--version` output.
const Interpreter = struct { path: []const u8, version: []const u8 };

/// The python3 (else python) on the module env's PATH, if it runs.
/// The modules' Python: the first python3 (or python) on the module env's
/// PATH, when it lies in a directory the modules added (`module_path`). One
/// that was on PATH before, like /usr/bin/python3, is not the modules', so
/// `fallback_python` and the pinned Python still take precedence over it.
fn workingPython(c: Ctx, env: *const Map, module_path: []const u8) !?Interpreter {
    for ([_][]const u8{ "python3", "python" }) |name| {
        const path = try findExecutable(c, name, env.get("PATH")) orelse continue;
        if (!inPathList(Io.Dir.path.dirname(path) orelse "", module_path)) {
            info(c, "No Python from the loaded modules ({s} was on PATH before)", .{path});
            return null;
        }
        info(c, "Found Python in PATH after loading modules: {s}", .{path});
        if (capture(c, null, &.{ path, "--version" }, env)) |v| {
            info(c, "Python version: {s}", .{v});
            return .{ .path = path, .version = v };
        }
        warn(
            c,
            "Python executable exists but failed to get version. It may be misconfigured.",
            .{},
        );
        return null;
    }
    warn(c, "No Python found in PATH after loading modules.", .{});
    return null;
}

const Package = struct { name: []const u8, version: []const u8, metadata: []const u8 = "" };

/// Name and Version from core metadata (a dist-info METADATA or egg-info
/// PKG-INFO): RFC 822 style headers up to the first blank line. Lines that
/// start with whitespace continue the previous header (folding) and are never
/// read as headers themselves. Null when either field is missing.
fn parseMetadata(text: []const u8) ?Package {
    var name: ?[]const u8 = null;
    var version: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) break; // end of headers; the body is the description
        if (line[0] == ' ' or line[0] == '\t') continue; // folded continuation
        const key, const rest = std.mem.cutScalar(u8, line, ':') orelse continue;
        const value = std.mem.trim(u8, rest, " \t");
        if (name == null and std.ascii.eqlIgnoreCase(key, "Name")) name = value;
        if (version == null and std.ascii.eqlIgnoreCase(key, "Version")) version = value;
    }
    return .{ .name = name orelse return null, .version = version orelse return null };
}

/// The leading part of a metadata file, read into `buf`: enough for the
/// headers (Name and Version come first) without reading a long description.
/// Null when unreadable.
fn readMetadataHead(io: Io, path: []const u8, buf: []u8) ?[]const u8 {
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    const n = file.readPositionalAll(io, buf, 0) catch return null;
    return buf[0..n];
}

/// Distributions importable from the directories on `python_path`, in
/// PYTHONPATH order (the first of a name wins, as for the interpreter). Looks
/// where importlib.metadata looks on a path entry: `*.dist-info/METADATA`,
/// `*.egg-info/PKG-INFO` or an `*.egg-info` file, and an unzipped `*.egg`
/// entry's `EGG-INFO/PKG-INFO`. Unreadable entries are skipped.
fn scanPythonPath(a: Allocator, io: Io, python_path: []const u8) ![]const Package {
    const join = Io.Dir.path.join;
    var pkgs: std.ArrayList(Package) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var head_buf: [16 * 1024]u8 = undefined;

    var entries = std.mem.splitScalar(u8, python_path, ':');
    while (entries.next()) |entry| {
        if (entry.len == 0) continue;
        var candidates: std.ArrayList([]const u8) = .empty;
        if (std.mem.endsWith(u8, entry, ".egg")) {
            try candidates.append(a, try join(a, &.{ entry, "EGG-INFO", "PKG-INFO" }));
        } else {
            var dir = Io.Dir.cwd().openDir(io, entry, .{ .iterate = true }) catch continue;
            defer dir.close(io);
            var it = dir.iterate();
            while (it.next(io) catch null) |e| {
                if (std.mem.endsWith(u8, e.name, ".dist-info")) {
                    try candidates.append(a, try join(a, &.{ entry, e.name, "METADATA" }));
                } else if (std.mem.endsWith(u8, e.name, ".egg-info")) {
                    // A directory holds PKG-INFO; a plain file is the metadata itself.
                    const inner = try join(a, &.{ entry, e.name, "PKG-INFO" });
                    const path = try join(a, &.{ entry, e.name });
                    try candidates.append(a, if (runtime.isFile(io, path)) path else inner);
                }
            }
            // Directory order is arbitrary; keep the result deterministic.
            std.mem.sort([]const u8, candidates.items, {}, struct {
                fn lessThan(_: void, l: []const u8, r: []const u8) bool {
                    return std.mem.lessThan(u8, l, r);
                }
            }.lessThan);
        }
        for (candidates.items) |path| {
            const pkg = parseMetadata(
                readMetadataHead(io, path, &head_buf) orelse continue,
            ) orelse continue;
            const gop = try seen.getOrPut(a, try deps.canonicalName(a, pkg.name));
            if (gop.found_existing) continue;
            // `pkg` points into `head_buf`, which the next file overwrites.
            try pkgs.append(
                a,
                .{ .name = try a.dupe(u8, pkg.name), .version = try a.dupe(u8, pkg.version), .metadata = path },
            );
        }
    }
    return pkgs.items;
}

/// Packages the modules provide *to the venv*: those on the module env's
/// PYTHONPATH. The module Python's own site-packages do not count: the venv is
/// created with include-system-site-packages = false and cannot import them,
/// so such dependencies must still be installed.
fn modulePackages(c: Ctx, env: *const Map) ![]const Package {
    info(c, "Checking Python packages the modules provide on PYTHONPATH", .{});
    const pkgs = try scanPythonPath(c.arena, c.io, env.get("PYTHONPATH") orelse "");
    if (pkgs.len == 0) {
        info(c, "No Python packages detected from modules", .{});
        return pkgs;
    }
    var names: Io.Writer.Allocating = .init(c.arena);
    for (pkgs, 0..) |p, i| {
        if (i > 0) try names.writer.writeAll(", ");
        try names.writer.writeAll(p.name);
    }
    info(c, "Found packages from modules: {s}", .{names.written()});
    return pkgs;
}

// ---------------------------------------------------------------------------
// Interpreter and venv
// ---------------------------------------------------------------------------

/// The interpreter selectPython tries after the modules' Python, and what
/// named it, for messages.
const Fallback = struct { path: []const u8, named_by: []const u8 };

/// The fallback interpreter: the zenv-pinned Python with --python (required),
/// else `fallback_python` from zenv.json, else the pinned Python, else none.
fn fallbackPython(c: Ctx, cfg: *const config.Env, flags: Flags) !?Fallback {
    const pinned_python = "the pinned Python";
    const join = Io.Dir.path.join;
    if (flags.use_default_python) {
        const pinned = python.pinnedPath(c) catch |err| {
            output.printError(
                c.io,
                "Failed to read default Python path with --python flag: {t}",
                .{err},
            );
            return error.MissingPythonExecutable;
        } orelse {
            output.printError(
                c.io,
                "--python flag specified but no default Python configured",
                .{},
            );
            output.printError(c.io, "Set a default Python first: zenv python pin <version>", .{});
            return error.MissingPythonExecutable;
        };
        const py = try join(c.arena, &.{ pinned, "bin", "python3" });
        info(c, "Using default Python from ZENV_DIR/default-python: {s}", .{py});
        return .{ .path = py, .named_by = pinned_python };
    }
    if (cfg.fallback_python) |py| return .{
        .path = py,
        .named_by = "'fallback_python' in zenv.json",
    };
    const pinned = python.pinnedPath(c) catch |err| {
        warn(c, "Failed to get default Python path: {t}", .{err});
        return null;
    } orelse return null;
    return .{
        .path = try join(c.arena, &.{ pinned, "bin", "python3" }),
        .named_by = pinned_python,
    };
}

const Chosen = struct {
    version: ?[]const u8 = null,
    path: []const u8,
    description: []const u8,
    /// Which step of selectPython found it, or `image` for imagePython.
    source: enum { pinned, module, fallback, system, image },
    /// `path` with its links resolved, for an interpreter this host cannot
    /// resolve itself: one in an image.
    real: ?[]const u8 = null,
};

/// The image's Python for the venv at `venv_dir`, with what it reports about
/// itself there (`venv.query_script`).
fn imagePython(
    c: Ctx,
    box: *const Box,
    venv_dir: []const u8,
    env: *const Map,
) !struct { chosen: Chosen, interpreter: venv.Interpreter } {
    const path = box.python orelse
        return fail(c, "The container image has no python3 or python on its PATH.", .{});
    const text = capture(c, box, &.{ path, "-I", "-c", venv.query_script, venv_dir }, env) orelse
        return fail(c, "The container image's Python ({s}) failed to describe itself.", .{path});
    const interpreter = venv.parseQuery(c.arena, text) catch |err|
        return fail(c, "Cannot use the container image's Python ({s}): {t}", .{ path, err });
    return .{
        .chosen = .{
            .path = path,
            .description = "the container image's Python",
            .source = .image,
            .real = interpreter.real_executable,
        },
        .interpreter = interpreter,
    };
}

/// Prints `name<TAB>version` for each distribution in the interpreter's own
/// site-packages, in import order and by name within a directory.
const packages_script =
    \\import site
    \\from importlib import metadata
    \\for path in site.getsitepackages():
    \\    found = []
    \\    for dist in metadata.distributions(path=[path]):
    \\        try:
    \\            name, version = dist.metadata["Name"], dist.version
    \\        except Exception:
    \\            continue
    \\        if name and version:
    \\            found.append((name, version))
    \\    for name, version in sorted(found):
    \\        print(name + "\t" + version)
;

/// `packages_script`'s output as packages; the first of a name wins, as for
/// the interpreter.
fn parsePackages(a: Allocator, text: []const u8) ![]const Package {
    var pkgs: std.ArrayList(Package) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const name, const version = std.mem.cutScalar(u8, std.mem.trim(u8, raw, " \r"), '\t') orelse continue;
        if (name.len == 0 or version.len == 0) continue;
        const gop = try seen.getOrPut(a, try deps.canonicalName(a, name));
        if (gop.found_existing) continue;
        try pkgs.append(a, .{ .name = name, .version = version });
    }
    return pkgs.items;
}

/// Packages in the image Python's own site-packages, which the venv imports
/// through include-system-site-packages. The image's Python lists them: its
/// files are not on this host.
fn imagePackages(c: Ctx, box: *const Box, env: *const Map, image_python: []const u8) ![]const Package {
    info(c, "Checking Python packages the container image provides", .{});
    const text = capture(c, box, &.{ image_python, "-I", "-c", packages_script }, env) orelse
        return fail(c, "Could not list the packages of {s} (needs Python 3.8 or newer).", .{image_python});
    const pkgs = try parsePackages(c.arena, text);
    info(c, "Found {d} package(s) in the container image", .{pkgs.len});
    return pkgs;
}

/// The interpreter for the venv, in zenv's documented priority: --python's
/// pinned Python; the module Python; `fallback`; python3; python.
fn selectPython(
    c: Ctx,
    env: *const Map,
    fallback: ?Fallback,
    use_default: bool,
    module_python: ?[]const u8,
) !Chosen {
    const path = env.get("PATH");
    if (use_default) {
        // fallbackPython always returns the pinned Python with --python.
        if (try findExecutable(c, fallback.?.path, path)) |p| return .{
            .path = p,
            .description = "default configured Python (from --python flag)",
            .source = .pinned,
        };
        return fail(
            c,
            "Default Python ({s}) not found or invalid, but --python flag was specified.",
            .{fallback.?.path},
        );
    }
    if (module_python) |p| return .{
        .path = p,
        .description = "module-provided Python",
        .source = .module,
    };
    if (fallback) |f| {
        if (try findExecutable(c, f.path, path)) |p| return .{
            .path = p,
            .description = "fallback Python",
            .source = .fallback,
        };
        // Not an error: a system Python may still do, and requires-python is checked later.
        warn(
            c,
            "The fallback Python, {s} ({s}), was not found or is not executable. Looking for a system Python instead.",
            .{ f.path, f.named_by },
        );
    }
    if (try findExecutable(c, "python3", path)) |p| return .{
        .path = p,
        .description = "system python3",
        .source = .system,
    };
    if (try findExecutable(c, "python", path)) |p| return .{
        .path = p,
        .description = "system python",
        .source = .system,
    };
    return fail(
        c,
        "Failed to find a suitable Python executable. Please ensure Python is installed and in PATH.",
        .{},
    );
}

/// Whether `venv_dir` holds a working venv, which ensureVenv keeps. The
/// interpreter of a venv made `in_image` exists only there, so its link
/// dangles on this host and only the link itself is looked for.
fn venvUsable(c: Ctx, venv_dir: []const u8, in_image: bool) !bool {
    const join = Io.Dir.path.join;
    const py = try join(c.arena, &.{ venv_dir, "bin", "python" });
    return (if (in_image) runtime.lexists(c.io, py) else envspec.isExecutableFile(c.io, py)) and
        runtime.isFile(c.io, try join(c.arena, &.{ venv_dir, "bin", "activate" }));
}

/// Whether setup keeps the existing venv: it works, matches whether it runs in
/// a container image (and the same image identity), and was made from the
/// interpreter `chosen` resolves to (pyvenv.cfg `executable`, the realpath).
/// A venv of another interpreter, another container image, or switched between
/// host and container is made again.
fn keepsVenv(c: Ctx, venv_dir: []const u8, chosen: Chosen, image_id: ?[]const u8) !bool {
    const in_image = image_id != null;
    if (!try venvUsable(c, venv_dir, in_image)) return false;
    const cfg = try venv.readCfg(c.arena, c.io, venv_dir);
    if (cfg.system_site != in_image or cfg.home == null) return false;
    if (image_id) |want_img| {
        if (!std.mem.eql(u8, cfg.image_id orelse "", want_img)) return false;
    }
    const version = cfg.version orelse return false;
    if (chosen.version) |expected| if (!std.mem.eql(u8, version, expected)) return false;
    const made_from = cfg.executable orelse return false;
    const want = chosen.real orelse
        (Io.Dir.cwd().realPathFileAlloc(c.io, chosen.path, c.arena) catch return false);
    if (!std.mem.eql(u8, made_from, want)) return false;
    if (in_image) return true;
    const exe = try Io.Dir.path.join(c.arena, &.{ venv_dir, "bin", "python" });
    const target = Io.Dir.cwd().realPathFileAlloc(c.io, exe, c.arena) catch return false;
    return std.mem.eql(u8, target, want);
}

/// Keeps a working venv of the chosen interpreter (`keepsVenv`); otherwise
/// clears any old or partial one and creates it. `image_python` is the
/// interpreter of a container build, as described in the image: its venv
/// imports the image's packages too.
fn ensureVenv(
    c: Ctx,
    venv_dir: []const u8,
    chosen: Chosen,
    env: *const Map,
    image_python: ?*const venv.Interpreter,
    image_id: ?[]const u8,
) !void {
    const system_site = image_python != null;
    if (try keepsVenv(c, venv_dir, chosen, image_id)) {
        info(c, "Using existing valid virtual environment {s}.", .{venv_dir});
        return;
    }

    if (try venvUsable(c, venv_dir, system_site)) {
        info(
            c,
            "Existing venv {s} was made with another Python or image; recreating it with {s} ({s}).",
            .{ venv_dir, chosen.description, chosen.path },
        );
        try clearVenv(c, venv_dir);
    } else if (try hasPythonVenv(c, venv_dir)) {
        // (A bin/ without the other parts is a Python-free env gaining Python:
        // venv.create fills it in and keeps the user's files there.)
        info(
            c,
            "Existing venv {s} seems corrupted/incomplete. Clearing it and recreating.",
            .{venv_dir},
        );
        try clearVenv(c, venv_dir);
    }

    info(
        c,
        "Creating virtual environment in {s} using {s} ({s})...",
        .{ venv_dir, chosen.description, chosen.path },
    );
    makeVenv(c, venv_dir, chosen, env, image_python, image_id) catch |err|
        return fail(c, "Failed to create the virtual environment: {t}", .{err});
}

fn makeVenv(
    c: Ctx,
    venv_dir: []const u8,
    chosen: Chosen,
    env: *const Map,
    image_python: ?*const venv.Interpreter,
    image_id: ?[]const u8,
) !void {
    if (image_python) |i| return venv.createFrom(c.arena, c.io, i, venv_dir, true, image_id);
    return venv.create(c.arena, c.io, chosen.path, venv_dir, env, false);
}

/// Removes a venv's Python parts, keeping the env's other files (the setup
/// log, activation scripts, build record).
fn clearVenv(c: Ctx, venv_dir: []const u8) !void {
    for ([_][]const u8{ "bin", "lib", "lib64", "include", "pyvenv.cfg" }) |p| {
        const path = try Io.Dir.path.join(c.arena, &.{ venv_dir, p });
        // A file, a link (lib64, not followed) or a directory; a missing
        // one is fine. A part that cannot be removed would leave stale
        // links behind, so fail instead.
        Io.Dir.cwd().deleteTree(c.io, path) catch |err|
            return fail(c, "Could not remove {s}: {t}", .{ path, err });
    }
}

/// Fails setup when the interpreter the venv will run on does not satisfy the
/// project's requires-python: the existing venv's, which ensureVenv keeps,
/// else `chosen`. It runs before the venv is made, so a failed setup leaves no
/// venv with the wrong Python behind. A version or specifier it cannot read
/// only warns.
fn checkRequiresPython(
    c: Ctx,
    opts: Options,
    env: *const Map,
    chosen: Chosen,
    chosen_version: ?[]const u8,
    rp: RequiresPython,
) !void {
    const a = c.arena;
    const io = c.io;
    const kept = try keepsVenv(c, opts.venv_dir, chosen, if (opts.box) |b| b.image_id else null);
    const interpreter = if (kept) try Io.Dir.path.join(
        a,
        &.{ opts.venv_dir, "bin", "python" },
    ) else chosen.path;
    const out = std.mem.trim(
        u8,
        (if (kept) capture(c, opts.box, &.{ interpreter, "--version" }, env) else chosen_version) orelse "",
        " \r\n",
    );
    const version = std.mem.cutPrefix(u8, out, "Python ") orelse {
        warn(
            c,
            "Could not read the version of {s}; skipping the requires-python check.",
            .{interpreter},
        );
        return;
    };
    const ok = python.satisfies(rp.spec, version) catch {
        warn(
            c,
            "Cannot read requires-python '{s}' in {s}; skipping the check.",
            .{ rp.spec, rp.file },
        );
        return;
    };
    if (ok) return info(
        c,
        "Python {s} satisfies requires-python '{s}' from {s}",
        .{ version, rp.spec, rp.file },
    );

    const name = opts.env_name;
    if (kept) {
        return fail(
            c,
            "Environment '{s}' was created with Python {s}, but {s} requires Python '{s}'. Remove it with 'zenv rm {s}', then run 'zenv setup {s}' again with a matching Python.",
            .{ name, version, rp.file, rp.spec, name, name },
        );
    }
    const use_pinned = opts.flags.use_default_python;
    output.printError(
        io,
        "{s} requires Python '{s}', but the selected interpreter, {s} ({s}), is Python {s}.",
        .{ rp.file, rp.spec, chosen.description, chosen.path, version },
    );
    if (chosen.source == .image) {
        output.printError(io, "Use an image whose Python matches, then run the setup again.", .{});
        return error.ProcessError;
    }
    output.printError(io, "Make zenv select a matching Python, then run the setup again:", .{});

    // What makes selectPython pick another interpreter: a module Python wins
    // over all but --python, and fallback_python wins over the pinned Python.
    const modules_hint = "load a matching Python through \"modules\" in zenv.json ('module spider Python' lists the versions)";
    if (chosen.source == .module) {
        output.printError(io, "  - {s}", .{modules_hint});
        return error.ProcessError;
    }
    if (use_pinned or opts.env_config.fallback_python == null) {
        var matching: std.ArrayList([]const u8) = .empty;
        for (python.installedVersions(c) catch &.{}) |v| {
            if (python.satisfies(rp.spec, v) catch false) try matching.append(a, v);
        }
        if (matching.items.len > 0) {
            output.printError(
                io,
                "  - pin a matching Python zenv installed ({s}): zenv python pin {s}",
                .{ try std.mem.join(a, ", ", matching.items), matching.items[0] },
            );
        } else {
            output.printError(
                io,
                "  - build one with zenv: zenv python install <version>, then zenv python pin <version>",
                .{},
            );
        }
    }
    if (!use_pinned) {
        output.printError(
            io,
            "  - point \"fallback_python\" in zenv.json at a matching interpreter",
            .{},
        );
        if (c.getEnv("LMOD_CMD") != null or c.getEnv("MODULESHOME") != null) output.printError(
            io,
            "  - {s}",
            .{modules_hint},
        );
    }
    return error.ProcessError;
}

/// Installs pip into a venv that has none (zenv-made venvs start without it).
/// Only for pip mode; with uv, the pip upgrade step installs it.
fn seedPip(
    c: Ctx,
    box: ?*const Box,
    env: *const Map,
    venv_python: []const u8,
    chosen: Chosen,
) !void {
    if (capture(c, box, &.{ venv_python, "-m", "pip", "--version" }, env) != null) return;
    info(c, "Installing pip into the venv", .{});
    if (capture(c, box, &.{ venv_python, "-c", "import ensurepip" }, env) != null) {
        const t = try runStep(
            c,
            box,
            &.{ venv_python, "-m", "ensurepip", "--upgrade", "--default-pip" },
            env,
            null,
        );
        if (!t.success()) return fail(c, "ensurepip failed to install pip into the venv.", .{});
    } else if (capture(c, box, &.{ chosen.path, "-m", "pip", "--version" }, env) != null) {
        const t = try runStep(
            c,
            box,
            &.{ chosen.path, "-m", "pip", "--python", venv_python, "install", "pip" },
            env,
            null,
        );
        if (!t.success()) return fail(
            c,
            "Could not install pip with {s}'s pip (needs pip >= 22.3). With uv on PATH (and no --pip), zenv installs with uv instead.",
            .{chosen.description},
        );
    } else {
        return fail(
            c,
            "{s} has neither ensurepip nor pip, so pip cannot be installed into the venv. With uv on PATH (and no --pip), zenv installs with uv instead.",
            .{chosen.description},
        );
    }
}

// ---------------------------------------------------------------------------
// Installs
// ---------------------------------------------------------------------------

/// The uv that installs packages for `choice`, from zenv's own PATH; null
/// means pip. `auto` takes uv when PATH has one and otherwise falls back to
/// pip; `uv` fails without one.
pub fn resolveUv(c: Ctx, choice: Installer) !?[]const u8 {
    if (choice == .pip) return null;
    if (try envspec.resolveCommand(c.arena, c.io, "uv", c.getEnv("PATH"))) |uv| return uv;
    if (choice == .uv) return fail(
        c,
        "'uv' command not found, but --uv was specified. Install uv, or drop --uv to fall back to pip.",
        .{},
    );
    info(c, "'uv' not found on PATH; installing with pip", .{});
    return null;
}

/// The installer argv: `<uv> pip install [--no-cache] --link-mode=copy ARGS`
/// with `uv`, else `<venv python> -m pip install [--no-cache-dir] ARGS`.
/// `in_image`: pip builds in isolation, as an image need not hold the build
/// dependencies.
fn installerArgv(
    a: Allocator,
    venv_python: []const u8,
    uv: ?[]const u8,
    no_cache: bool,
    in_image: bool,
    args: []const []const u8,
) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    if (uv) |exe| {
        try argv.appendSlice(a, &.{ exe, "pip", "install" });
        if (no_cache) try argv.append(a, "--no-cache");
        try argv.append(a, "--link-mode=copy");
    } else {
        try argv.appendSlice(a, &.{ venv_python, "-m", "pip", "install" });
        // Builds see the module stack's PYTHONPATH, so they can use build
        // dependencies that modules provide (see the README).
        if (!in_image) try argv.append(a, "--no-build-isolation");
        if (no_cache) try argv.append(a, "--no-cache-dir");
    }
    try argv.appendSlice(a, args);
    return argv.items;
}

fn install(
    c: Ctx,
    opts: Options,
    venv_python: []const u8,
    env: *const Map,
    args: []const []const u8,
    what: []const u8,
) !void {
    // Only `zenv add --dry-run` sets dry_run; setup never does.
    const all = if (opts.flags.dry_run) try std.mem.concat(c.arena, []const u8, &.{ args, &.{"--dry-run"} }) else args;
    const argv = try installerArgv(c.arena, venv_python, opts.uv, opts.flags.no_cache, opts.box != null, all);
    const t = try runStep(c, opts.box, argv, env, opts.project_dir);
    if (!t.success()) return fail(c, "Installation failed while {s}.", .{what});
}

const Override = struct { name: []const u8, requirement: []const u8, module_version: []const u8 };
const Plan = struct { install: []const []const u8, overrides: []const Override };

/// The project name a requirement line starts with (`numpy>=1.26` -> numpy).
fn requirementName(line: []const u8) []const u8 {
    var end: usize = 0;
    while (end < line.len) : (end += 1) {
        const c = line[end];
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '-')) break;
    }
    return line[0..end];
}

/// Splits `deps` into what to install and what the loaded modules already
/// provide (by normalised name). With `force`, everything is installed.
fn planInstall(
    a: Allocator,
    reqs: []const []const u8,
    module_pkgs: []const Package,
    force: bool,
) !Plan {
    var to_install: std.ArrayList([]const u8) = .empty;
    var overrides: std.ArrayList(Override) = .empty;
    const provided = try providedMap(a, module_pkgs);
    for (reqs) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (!force) {
            const name = try deps.canonicalName(a, requirementName(line));
            if (name.len > 0) {
                if (provided.get(name)) |version| {
                    try overrides.append(
                        a,
                        .{ .name = name, .requirement = line, .module_version = version },
                    );
                    continue;
                }
            }
        }
        try to_install.append(a, line);
    }
    return .{ .install = to_install.items, .overrides = overrides.items };
}

/// `pkgs` by canonical name, mapped to their versions.
fn providedMap(a: Allocator, pkgs: []const Package) !std.StringHashMapUnmanaged([]const u8) {
    var provided: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (pkgs) |p| try provided.put(a, try deps.canonicalName(a, p.name), p.version);
    return provided;
}

/// The packages of `pkgs` that can be pinned. A version that does not start
/// with a digit is no PEP 440 release uv would accept, and one bad constraint
/// fails the whole file, so such a package is left out.
fn pinnable(a: Allocator, pkgs: []const Package) ![]const Package {
    var pins: std.ArrayList(Package) = .empty;
    for (pkgs) |p| {
        if (p.version.len > 0 and std.ascii.isDigit(p.version[0])) try pins.append(a, p);
    }
    return pins.items;
}

/// Constraint lines pinning each of `pins` to its version (`numpy==1.26.4`).
fn constraintLines(a: Allocator, pins: []const Package) ![]const []const u8 {
    const lines = try a.alloc([]const u8, pins.len);
    for (pins, lines) |p, *line| line.* = try std.fmt.allocPrint(a, "{s}=={s}", .{ p.name, p.version });
    return lines;
}

const stub_script =
    \\import os, re, sys, zipfile
    \\from email.parser import BytesHeaderParser
    \\from pip._vendor.packaging.version import Version, InvalidVersion
    \\out, args = sys.argv[1], sys.argv[2:]
    \\for name, version, path in zip(args[::3], args[1::3], args[2::3]):
    \\    try:
    \\        version = str(Version(version))
    \\    except InvalidVersion:
    \\        continue
    \\    meta = f"Metadata-Version: 2.1\nName: {name}\nVersion: {version}\n"
    \\    if path:
    \\        with open(path, "rb") as f:
    \\            headers = BytesHeaderParser().parse(f)
    \\        for key in ("Provides-Extra", "Requires-Dist"):
    \\            for value in headers.get_all(key, []):
    \\                if key == "Provides-Extra" or re.search(r"\bextra\b", value.partition(";")[2]):
    \\                    meta += f"{key}: {value}\n"
    \\    stem = re.sub(r"[-_.]+", "_", name).lower() + "-" + version
    \\    info = stem + ".dist-info/"
    \\    with zipfile.ZipFile(os.path.join(out, stem + "-py3-none-any.whl"), "w") as z:
    \\        z.writestr(info + "METADATA", meta)
    \\        z.writestr(info + "WHEEL", "Wheel-Version: 1.0\nGenerator: zenv\nRoot-Is-Purelib: true\nTag: py3-none-any\n")
    \\        z.writestr(info + "RECORD", "")
;

fn writeStubs(
    c: Ctx,
    box: ?*const Box,
    venv_python: []const u8,
    env: *const Map,
    dir: []const u8,
    pins: []const Package,
) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(c.arena, &.{ venv_python, "-I", "-c", stub_script, dir });
    for (pins) |p| try argv.appendSlice(c.arena, &.{ p.name, p.version, p.metadata });
    const t = try runStep(c, box, argv.items, env, null);
    if (!t.success()) return fail(c, "Could not write the module package stubs ({f}).", .{t});
}

/// `uv pip compile` output split into the lines to install and the pinned
/// provided packages the resolution uses, which stay with the modules.
const Resolved = struct { install: []const []const u8, reused: []const []const u8 };

fn splitResolved(
    a: Allocator,
    text: []const u8,
    provided: *const std.StringHashMapUnmanaged([]const u8),
) !Resolved {
    var to_install: std.ArrayList([]const u8) = .empty;
    var reused: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const name = try deps.canonicalName(a, requirementName(line));
        try (if (provided.contains(name)) &reused else &to_install).append(a, line);
    }
    return .{ .install = to_install.items, .reused = reused.items };
}

/// The argv that resolves `reqs` under `constraints` for the venv's Python,
/// finding the pinned versions among the stub wheels in `stubs`, and writes
/// the pinned result to `out`.
fn compileArgv(
    a: Allocator,
    uv: []const u8,
    venv_python: []const u8,
    no_cache: bool,
    reqs: []const u8,
    constraints: []const u8,
    stubs: []const u8,
    links: ?[]const u8,
    out: []const u8,
) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{
        uv,            "pip",           "compile", "--python", venv_python,
        "--no-header", "--no-annotate", "--quiet",
    });
    if (no_cache) try argv.append(a, "--no-cache");
    if (links) |dirs| {
        var it = std.mem.tokenizeAny(u8, dirs, " \t\n");
        while (it.next()) |dir| try argv.appendSlice(a, &.{ "--find-links", dir });
    }
    try argv.appendSlice(a, &.{ "-c", constraints, "--find-links", stubs, "-o", out, reqs });
    return argv.items;
}

/// Where the packages the venv uses without installing them come from: the
/// loaded modules (on PYTHONPATH) or the container image (its site-packages).
const Source = enum {
    modules,
    image,

    fn noun(s: Source) []const u8 {
        return switch (s) {
            .modules => "loaded modules",
            .image => "container image",
        };
    }

    fn provides(s: Source) []const u8 {
        return switch (s) {
            .modules => "the loaded modules provide",
            .image => "the container image provides",
        };
    }

    /// What --force gives, for the message on a failed resolution. A module
    /// package on PYTHONPATH comes before the venv's own copy at runtime; the
    /// image's site-packages come after the venv's.
    fn forceNote(s: Source) []const u8 {
        return switch (s) {
            .modules => "--force installs every dependency into the venv, but the modules' copies on PYTHONPATH still come first at runtime.",
            .image => "--force installs every dependency into the venv, where it takes precedence over the image's copy.",
        };
    }
};

/// Whether installs resolve against the provided packages
/// (`installAgainstProvided`): with uv, when there are any.
fn resolvesAgainstProvided(uv: ?[]const u8, provided: []const Package) bool {
    return uv != null and provided.len > 0;
}

/// The requirements the resolution against the provided packages starts from:
/// all of them, including those on provided packages that `plan` keeps apart,
/// so an incompatible one fails the resolution like any other conflict.
fn resolveInput(a: Allocator, plan: Plan) ![]const []const u8 {
    const lines = try a.alloc([]const u8, plan.install.len + plan.overrides.len);
    @memcpy(lines[0..plan.install.len], plan.install);
    for (plan.overrides, lines[plan.install.len..]) |o, *line| line.* = o.requirement;
    return lines;
}

fn installRequirements(
    c: Ctx,
    opts: Options,
    venv_python: []const u8,
    env: *const Map,
    plan: Plan,
    provided: []const Package,
    source: Source,
) !void {
    const resolves = resolvesAgainstProvided(opts.uv, provided);
    const extras = for (plan.overrides) |o| {
        if (std.mem.findScalar(u8, o.requirement, '[') != null) break true;
    } else false;
    const pin_provided = !resolves and (source == .image or extras) and provided.len > 0;
    if (opts.flags.force_deps) {
        info(c, "Using --force: installing all specified dependencies", .{});
    } else if (!resolves and !pin_provided) {
        for (plan.overrides) |o| info(
            c,
            "Excluding '{s}' (provided by the {s} as {s}=={s})",
            .{ o.requirement, source.noun(), o.name, o.module_version },
        );
    }
    const lines = if (resolves or pin_provided) try resolveInput(c.arena, plan) else plan.install;
    if (lines.len == 0) {
        info(c, "No dependencies to install.", .{});
        return;
    }

    // Passed as a file so requirement lines keep their exact syntax.
    const cwd = Io.Dir.cwd();
    const path = try Io.Dir.path.join(c.arena, &.{ opts.venv_dir, "requirements.install.txt" });
    try cwd.writeFile(c.io, .{ .sub_path = path, .data = try linesOf(c.arena, lines) });
    defer cwd.deleteFile(c.io, path) catch {};

    if (resolves) return installAgainstProvided(c, opts, venv_python, env, path, provided, source);
    info(
        c,
        "Installing {d} package(s) ({d} provided by the {s})",
        .{ plan.install.len, plan.overrides.len, source.noun() },
    );
    if (pin_provided) {
        const constraints = try writeConstraints(c, opts.venv_dir, try pinnable(c.arena, provided));
        defer cwd.deleteFile(c.io, constraints) catch {};
        info(c, "Keeping {d} package(s) of the {s} at their versions", .{ provided.len, source.noun() });
        install(c, opts, venv_python, env, &.{ "-c", constraints, "-r", path }, "installing dependencies") catch |err| {
            info(c, "A requirement may need another version of a package {s}. {s}", .{ source.provides(), source.forceNote() });
            return err;
        };
        return;
    }
    try install(c, opts, venv_python, env, &.{ "-r", path }, "installing dependencies");
}

/// Writes `pins` as a constraints file in the venv directory and returns its
/// path; the caller deletes it.
fn writeConstraints(c: Ctx, venv_dir: []const u8, pins: []const Package) ![]const u8 {
    const path = try Io.Dir.path.join(c.arena, &.{ venv_dir, "constraints.modules.txt" });
    try Io.Dir.cwd().writeFile(
        c.io,
        .{ .sub_path = path, .data = try linesOf(c.arena, try constraintLines(c.arena, pins)) },
    );
    return path;
}

/// uv sees no packages outside the venv, so it would install a module or image
/// package again when a requirement depends on it (a module's copy on
/// PYTHONPATH then still comes first at runtime). Instead the requirements are
/// resolved with the provided packages pinned as constraints (found as stub
/// wheels, see `stub_script`), and the rest of the resolution is installed
/// with --no-deps. A requirement that needs another version of a provided
/// package fails the resolution; --force installs it.
fn installAgainstProvided(
    c: Ctx,
    opts: Options,
    venv_python: []const u8,
    env: *const Map,
    reqs_path: []const u8,
    provided: []const Package,
    source: Source,
) !void {
    const a = c.arena;
    const cwd = Io.Dir.cwd();
    const join = Io.Dir.path.join;
    const pins = try pinnable(a, provided);
    const constraints = try writeConstraints(c, opts.venv_dir, pins);
    defer cwd.deleteFile(c.io, constraints) catch {};
    const stubs = try join(a, &.{ opts.venv_dir, ".zenv_module_stubs" });
    cwd.deleteTree(c.io, stubs) catch {};
    try cwd.createDirPath(c.io, stubs);
    defer cwd.deleteTree(c.io, stubs) catch {};
    try writeStubs(c, opts.box, venv_python, env, stubs, pins);
    const resolved_path = try join(a, &.{ opts.venv_dir, "requirements.resolved.txt" });
    defer cwd.deleteFile(c.io, resolved_path) catch {};

    info(
        c,
        "Resolving dependencies against {d} package(s) from the {s}",
        .{ provided.len, source.noun() },
    );
    const argv = try compileArgv(
        a,
        opts.uv.?,
        venv_python,
        opts.flags.no_cache,
        reqs_path,
        constraints,
        stubs,
        env.get("UV_FIND_LINKS"),
        resolved_path,
    );
    const t = try runStep(c, opts.box, argv, env, opts.project_dir);
    if (!t.success()) return fail(
        c,
        "The dependencies cannot be resolved with the package versions {s} (uv's report above). Change the requirements or the {s}. {s}",
        .{ source.provides(), source.noun(), source.forceNote() },
    );
    const text = cwd.readFileAlloc(c.io, resolved_path, a, .limited(16 * 1024 * 1024)) catch |err|
        return fail(c, "Could not read the resolved requirements: {t}", .{err});

    const map = try providedMap(a, provided);
    const r = try splitResolved(a, text, &map);
    if (r.reused.len > 0) info(
        c,
        "Using {d} package(s) from the {s} that the dependencies need: {s}",
        .{ r.reused.len, source.noun(), try std.mem.join(a, ", ", r.reused) },
    );
    if (r.install.len == 0) {
        info(c, "No dependencies to install.", .{});
        return;
    }
    if (opts.flags.dry_run) {
        info(c, "Checking what installing {d} resolved package(s) with --no-deps would change", .{r.install.len});
    } else info(c, "Installing {d} resolved package(s) with --no-deps", .{r.install.len});
    try cwd.writeFile(c.io, .{ .sub_path = resolved_path, .data = try linesOf(a, r.install) });
    try install(
        c,
        opts,
        venv_python,
        env,
        &.{ "--no-deps", "-r", resolved_path },
        "installing dependencies",
    );
}

/// `zenv add` with uv in an env whose modules put Python packages on
/// PYTHONPATH (in `env`, the activated environment): installs `package` as
/// setup installs dependencies, resolved together with the env's recorded
/// requirements against the module packages, so a module package it depends
/// on is used rather than installed again. Returns false, having installed
/// nothing, when PYTHONPATH provides no packages or `flags` has --force (the
/// env's own setup flags): a plain `uv pip install` is right then. With
/// `flags.dry_run` uv only reports what the install would change.
pub fn addWithModules(
    c: Ctx,
    uv: []const u8,
    venv_dir: []const u8,
    project_dir: []const u8,
    env: *const Map,
    package: []const u8,
    flags: Flags,
) !bool {
    if (flags.force_deps) return false;
    const a = c.arena;
    const pkgs = try scanPythonPath(a, c.io, env.get("PYTHONPATH") orelse "");
    if (pkgs.len == 0) return false;

    var reqs: std.ArrayList([]const u8) = .empty;
    for (try readRecord(a, c.io, venv_dir)) |line| {
        if (!deps.samePackage(line, package)) try reqs.append(a, line);
    }
    try reqs.append(a, package);

    // uv runs without PYTHONPATH, as in setup.
    var uv_env = try env.clone(a);
    _ = uv_env.orderedRemove("PYTHONPATH");
    const cfg: config.Env = .{ .allocator = a };
    const opts: Options = .{
        .env_config = &cfg,
        .env_name = "",
        .venv_dir = venv_dir,
        .project_dir = project_dir,
        .deps = reqs.items,
        .flags = flags,
        .uv = uv,
    };
    const plan = try planInstall(a, reqs.items, pkgs, false);
    const venv_python = try Io.Dir.path.join(a, &.{ venv_dir, "bin", "python" });
    try installRequirements(c, opts, venv_python, &uv_env, plan, pkgs, .modules);
    return true;
}

/// The requirement lines of `<venv_dir>/requirements.txt`, the record of
/// what setup (and `zenv add` since) installed. Empty when there is none.
fn readRecord(a: Allocator, io: Io, venv_dir: []const u8) ![]const []const u8 {
    const path = try Io.Dir.path.join(a, &.{ venv_dir, "requirements.txt" });
    const text = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(16 * 1024 * 1024)) catch
        return &.{};
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len > 0 and line[0] != '#') try lines.append(a, line);
    }
    return lines.items;
}

/// Records `package` in `<venv_dir>/requirements.txt`, replacing an earlier
/// line for the same package, so the next `zenv add` resolves with it.
pub fn recordAdded(a: Allocator, io: Io, venv_dir: []const u8, package: []const u8) !void {
    var lines: std.ArrayList([]const u8) = .empty;
    for (try readRecord(a, io, venv_dir)) |line| {
        if (!deps.samePackage(line, package)) try lines.append(a, line);
    }
    try lines.append(a, package);
    const path = try Io.Dir.path.join(a, &.{ venv_dir, "requirements.txt" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = try linesOf(a, lines.items) });
}

/// Drops `package` from `<venv_dir>/requirements.txt`, so the next
/// `zenv add` no longer resolves with it.
pub fn recordRemoved(a: Allocator, io: Io, venv_dir: []const u8, package: []const u8) !void {
    const before = try readRecord(a, io, venv_dir);
    var lines: std.ArrayList([]const u8) = .empty;
    for (before) |line| {
        if (!deps.samePackage(line, package)) try lines.append(a, line);
    }
    if (lines.items.len == before.len) return;
    const path = try Io.Dir.path.join(a, &.{ venv_dir, "requirements.txt" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = try linesOf(a, lines.items) });
}

/// `lines`, each ended by a newline.
fn linesOf(a: Allocator, lines: []const []const u8) ![]const u8 {
    var text: Io.Writer.Allocating = .init(a);
    for (lines) |line| try text.writer.print("{s}\n", .{line});
    return text.written();
}

/// Writes the validated dependencies to `<venv_dir>/requirements.txt`, the
/// record of what setup installed.
fn writeRequirements(c: Ctx, venv_dir: []const u8, reqs: []const []const u8) !void {
    const path = try Io.Dir.path.join(c.arena, &.{ venv_dir, "requirements.txt" });
    info(c, "Writing {d} validated dependencies to {s}", .{ reqs.len, path });
    const text = if (reqs.len > 0) try linesOf(c.arena, reqs) else blk: {
        warn(
            c,
            "No valid dependencies found! Writing only a comment to requirements file.",
            .{},
        );
        break :blk "# No valid dependencies found\n";
    };
    try Io.Dir.cwd().writeFile(c.io, .{ .sub_path = path, .data = text });
    info(c, "Created requirements file: {s}", .{path});
}

fn installEditable(c: Ctx, opts: Options, venv_python: []const u8, env: *const Map) !void {
    info(c, "Installing the project as an editable package", .{});
    const join = Io.Dir.path.join;
    if (!runtime.isFile(c.io, try join(c.arena, &.{ opts.project_dir, "setup.py" })) and
        !runtime.isFile(c.io, try join(c.arena, &.{ opts.project_dir, "pyproject.toml" })))
    {
        warn(
            c,
            "No setup.py or pyproject.toml found in {s}; skipping editable install.",
            .{opts.project_dir},
        );
        return;
    }
    const args: []const []const u8 = &.{ "--editable", ".", "--no-deps" };
    const argv = try installerArgv(c.arena, venv_python, opts.uv, opts.flags.no_cache, opts.box != null, args);
    const t = try runStep(c, opts.box, argv, env, opts.project_dir);
    if (t.success()) {
        info(c, "Installed the project as an editable package", .{});
    } else {
        warn(
            c,
            "Editable install failed; check setup.py / pyproject.toml. Continuing without it.",
            .{},
        );
    }
}

// ---------------------------------------------------------------------------
// Hooks and summary
// ---------------------------------------------------------------------------

/// Copies setup.script into `<venv>/scripts/setup_hook.sh`. A configured hook
/// that cannot be copied is a hard error: the env would silently diverge from
/// zenv.json.
fn copySetupHook(c: Ctx, opts: Options) !?[]const u8 {
    const src = opts.env_config.setup.script orelse return null;
    return shell.copyHookScript(
        c.arena,
        c.io,
        src,
        opts.venv_dir,
        "setup_hook.sh",
        opts.project_dir,
    ) catch |err|
        return fail(c, "Failed to copy setup script '{s}': {t}", .{ src, err });
}

/// Runs setup.commands (under `set -e`) and then setup.script in one bash (in
/// an image without bash, sh), in the activated env, from the project directory. A failing command fails
/// setup; a failing hook script only warns.
fn runHooks(c: Ctx, opts: Options, env: *const Map, hook: ?[]const u8) !void {
    const commands = opts.env_config.setup.commands.items;
    if (commands.len == 0 and hook == null) return;

    var script: Io.Writer.Allocating = .init(c.arena);
    const w = &script.writer;
    try w.writeAll("set -e\n");
    if (commands.len > 0) {
        info(c, "Running custom setup commands", .{});
        for (commands) |cmd| try w.print("{s}\n", .{cmd});
    }
    // `set +e`: bash 3.2 (macOS /bin/bash) otherwise aborts inside the
    // sourced file despite the `||`; bash 5 already ignores -e there.
    if (hook) |path| try w.print(
        \\set +e
        \\echo 'INFO: Running setup script: {0f}'
        \\. '{0f}' || echo "WARNING: Setup script failed with exit code $?"
        \\
    , .{shell.sq(path)});
    // An image need not have bash.
    const argv: []const []const u8 = if (opts.box != null)
        &.{ "/bin/sh", "-c", container.pick_shell, script.written() }
    else
        &.{ "/bin/bash", "-c", script.written() };
    const t = try runStep(c, opts.box, argv, env, opts.project_dir);
    if (!t.success()) return fail(c, "Custom setup commands failed ({f}).", .{t});
}

/// Reports dependencies served by module packages, flagging versions that do
/// not satisfy the requirement. Runs in the venv's Python for `packaging`
/// (pip's vendored copy if needed); rows arrive as argv triples.
const override_script =
    \\import sys
    \\def load():
    \\    for mod in ("packaging.requirements", "pip._vendor.packaging.requirements"):
    \\        try:
    \\            return __import__(mod, fromlist=["Requirement"]).Requirement
    \\        except Exception:
    \\            pass
    \\Requirement = load()
    \\args = sys.argv[1:]
    \\rows = []
    \\for i in range(0, len(args) - 2, 3):
    \\    name, req, ver = args[i], args[i + 1], args[i + 2]
    \\    spec, status = req, "?"
    \\    if Requirement is not None:
    \\        try:
    \\            r = Requirement(req)
    \\            spec = str(r.specifier) or "(any)"
    \\            status = "ok" if r.specifier.contains(ver, prereleases=True) else "CONFLICT"
    \\        except Exception:
    \\            pass
    \\    rows.append((name, spec, ver, status))
    \\headers = ("PACKAGE", "REQUIRED", "MODULE VERSION", "STATUS")
    \\widths = [max(len(str(r[i])) for r in [headers] + rows) for i in range(4)]
    \\fmt = lambda c: "    " + "  ".join(str(c[i]).ljust(widths[i]) for i in range(4))
    \\print(fmt(headers))
    \\for r in rows:
    \\    color = "\033[1;33m" if r[3] == "CONFLICT" else "\033[0;32m" if r[3] == "ok" else ""
    \\    print(color + fmt(r) + ("\033[0m" if color else ""))
;

fn printOverrides(
    c: Ctx,
    box: ?*const Box,
    env: *const Map,
    venv_python: []const u8,
    overrides: []const Override,
    source: Source,
) !void {
    info(c, "Dependencies provided by the {s} (used instead of your requirements):", .{source.noun()});
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(c.arena, &.{ venv_python, "-c", override_script });
    for (overrides) |o| try argv.appendSlice(
        c.arena,
        &.{ o.name, o.requirement, o.module_version },
    );
    const ok = if (runStep(c, box, argv.items, env, null)) |t| t.success() else |_| false;
    if (!ok) {
        for (overrides) |o| info(
            c,
            "    {s}  {s}  {s}",
            .{ o.name, o.requirement, o.module_version },
        );
    }
    info(c, "STATUS 'CONFLICT' means the provided version does not satisfy your requirement.", .{});
    switch (source) {
        .modules => {
            info(c, "You can keep using the module-provided package as-is. If you require the exact", .{});
            info(c, "version, unload the corresponding module and re-run 'zenv setup' to install it.", .{});
        },
        .image => info(
            c,
            "If you require the exact version, re-run 'zenv setup' with --force to install it into the venv.",
            .{},
        ),
    }
}

// ============================ Tests ============================
const testing = std.testing;

test "parseSnapshot splits base, loaded and failed, keeping multi-line values" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = "ZENV:BASE\x00PATH=/usr/bin\x00FZF=--a\n--b\x00ZENV:FAILED\x00bad/1\x00ZENV:LOADED\x00PATH=/m/bin:/usr/bin\x00FZF=--a\n--b\x00EMPTY=\x00";
    const s = try parseSnapshot(a, data);
    try testing.expectEqual(@as(usize, 2), s.base.len);
    try testing.expectEqualStrings("--a\n--b", s.base[1].value);
    try testing.expectEqual(@as(usize, 3), s.loaded.len);
    try testing.expectEqualStrings("", s.loaded[2].value);
    try testing.expectEqualStrings("bad/1", s.failed[0]);

    try testing.expectError(error.InvalidSnapshot, parseSnapshot(a, "ZENV:BASE\x00A=1\x00"));
    try testing.expectError(error.InvalidSnapshot, parseSnapshot(a, "A=1\x00ZENV:LOADED\x00"));
}

test "moduleDelta: prepends added path parts, sets changed vars, skips noise" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = [_]Entry{
        .{ .name = "PATH", .value = "/usr/bin" },
        .{ .name = "SHLVL", .value = "1" },
        .{ .name = "KEEP", .value = "same" },
        .{ .name = "MANPATH", .value = "/m" },
        .{ .name = "CPATH", .value = "/base" },
        .{ .name = "OLD_LIB", .value = "old" },
    };
    const loaded = [_]Entry{
        .{ .name = "PATH", .value = "/gcc/bin:/usr/bin" },
        .{ .name = "LD_LIBRARY_PATH", .value = "/gcc/lib" },
        .{ .name = "SHLVL", .value = "2" },
        .{ .name = "KEEP", .value = "same" },
        .{ .name = "MANPATH", .value = "/other" }, // base gone: whole value prepended
        .{ .name = "CPATH", .value = "/inc:/base:/tail" }, // put on both sides
        .{ .name = "BANNER", .value = "line1\nline2" },
        .{ .name = "BASH_FUNC_module%%", .value = "() { :; }" },
    };
    const d = try moduleDelta(a, &base, &loaded);
    try testing.expect(!d.untrusted);
    try testing.expectEqual(@as(usize, 7), d.ops.len);
    try testing.expectEqual(envspec.OpKind.unset, d.ops[6].op);
    try testing.expectEqualStrings("OLD_LIB", d.ops[6].name);
    try testing.expectEqualStrings("/gcc/bin", d.ops[0].value);
    try testing.expectEqual(envspec.OpKind.prepend, d.ops[1].op);
    try testing.expectEqualStrings("/gcc/lib", d.ops[1].value);
    try testing.expectEqualStrings("/other", d.ops[2].value);
    try testing.expectEqual(envspec.OpKind.prepend, d.ops[3].op);
    try testing.expectEqualStrings("/inc", d.ops[3].value);
    try testing.expectEqual(envspec.OpKind.append, d.ops[4].op);
    try testing.expectEqualStrings("/tail", d.ops[4].value);
    try testing.expectEqualStrings("line1\nline2", d.ops[5].value);

    // A component match only: "/us" is not the start of "/usr/bin".
    const s = splitAround("/usr/bin:/us", "/us");
    try testing.expectEqualStrings("/usr/bin", s.before);
    try testing.expectEqualStrings("", s.after);

    const odd = [_]Entry{.{ .name = "has-dash", .value = "x" }};
    try testing.expect((try moduleDelta(a, &.{}, &odd)).untrusted);
}

test "planInstall excludes module-provided packages by normalised name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const reqs = [_][]const u8{ "numpy>=1.26", "Scikit_Learn==1.5", "# comment", "", "requests" };
    const mods = [_]Package{ .{ .name = "numpy", .version = "1.26.4" }, .{
        .name = "scikit-learn",
        .version = "1.4.0",
    } };

    const p = try planInstall(a, &reqs, &mods, false);
    try testing.expectEqual(@as(usize, 1), p.install.len);
    try testing.expectEqualStrings("requests", p.install[0]);
    try testing.expectEqual(@as(usize, 2), p.overrides.len);
    try testing.expectEqualStrings("scikit-learn", p.overrides[1].name);
    try testing.expectEqualStrings("1.4.0", p.overrides[1].module_version);

    const forced = try planInstall(a, &reqs, &mods, true);
    try testing.expectEqual(@as(usize, 3), forced.install.len);
    try testing.expectEqual(@as(usize, 0), forced.overrides.len);

    // Resolving against the modules puts the excluded requirements back.
    const input = try resolveInput(a, p);
    const want = [_][]const u8{ "requests", "numpy>=1.26", "Scikit_Learn==1.5" };
    try testing.expectEqual(want.len, input.len);
    for (want, input) |w, g| try testing.expectEqualStrings(w, g);
    try testing.expect(resolvesAgainstProvided("/opt/uv", &mods));
    try testing.expect(!resolvesAgainstProvided(null, &mods));
    try testing.expect(!resolvesAgainstProvided("/opt/uv", &.{}));
}

test "parseMetadata reads Name and Version from the headers only" {
    const meta = "Metadata-Version: 2.1\r\nname: Zope.Interface\r\nVersion: 6.0\r\n\r\nName: not-a-header\n";
    const pkg = parseMetadata(meta).?;
    try testing.expectEqualStrings("Zope.Interface", pkg.name);
    try testing.expectEqualStrings("6.0", pkg.version);
    try testing.expect(parseMetadata("Metadata-Version: 2.1\nName: x\n\nVersion: 1\n") == null);
    // A folded header line is part of the previous header, not a header.
    const folded = parseMetadata(
        "Name: real\nSummary: a summary that\n  Name: wraps onto a second line\nVersion: 2\n",
    ).?;
    try testing.expectEqualStrings("real", folded.name);
    try testing.expectEqualStrings("2", folded.version);
}

test "scanPythonPath finds dist-info, egg-info and eggs in PYTHONPATH order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const cwd = Io.Dir.cwd();

    const root = ".zig-cache/tmp/zenv-scan-pythonpath-test";
    cwd.deleteTree(io, root) catch {};
    defer cwd.deleteTree(io, root) catch {};
    const files = [_][2][]const u8{
        .{ root ++ "/first/numpy-1.26.4.dist-info/METADATA", "Name: numpy\nVersion: 1.26.4\n" },
        .{ root ++ "/first/old_pkg-0.1-py3.9.egg-info/PKG-INFO", "Name: old-pkg\nVersion: 0.1\n" },
        .{ root ++ "/first/flat.egg-info", "Name: flat\nVersion: 2.0\n" },
        .{ root ++ "/first/broken-1.0.dist-info/RECORD", "" }, // no METADATA: skipped
        .{
            root ++ "/second/NumPy-2.0.dist-info/METADATA",
            "Name: NumPy\nVersion: 2.0\n",
        }, // shadowed
        .{
            root ++ "/third/legacy-3.0-py3.9.egg/EGG-INFO/PKG-INFO",
            "Name: legacy\nVersion: 3.0\n",
        },
    };
    for (files) |f| {
        try cwd.createDirPath(io, Io.Dir.path.dirname(f[0]).?);
        try cwd.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    }

    const pp = root ++ "/first::" ++ root ++ "/missing:" ++ root ++ "/second:" ++ root ++ "/third/legacy-3.0-py3.9.egg";
    const pkgs = try scanPythonPath(a, io, pp);
    try testing.expectEqual(@as(usize, 4), pkgs.len);
    try testing.expectEqualStrings("flat", pkgs[0].name);
    try testing.expectEqualStrings("numpy", pkgs[1].name);
    try testing.expectEqualStrings("1.26.4", pkgs[1].version); // first on the path wins
    try testing.expectEqualStrings("old-pkg", pkgs[2].name);
    try testing.expectEqualStrings("legacy", pkgs[3].name);
}

test "installerArgv for uv and pip" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const uv = try installerArgv(a, "/v/bin/python", "/opt/uv/bin/uv", true, false, &.{ "-r", "f" });
    const want_uv = [_][]const u8{
        "/opt/uv/bin/uv",
        "pip",
        "install",
        "--no-cache",
        "--link-mode=copy",
        "-r",
        "f",
    };
    try testing.expectEqual(want_uv.len, uv.len);
    for (want_uv, uv) |w, g| try testing.expectEqualStrings(w, g);

    const pip = try installerArgv(a, "/v/bin/python", null, false, false, &.{ "--upgrade", "pip" });
    const want_pip = [_][]const u8{
        "/v/bin/python",
        "-m",
        "pip",
        "install",
        "--no-build-isolation",
        "--upgrade",
        "pip",
    };
    try testing.expectEqual(want_pip.len, pip.len);
    for (want_pip, pip) |w, g| try testing.expectEqualStrings(w, g);

    // In an image pip builds in isolation.
    const in_image = try installerArgv(a, "/v/bin/python", null, true, true, &.{ "-r", "f" });
    const want_image = [_][]const u8{ "/v/bin/python", "-m", "pip", "install", "--no-cache-dir", "-r", "f" };
    try testing.expectEqual(want_image.len, in_image.len);
    for (want_image, in_image) |w, g| try testing.expectEqualStrings(w, g);
}

test "parseProbe reads the image's Python and environment" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try parseProbe(
        a,
        "ZENV:PYTHON\x00/usr/local/bin/python3\x00ZENV:ENV\x00PATH=/usr/local/bin:/usr/bin\x00" ++
            "MULTI=a\nb=c\x00PWD=/w\x00SHLVL=1\x00BASH_FUNC_module%%=() { :; }\x00EMPTY=\x00",
    );
    try testing.expectEqualStrings("/usr/local/bin/python3", p.python.?);
    try testing.expectEqualStrings("/usr/local/bin:/usr/bin", p.env.get("PATH").?);
    try testing.expectEqualStrings("a\nb=c", p.env.get("MULTI").?);
    try testing.expectEqualStrings("", p.env.get("EMPTY").?);
    try testing.expect(p.env.get("PWD") == null);
    try testing.expectEqualStrings("1", p.env.get("SHLVL").?);
    try testing.expect(p.env.get("BASH_FUNC_module%%") == null);

    // An image without Python reports an empty path.
    const none = try parseProbe(a, "ZENV:PYTHON\x00\x00ZENV:ENV\x00PATH=/bin\x00");
    try testing.expect(none.python == null);
    try testing.expectEqualStrings("/bin", none.env.get("PATH").?);

    try testing.expectError(error.InvalidProbe, parseProbe(a, ""));
    try testing.expectError(error.InvalidProbe, parseProbe(a, "PATH=/bin\x00"));
    try testing.expectError(error.InvalidProbe, parseProbe(a, "ZENV:PYTHON\x00/p\x00ZENV:ENV\x00junk\x00"));
}

test "parsePackages keeps the first of a name and skips broken lines" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const pkgs = try parsePackages(
        arena.allocator(),
        "torch\t2.5.1+cu124\nPyYAML\t6.0.2\r\nnoversion\npyyaml\t5.0\n\t1.0\n",
    );
    try testing.expectEqual(@as(usize, 2), pkgs.len);
    try testing.expectEqualStrings("torch", pkgs[0].name);
    try testing.expectEqualStrings("2.5.1+cu124", pkgs[0].version);
    try testing.expectEqualStrings("PyYAML", pkgs[1].name);
    try testing.expectEqualStrings("6.0.2", pkgs[1].version);
}

test "place wraps a container step in the runtime and sets the whole environment" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var host = Map.init(a);
    try host.put("PATH", "/usr/bin:/bin");
    const c = @import("test_support.zig").ctx(a, &host);
    var env = Map.init(a);
    try env.put("PATH", "/venv/bin:/usr/local/bin");
    try env.put("VIRTUAL_ENV", "/venv");
    try env.put("API_TOKEN", "it's-secret");

    // On the host a step is started as given.
    const local = try place(c, null, &.{ "python", "-V" }, &env, "/proj");
    try testing.expectEqual(@as(usize, 2), local.argv.len);
    try testing.expect(local.env == &env);
    try testing.expectEqualStrings("/proj", local.cwd.?);

    const io = testing.io;
    const cwd = Io.Dir.cwd();
    const cache = try cwd.realPathFileAlloc(io, ".zig-cache", a);
    const root = try Io.Dir.path.join(a, &.{ cache, "tmp", "zenv-place-test" });
    cwd.deleteTree(io, root) catch {};
    defer cwd.deleteTree(io, root) catch {};
    try cwd.createDirPath(io, root);

    const box: Box = .{
        .img = .{ .runtime = .docker, .image = "py:3" },
        .venv_dir = root,
        .image_id = "sha256:1",
        .paths = &.{},
        .host_env = host,
        .env = env,
        .python = "/usr/local/bin/python3",
    };
    const inside = try place(c, &box, &.{ "python", "-V" }, &env, "/proj");
    defer inside.cleanup(io);
    const env_file = inside.env_file.?;
    const want = [_][]const u8{
        "docker", "run",                "--rm", "--init", "--entrypoint", "",
        "-w",     "/proj",              "py:3", "env",    "-i",           "/bin/sh",
        "-c",     container_env_runner, "zenv", env_file, "python",       "-V",
    };
    try testing.expectEqual(want.len, inside.argv.len);
    for (want, inside.argv) |w, g| try testing.expectEqualStrings(w, g);
    try testing.expect(inside.env == &box.host_env);
    try testing.expect(inside.cwd == null);

    // Env values live in a 0600 file rather than argv, and cleanup removes it.
    const st = try cwd.statFile(io, env_file, .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), st.permissions.toMode() & 0o777);
    const content = try cwd.readFileAlloc(io, env_file, a, .limited(4096));
    try testing.expect(std.mem.find(u8, content, "export API_TOKEN='it'\\''s-secret'\n") != null);
    inside.cleanup(io);
    try testing.expect(!runtime.exists(io, env_file));
}

test "constraintLines pins provided packages and skips versions uv would reject" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pkgs = [_]Package{
        .{ .name = "numpy", .version = "1.26.4" },
        .{ .name = "torch", .version = "2.9.1+cu130" },
        .{ .name = "odd", .version = "unknown" },
        .{ .name = "empty", .version = "" },
    };
    const lines = try constraintLines(a, try pinnable(a, &pkgs));
    try testing.expectEqual(@as(usize, 2), lines.len);
    try testing.expectEqualStrings("numpy==1.26.4", lines[0]);
    try testing.expectEqualStrings("torch==2.9.1+cu130", lines[1]);
}

test "splitResolved keeps provided packages out of the install list" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pkgs = [_]Package{
        .{ .name = "idna", .version = "3.6" },
        .{ .name = "Charset_Normalizer", .version = "3.3.2" },
    };
    const map = try providedMap(a, &pkgs);
    const text =
        \\certifi==2026.10.23
        \\charset-normalizer==3.3.2
        \\    # via requests
        \\idna==3.6
        \\
        \\mylib @ file:///src/mylib
        \\requests==2.34.2
        \\
    ;
    const r = try splitResolved(a, text, &map);
    const want_install = [_][]const u8{ "certifi==2026.10.23", "mylib @ file:///src/mylib", "requests==2.34.2" };
    try testing.expectEqual(want_install.len, r.install.len);
    for (want_install, r.install) |w, g| try testing.expectEqualStrings(w, g);
    try testing.expectEqual(@as(usize, 2), r.reused.len);
    try testing.expectEqualStrings("charset-normalizer==3.3.2", r.reused[0]);
    try testing.expectEqualStrings("idna==3.6", r.reused[1]);
}

test "useHostUvSettings replaces the image's UV_* with the host's" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = Map.init(a);
    try env.put("UV_CACHE_DIR", "/opt/uv/cache");
    try env.put("UV_OVERRIDE", "/etc/uv-overrides.txt");
    try env.put("UV_COMPILE_BYTECODE", "1");
    try env.put("HOME", "/home/me");
    try useHostUvSettings(a, &env, &.{
        .{ .name = "UV_CACHE_DIR", .value = "/scratch/me/uv" },
        .{ .name = "UV_INDEX_URL", .value = "https://mirror/simple" },
    });
    try testing.expectEqualStrings("/scratch/me/uv", env.get("UV_CACHE_DIR").?);
    try testing.expectEqualStrings("https://mirror/simple", env.get("UV_INDEX_URL").?);
    try testing.expect(env.get("UV_OVERRIDE") == null);
    try testing.expect(env.get("UV_COMPILE_BYTECODE") == null);
    try testing.expectEqualStrings("/home/me", env.get("HOME").?);
}

test "recordAdded replaces the package's earlier line; recordRemoved drops it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const cwd = Io.Dir.cwd();
    const root = ".zig-cache/tmp/zenv-record-added-test";
    cwd.deleteTree(io, root) catch {};
    defer cwd.deleteTree(io, root) catch {};
    try cwd.createDirPath(io, root);

    try testing.expectEqual(@as(usize, 0), (try readRecord(a, io, root)).len);
    try recordAdded(a, io, root, "numpy");
    try cwd.writeFile(io, .{
        .sub_path = root ++ "/requirements.txt",
        .data = "# comment\nnumpy>=1.26\n\nRequests==2.0\n",
    });
    try recordAdded(a, io, root, "requests>=2.30");
    const lines = try readRecord(a, io, root);
    try testing.expectEqual(@as(usize, 2), lines.len);
    try testing.expectEqualStrings("numpy>=1.26", lines[0]);
    try testing.expectEqualStrings("requests>=2.30", lines[1]);

    try recordRemoved(a, io, root, "Numpy>=2");
    try recordRemoved(a, io, root, "absent");
    const left = try readRecord(a, io, root);
    try testing.expectEqual(@as(usize, 1), left.len);
    try testing.expectEqualStrings("requests>=2.30", left[0]);
}

test "compileArgv resolves for the venv's Python under the constraints" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const argv = try compileArgv(
        a,
        "/opt/uv",
        "/v/bin/python",
        true,
        "reqs.txt",
        "c.txt",
        "stubs",
        "local  /wheels",
        "out.txt",
    );
    const want = [_][]const u8{
        "/opt/uv",      "pip",           "compile", "--python",   "/v/bin/python",
        "--no-header",  "--no-annotate", "--quiet", "--no-cache", "--find-links",
        "local",        "--find-links",  "/wheels", "-c",         "c.txt",
        "--find-links", "stubs",         "-o",      "out.txt",    "reqs.txt",
    };
    try testing.expectEqual(want.len, argv.len);
    for (want, argv) |w, g| try testing.expectEqualStrings(w, g);
}

test "hasPythonVenv: bin/ alone is a Python-free env, any venv part is not" {
    const test_support = @import("test_support.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const c = test_support.ctx(arena.allocator(), &test_support.no_env);
    const io = c.io;
    const cwd = Io.Dir.cwd();

    const root = ".zig-cache/tmp/zenv-has-python-venv-test";
    cwd.deleteTree(io, root) catch {};
    defer cwd.deleteTree(io, root) catch {};
    try cwd.createDirPath(io, root ++ "/bin");
    try cwd.writeFile(io, .{ .sub_path = root ++ "/bin/hello", .data = "#!/bin/sh\n" });
    try testing.expect(!try hasPythonVenv(c, root));

    try cwd.writeFile(io, .{ .sub_path = root ++ "/pyvenv.cfg", .data = "home = /usr/bin\n" });
    try testing.expect(try hasPythonVenv(c, root));
    try cwd.deleteFile(io, root ++ "/pyvenv.cfg");
    try cwd.writeFile(io, .{ .sub_path = root ++ "/bin/python", .data = "" });
    try testing.expect(try hasPythonVenv(c, root));
}

test "runWithoutPython keeps bin/ and refuses a leftover Python venv" {
    const test_support = @import("test_support.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = test_support.ctx(a, &test_support.no_env);
    const io = c.io;
    const cwd = Io.Dir.cwd();

    const root = ".zig-cache/tmp/zenv-run-without-python-test";
    cwd.deleteTree(io, root) catch {};
    defer cwd.deleteTree(io, root) catch {};
    try cwd.createDirPath(io, root ++ "/bin");
    try cwd.writeFile(io, .{ .sub_path = root ++ "/bin/hello", .data = "#!/bin/sh\n" });

    var cfg = config.Env.init(a);
    cfg.python = false;
    const opts = Options{
        .env_config = &cfg,
        .env_name = "plain",
        .venv_dir = root,
        .project_dir = ".",
        .deps = &.{},
        .flags = .{},
    };

    // No module system in the test environment and no hooks: only bin/ is made.
    try runWithoutPython(c, opts, null);
    try cwd.access(io, root ++ "/bin/hello", .{});
    try cwd.access(io, root ++ "/.gitignore", .{});
    try testing.expect(!try hasPythonVenv(c, root));

    // The env had Python before: refused, nothing removed.
    try cwd.createDirPath(io, root ++ "/lib");
    try testing.expectError(error.ProcessError, runWithoutPython(c, opts, null));
    try cwd.access(io, root ++ "/lib", .{});
    try cwd.access(io, root ++ "/bin/hello", .{});
}

test "runStep copies merged output and is not held up by a background child" {
    const test_support = @import("test_support.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var env = Map.init(arena.allocator());
    try env.put("PATH", "/usr/bin:/bin");
    const c = test_support.ctx(arena.allocator(), &env);

    const start = Io.Timestamp.now(c.io, .awake);
    const term = try runStep(
        c,
        null,
        &.{ "sh", "-c", "echo out; echo err >&2; (sleep 5; echo late) & exit 7" },
        &env,
        null,
    );
    try testing.expectEqual(runtime.Term{ .exited = 7 }, term);
    try testing.expect(start.untilNow(c.io, .awake).toSeconds() < 4);
}

test "addedPath and inPathList: only directories the modules put on PATH" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ops = [_]envspec.Op{
        .{ .op = .prepend, .name = "PATH", .value = "/sw/python/3.12/bin:/sw/gcc/bin" },
        .{ .op = .set, .name = "PYTHONPATH", .value = "/sw/lib" },
        .{ .op = .append, .name = "PATH", .value = "/sw/tail/bin" },
    };
    const added = try addedPath(a, &ops);
    try std.testing.expectEqualStrings("/sw/python/3.12/bin:/sw/gcc/bin:/sw/tail/bin", added);
    try std.testing.expect(inPathList("/sw/python/3.12/bin", added));
    try std.testing.expect(inPathList("/sw/tail/bin/", added));
    try std.testing.expect(!inPathList("/usr/bin", added));
    try std.testing.expect(!inPathList("/usr/bin", ""));
}

test "keepsVenv rejects container image updates and host-to-container switches" {
    const test_support = @import("test_support.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const cwd = Io.Dir.cwd();
    const cache = try cwd.realPathFileAlloc(io, ".zig-cache", a);
    const root = try Io.Dir.path.join(a, &.{ cache, "tmp", "zenv-keepsvenv-test" });
    cwd.deleteTree(io, root) catch {};
    defer cwd.deleteTree(io, root) catch {};

    const info_v: venv.Interpreter = .{
        .major = 3,
        .minor = 12,
        .version = "3.12.4",
        .abiflags = "",
        .base_executable = "/usr/bin/python3.12",
        .real_executable = "/usr/bin/python3.12",
        .lib64_link = false,
        .scripts = try Io.Dir.path.join(a, &.{ root, "bin" }),
        .purelib = try Io.Dir.path.join(a, &.{ root, "lib", "python3.12", "site-packages" }),
        .platlib = try Io.Dir.path.join(a, &.{ root, "lib", "python3.12", "site-packages" }),
    };
    try venv.createFrom(a, io, &info_v, root, true, "sha256:old-image");
    const c = test_support.ctx(a, &test_support.no_env);
    const chosen: Chosen = .{
        .path = "/usr/bin/python3.12",
        .real = "/usr/bin/python3.12",
        .description = "container Python",
        .source = .image,
    };

    try testing.expect(try keepsVenv(c, root, chosen, "sha256:old-image"));
    // Updated image with same Python path must not keep the old venv.
    try testing.expect(!try keepsVenv(c, root, chosen, "sha256:new-image"));
    // Switching from container to host must not keep the container venv.
    try testing.expect(!try keepsVenv(c, root, .{
        .path = "/usr/bin/python3.12",
        .real = "/usr/bin/python3.12",
        .description = "system Python",
        .source = .system,
    }, null));
}
