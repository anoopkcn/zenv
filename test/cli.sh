set -euo pipefail

zenv=$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
cd "$root"
root=$(pwd -P)
export HOME="$root/home" ZENV_DIR="$root/state" JUPYTER_DATA_DIR="$root/jupyter" TMPDIR="$root/tmp"
export UV_OFFLINE=1 PIP_NO_INDEX=1 PIP_DISABLE_PIP_VERSION_CHECK=1 UV_PYTHON_DOWNLOADS=never
unset ZENV_NO_AUTO_SETUP ZENV_RUN_SHELL VIRTUAL_ENV PYTHONHOME PYTHONPATH ZENV_ENV_DIR _ZENV_ACTIVE
mkdir "$HOME" "$TMPDIR" "a project" other bin
export PATH="$root/bin:$PATH"

reject() {
    if "$zenv" "$@" >"$root/stdout" 2>"$root/stderr"; then
        printf 'Unexpected success for zenv %s\n' "$*" >&2
        exit 1
    fi
}

cd "a project"
mkdir -p src/bin src/lib src/include
touch src/{bin,lib,include}/keep
echo keep >src/.gitignore
echo '{"base_dir":".","src":{"target_machines":["*"]}}' >zenv.json
reject setup src
echo '{"base_dir":".","src":{"target_machines":["*"],"python":false}}' >zenv.json
reject setup src
reject register src
for part in bin lib include; do test -f "src/$part/keep"; done
grep -qx keep src/.gitignore
test ! -e src/.zenv.owner
ln -s "$root/other" link
echo '{"base_dir":"link/..","a":{"target_machines":["*"],"python":false}}' >zenv.json
mkdir "$root/a"
cd "$root/a"
ln -s "$root/other" link
cp "$root/a project/zenv.json" .
reject setup a
test ! -e .zenv.owner
cd "$root/a project"
reject init base_dir

cat >zenv.json <<'JSON'
{"base_dir":"../shared","one":{"target_machines":["*"],"python":false,"env":{"MARK":"before","EXPANDED":"${HOME}","LIST":{"prepend":"here"},"DIRS":"${ZENV_ENV_DIR} ${ZENV_ENV_DIR}"}}}
JSON
"$zenv" setup one >log
envdir="$root/shared/one"
cp "$ZENV_DIR/registry.json" saved
cp zenv.json original
reject rm one --dry-run
reject rm one extra
reject rename one --dry-run
reject rename one two extra
reject deregister one extra
reject alias create one nick extra
reject alias remove nick extra
reject jupyter remove one extra
reject add one dep extra
reject remove one dep extra
cmp original zenv.json
cmp saved "$ZENV_DIR/registry.json"
test -f "$envdir/activate.sh"
cp zenv.json ../other
(cd ../other && reject setup one)
mv "$envdir/.zenv.owner" legacy-owner
(cd ../other && reject setup one)
"$zenv" setup one >log
test -s "$envdir/.zenv.owner"
test "$("$zenv" run one -- printenv MARK)" = before
printf 'echo script-ok\n' >program
chmod +x program
test "$("$zenv" run one ./program)" = script-ok
chmod -x program
status=0
"$zenv" run one ./program 2>error || status=$?
test "$status" = 126
test "$(wc -l <error)" -eq 1
cp "$envdir/zenv-env.json" spec
for broken in missing invalid unsupported; do
    case "$broken" in
        missing) mv "$envdir/zenv-env.json" hidden ;;
        invalid) echo broken >"$envdir/zenv-env.json" ;;
        unsupported) echo '{"format":99,"name":"one","venv":"/tmp","ops":[]}' >"$envdir/zenv-env.json" ;;
    esac
    reject run one touch escaped
    test ! -e escaped
done
cp spec "$envdir/zenv-env.json"

