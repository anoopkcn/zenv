# add --dry-run to zenv add and zenv remove

- STATUS: CLOSED
- PRIORITY: 100
- TAGS:

Adding a package can upgrade or downgrade packages that are already installed, and `zenv add` gives no way to see that before it happens. `zenv add <name|id|.> <package> --dry-run` should resolve the package, print the changes it would make to the venv and the manifest it would record the package in, and then change nothing. `zenv remove` gets the same flag for symmetry. The flag name and the "Would ..." wording follow `zenv clean --dry-run` (task 20261112-195604).

## Findings (checked 2026-12-03)

Both installers were run against the `claude-tools` venv, asking for `pillow<11` while pillow 13.0.0 was installed.

uv 0.13.7 reports the whole change with `uv pip install --dry-run`:

```text
Would uninstall 1 package
Would install 1 package
 - pillow==13.0.0
 + pillow==10.4.0
```

pip 26.3 prints only `Would install pillow-10.4.0` for `python -m pip install --dry-run`. It does not say that 13.0.0 would be removed, so a downgrade looks like a plain install. `pip install --dry-run --report -` writes the resolved packages as JSON, which zenv can compare with the installed versions to print the same `-` and `+` lines as uv.

## Plan

The first step covers plain venvs with both installers:

- `src/cli.zig`: accept `--dry-run` for `add` and `remove`.
- `src/commands.zig`, `installPackage`: pass `--dry-run` to uv. For pip, run `--dry-run --report -`, compare the report with the installed versions, and print the changes in uv's format.
- `src/commands.zig`, `handleAdd`: settle the record target as now, print where the package would be recorded, and return before `autosetup.Change.begin`, `envbuild.recordAdded`, `sources.record` and the group replay, so neither the manifest nor the build record changes.
- `src/commands.zig`, `handleRemove`: report the manifest the package would be removed from and whether it would be uninstalled or kept because another manifest still records it, without changing either.
- Container envs (`addByRebuild`): refuse `--dry-run` with a clear message, since their install happens by rebuilding the env in the image.
- `src/help.zig` and `README.md`: document the flag.

The second step covers envs whose modules provide Python packages. `envbuild.addWithModules` resolves with `uv pip compile` against the recorded requirements and then installs with `--no-deps -r`. A dry run there would stop after the compile and compare the pinned list with what is installed. This case matters most, because a surprise change to a package that a module provides is easy to miss.

Left for a separate decision: a plain `zenv add` could run the dry run first and warn whenever an installed package would be downgraded. It would cost one extra resolve per add.

## Resolution (2026-12-03)

Both steps of the plan are done, so every env except a container env supports the dry run.

- `src/cli.zig`: new flag `--dry-run` (field `dry_run`). It is no build token, so setup never sees it.
- `src/commands.zig`, `handleAdd`: a container env refuses `--dry-run`, and an env without a venv is not built first. Otherwise it runs the installer's dry run, prints the manifest the package would be recorded in, and returns before `Change.begin`, `recordAdded` and `sources.record`.
- `src/commands.zig`, `installPackage`: uv gets `--dry-run`. pip runs `pip_dry_run`, a short Python script that reads `pip install --dry-run --report -` and prints the changes in uv's format. Only packages in the venv itself count as installed, so a package on PYTHONPATH is never shown as removed.
- `src/envbuild.zig`: `install` adds `--dry-run` when the flags have `dry_run`. `installPackage` sets it in the setup flags it passes to `addWithModules`, so the final `uv pip install --no-deps -r` gets `--dry-run`. The resolution against the module packages runs as usual, so a conflict with a module package fails the dry run.
- `src/commands.zig`, `handleRemove`: with `--dry-run` it looks the package up with `.check` instead of removing it, leaves the venv's requirements record alone, and `uninstallPackage` stops after its probe. The place the package is removed from is left out of the other places that still record it, which matters only for a dry run, since a real removal drops every matching entry. It works for container envs too, since the probe only reads.
- `src/help.zig` and `README.md` document the flag.

Checked on the Mac with scratch `ZENV_DIR`s: `zig build test` passes. In a plain venv with pillow 11.3.0, `zenv add dr "pillow<11" --dry-run` shows `- pillow==11.3.0` and `+ pillow==10.4.0` with uv and with `--pip`. A new package with dependencies, a package that is already satisfied ("Would make no changes"), and an unresolvable version (exit 1) also behave as expected with both installers. After each dry run, `requirements.txt` and `zenv.json` are unchanged, the installed versions are unchanged, and the next `zenv run` does not rebuild. `zenv remove --dry-run` reports a package it would uninstall, a package that stays because zenv.json still records it, and refuses one that is not recorded. To check module packages, idna 3.6 and pillow 10.4.0 were put on PYTHONPATH through the env's `env` key. The dry run for `requests` then reuses idna and lists the four other packages, `idna>=3.7` fails the resolution, and with `--pip`, `pillow==11.3.0` is shown as a new install, not as a change to the 10.4.0 on PYTHONPATH. No temporary files were left in the venv.

Not checked: a real HPC module stack, a container env (the refusal in `add` and the dry run of `remove`), and `--group` with a pyproject.toml.

Still open as a separate decision: a plain `zenv add` could run the dry run first and warn whenever an installed package would be downgraded.
