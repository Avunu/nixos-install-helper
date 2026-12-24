#!/usr/bin/env bash
# tests/bootstrap-host.sh SCRIPTS APP — scripts/bootstrap-host.sh with the template and the
# settings schema APP (lib.mkHost's `bootstrap`) gives it. git, age and ssh-keygen are real;
# `nix flake lock` needs a network, so nix is a stand-in, and gum prints.
set -euo pipefail

scripts=$1 app=$2
work=$(mktemp -d)
export HOME="$work/home"
mkdir -p "$work/bin" "$HOME/.ssh"
ssh-keygen -q -t ed25519 -N '' -f "$HOME/.ssh/id_ed25519"
git config --global user.name test
git config --global user.email test@example.invalid

stub() { printf '#!%s\n%s\n' "$(command -v bash)" "$2" >"$work/bin/$1" && chmod +x "$work/bin/$1"; }
stub gum '[ "$1" = style ] && printf "%s\n" "${@: -1}"'
stub gh 'exit 1'
stub nix '[ "$1 $2" = "flake lock" ] && echo "{}" >"$3/flake.lock"'
export PATH="$work/bin:$PATH"

# The program sets IH_* and then runs the script; take the first half from it.
program=$(grep -o '/nix/store/[^ "]*/bin/bootstrap-host' "$app" | head -n1)
# shellcheck source=/dev/null
source <(grep '^export IH_' "$program")
[ -n "$IH_SCHEMA" ] && [ -n "$IH_HOST_TEMPLATE" ]
export IH_SCRIPTS="$scripts" IH_NONINTERACTIVE=1 IH_REPO_OWNER=owner IH_REPO_NAME=repo

failed=0
n=0
# run SETTINGS — in a new directory; sets dir, rc and log.
run() {
    n=$((n + 1))
    dir="$work/$n"
    mkdir -p "$dir/installer"
    printf '%s' "$1" >"$dir/installer/testMachine-settings.json"
    rc=0
    log=$(cd "$dir" && bash -euo pipefail "$scripts/bootstrap-host.sh" 2>&1) || rc=$?
}
fail() {
    echo "FAIL $1 (exit $rc)"
    printf '%s\n' "$log"
    failed=1
}

# refuses SETTINGS MESSAGE — stops with MESSAGE, having written nothing.
refuses() {
    run "$1"
    if [ "$rc" -ne 0 ] && [[ "$log" == *"$2"* ]] &&
        [ "$(cd "$dir" && find . -type f)" = ./installer/testMachine-settings.json ]; then
        echo "ok   refuses $1"
    else
        fail "should refuse $1 with '$2'"
    fi
}
# creates SETTINGS NAME — a committed repository for NAME.
creates() {
    run "$1"
    if [ "$rc" -eq 0 ] && [ "$(git -C "$dir" log --format=%s)" = "init: $2" ] &&
        [ -z "$(git -C "$dir" status --porcelain)" ] &&
        [ "$(cat "$dir/testMachine-settings.json")" = "$1" ] &&
        nixfmt --check "$dir/flake.nix" && head -n1 "$dir/flake.nix" | grep -q "^# $2 " &&
        ! grep -rE --exclude-dir=.git '@[A-Z_]+@' "$dir" &&
        age -d -i "$HOME/.ssh/id_ed25519" "$dir/secrets/key.age" | grep -q '^AGE-SECRET-KEY-'; then
        echo "ok   creates $2 from $1"
    else
        fail "should create $2 from $1"
    fi
}

creates '{"hostName":"good-host"}' good-host
creates '{}' nixos
refuses '{"hostName":"Bad_Host"}' "Allowed: Lowercase letters, digits and hyphens."
refuses '{"hostName":"-x"}' "not a valid host name"
refuses '{"hostName":"good\n"}' "line break"
refuses '{"hostName":"a|b"}' "double quote, backslash, dollar, ampersand or pipe"
refuses '{"hostName":"a b"}' "not printable ASCII without spaces"
refuses '{"hostName":"a\u0000b"}' "NUL byte"
refuses '{"hostName":""}' "is empty"
refuses '{"hostName":null}' "is null, not a string"
refuses '{"hostName":7}' "is a number, not a string"
refuses '{"hostname":"x"}' "Rename it to hostName"
refuses '{"hostName":"x","hostname":"x"}' "both hostName and hostname"
refuses '{} {}' "not a single JSON object"
refuses '[]' "not a single JSON object"
exit "$failed"