script=$("$zenv" activate one)
(
    export LIST=there
    source "$script"
    bash -eu -c 'source "$1"; test "$LIST" = here:there; deactivate; test "$LIST" = there; test -z "${ZENV_ENV_DIR+x}"' bash "$script"
    deactivate
    PATH=
    source "$script"
    deactivate
    test "${PATH+x}" = x
    test -z "$PATH"
    unset PATH
    source "$script"
    deactivate
    test -z "${PATH+x}"
)
keeps='source "$1"; PATH="${2%%:*}:/front:$PATH:/back"; LIST="$LIST:more"; deactivate; test "$PATH" = "/front:$2:/back"; test "$LIST" = there:more'
LIST=there bash -eu -c "$keeps" bash "$script" "$PATH"
if command -v zsh >/dev/null; then
    (
        export LIST=there
        source "$script"
        zsh -efc 'source "$1"; test "$LIST" = here:there; deactivate; test "$LIST" = there; test -z "${ZENV_ENV_DIR+x}"' zsh "$script"
    )
    LIST=there zsh -efc "$keeps" zsh "$script" "$PATH"
fi
if command -v tcsh >/dev/null; then
    printf 'source "%s"\nprintenv LIST\ndeactivate\nprintenv MARK\nprintenv LIST\n' "$envdir/activate.csh" >check.csh
    test "$(LIST=$'a\nb' MARK=$'first\nsecond' tcsh -f check.csh)" = $'here:a\nb\nfirst\nsecond\na\nb'
fi

sed 's/shared/second/;s/before/after/' original >zenv.json
test "$(ZENV_NO_AUTO_SETUP=0 "$zenv" run one printenv MARK)" = after
mkdir "$root/second-home"
test "$(HOME="$root/second-home" "$zenv" run one printenv EXPANDED)" = "$root/second-home"
echo malformed >zenv.json
reject rename one two
test -f "$root/second/one/activate.sh"
sed 's/shared/second/' original >project.json
chmod 600 project.json
ln -sf project.json zenv.json
"$zenv" rename one two >log
test -L zenv.json
test -z "$(find project.json ! -perm 0600)"
test "$("$zenv" run two printenv DIRS)" = "$root/a project/../second/two $root/a project/../second/two"
"$zenv" rm two >log
test ! -e "$root/second/two"

cd "$root/other"
echo '{"other":{"target_machines":["impossible-machine-42"],"python":false}}' >zenv.json
"$zenv" setup other --no-host >log
test -z "$("$zenv" activate --auto .)"
echo '{"race":{"target_machines":["*"],"python":false}}' >zenv.json
"$zenv" setup race >log
cat >zenv.json <<'JSON'
{"race":{"target_machines":["*"],"python":false,"setup":{"commands":["echo built >>counter","sleep 0.15"]}}}
JSON
pids=()
for i in 1 2 3 4; do
    "$zenv" run race true >"out$i" 2>"err$i" &
    pids+=("$!")
done
for pid in "${pids[@]}"; do wait "$pid"; done
test "$(wc -l <counter)" -eq 1
"$zenv" setup race >log
test "$(wc -l <counter)" -eq 2

printf '\357\273\277%s\n' '{"plain":{"target_machines":["*"],"python":false}}' >zenv.json
"$zenv" validate >log
echo '{"plain":{"target_machines":["a,b"],"python":false}}' >zenv.json
reject validate
echo '{"bad":{"target_machines":["*"],"python":false,"activate":{"script":"absent"}}}' >zenv.json
reject setup bad
test ! -f .zenv/bad/.zenv.stamp
cd "$root"
mkdir packages
cd packages
python=$(command -v python3)
export CALLS="$root/calls"
cat >"$root/bin/uv" <<'STUB'
#!/bin/sh
echo "$*" >>"$CALLS"
case "$*" in
    *--editable*) exit 1 ;;
esac
STUB
chmod +x "$root/bin/uv"
cat >zenv.json <<JSON
{"pkg":{"target_machines":["*"],"fallback_python":"$python","dependency_file":"requirements.txt","setup":{"commands":["echo built >>builds"]}}}
JSON
cat >requirements.txt <<'REQ'
-r nested.txt
widget>=1
widget<2
widget[extra]
widget<2
split==1 ; python_version < '3.10'
split==2 ; python_version >= '3.10'  # keep this note
REQ
echo '--constraint=constraints.txt' >nested.txt
echo 'pinned==1' >constraints.txt
"$zenv" setup pkg --uv --jupyter >log
"$zenv" setup pkg --uv --jupyter >log
test "$(wc -l <.zenv/pkg/requirements.txt)" -eq 6
echo 'pinned==2' >constraints.txt
"$zenv" run pkg true
test "$(wc -l <builds)" -eq 3
"$zenv" add pkg "split==3 ; python_version >= '3.10'" >log
for file in requirements.txt .zenv/pkg/requirements.txt; do
    grep -q '^split==1' "$file"
    grep -q '^split==3' "$file"
    if grep -q '^split==2' "$file"; then exit 1; fi
