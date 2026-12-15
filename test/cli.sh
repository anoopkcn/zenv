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
cat >zenv.json <<'JSON'
{"base_dir":"../shared","one":{"target_machines":["*"],"python":false,"env":{"MARK":"before","EXPANDED":"${HOME}","LIST":{"prepend":"here"},"DIRS":"${ZENV_ENV_DIR} ${ZENV_ENV_DIR}"}}}
JSON
"$zenv" setup one >log
envdir="$root/shared/one"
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
if command -v zsh >/dev/null; then
    (
        export LIST=there
        source "$script"
        zsh -efc 'source "$1"; test "$LIST" = here:there; deactivate; test "$LIST" = there; test -z "${ZENV_ENV_DIR+x}"' zsh "$script"
    )
fi
if command -v tcsh >/dev/null; then
    printf 'source "%s"\nprintenv LIST\ndeactivate\nprintenv MARK\nprintenv LIST\n' "$envdir/activate.csh" >check.csh
    test "$(LIST=$'a\nb' MARK=$'first\nsecond' tcsh -f check.csh)" = $'here:a\nb\nfirst\nsecond\na\nb'
fi

cat >zenv.json <<'JSON'
{"broken":{"target_machines":["*"],"modules":["missing"],"python":false},"optional":{"target_machines":["*"],"python":false,"activate":{"commands":["false"]}}}
JSON
LMOD_CMD=/usr/bin/false reject setup broken
"$zenv" setup optional >log
test "$("$zenv" run optional echo passed)" = passed
echo 'CLI checks passed'