done
grep -q '^split==3 .*  # keep this note$' requirements.txt
printf '%s\n' 'locked==1 \' '    --hash=sha256:123' >>requirements.txt
cp requirements.txt original
cp "$CALLS" before-add
reject add pkg locked==2 --dry-run
cmp before-add "$CALLS"
cmp original requirements.txt
"$zenv" setup pkg --uv >log
mv .zenv/pkg/pyvenv.cfg old
reject run pkg touch escaped
test ! -e escaped
"$zenv" setup pkg --uv >log
test -s .zenv/pkg/pyvenv.cfg
"$zenv" jupyter create pkg --name custom --display-name Pretty >log
"$zenv" rename pkg renamed >log
for kernel in zenv-renamed custom; do
    grep -q '"renamed"' "$JUPYTER_DATA_DIR/kernels/$kernel/kernel.json"
done
grep -q Pretty "$JUPYTER_DATA_DIR/kernels/custom/kernel.json"
echo broken >"$JUPYTER_DATA_DIR/kernels/zenv-renamed/kernel.json"
reject setup renamed --uv --jupyter

cat >zenv.json <<JSON
{"pkg":{"target_machines":["*"],"fallback_python":"$python","dependency_file":"pyproject.toml"}}
JSON
cat >pyproject.toml <<'TOML'
[project]
dependencies = ["widget"]
[dependency-groups]
dev = [{include-group = "test-utils"}]
test-utils = [
    {include-group = "base"}
]
base = ["widget"]
[tool.test]
empty = {}
TOML
"$zenv" setup pkg --uv --group dev >log
"$zenv" add pkg test-utils --group dev >log
grep -Fq '{include-group = "test-utils"}, "test-utils"' pyproject.toml
"$zenv" add pkg extra --group test_utils >log
grep -Fq '{include-group = "base"},' pyproject.toml
test "$(grep -c '^test[-_]utils' pyproject.toml)" -eq 1
"$zenv" remove pkg widget >log
grep -q 'stays installed' log
test "$(grep -c '^widget' .zenv/pkg/requirements.txt)" -eq 1
cp pyproject.toml original
echo 'raise RuntimeError("probe failed")' >re.py
reject remove pkg extra --group test-utils
cmp original pyproject.toml
mv re.py unused
reject setup pkg --uv --editable
printf '%s\n' '[project]' 'dynamic = ["dependencies"]' >pyproject.toml
cp pyproject.toml original
cp "$CALLS" before-add
reject add pkg widget --dry-run
cmp before-add "$CALLS"
cmp original pyproject.toml
printf '%s\n' '[tool.demo]' >pyproject.toml
"$zenv" add pkg widget --dry-run >log
grep -q 'Would record .*zenv.json (dependencies)' log

cat >zenv.json <<JSON
{"hook":{"target_machines":["*"],"fallback_python":"$python","dependency_file":"requirements.txt","setup":{"commands":["echo changed >requirements.txt"]}}}
JSON
echo before >requirements.txt
"$zenv" setup hook --uv >log
grep -qx before .zenv/hook/requirements.txt
"$zenv" run hook true
grep -qx changed .zenv/hook/requirements.txt
cat >zenv.json <<'JSON'
{"broken":{"target_machines":["*"],"modules":["missing"],"python":false},"optional":{"target_machines":["*"],"python":false,"activate":{"commands":["false"]}}}
JSON
LMOD_CMD=/usr/bin/false reject setup broken
"$zenv" setup optional >log
test "$("$zenv" run optional echo passed)" = passed
echo 'CLI checks passed'
