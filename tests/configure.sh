#!/usr/bin/env bash
# tests/configure.sh SCRIPTS — the questionnaire (scripts/configure.sh) against a gum that
# answers from a list, one line per prompt. "CANCEL" is Ctrl-C.
set -euo pipefail

scripts=$1
work=$(mktemp -d)
mkdir "$work/bin"
cat >"$work/bin/gum" <<'EOF'
#!/usr/bin/env bash
[ "$1" = input ] || exit 0
while [ "$1" != --value ]; do shift; done
printf '%s\n' "$2" >>"$CASE/prefilled"
n=$(wc -l <"$CASE/prefilled")
# Asked more often than the case has answers: end it, so a loop fails instead of hanging.
[ "$n" -le "$(wc -l <"$CASE/answers")" ] || { touch "$CASE/asked-too-often"; kill "$PPID"; exit 1; }
answer=$(sed -n "${n}p" "$CASE/answers")
[ "$answer" != CANCEL ] || exit 130
printf '%s\n' "$answer"
EOF
chmod +x "$work/bin/gum"
sed -i "1s|.*|#!$(command -v bash)|" "$work/bin/gum"
export PATH="$work/bin:$PATH"

failed=0
# case NAME SCHEMA-OF-hostName ANSWERS WANTED-VALUE WANTED-PREFILLS
# WANTED-VALUE is JSON, or "none" for: stopped, and wrote no file.
case_() {
    local name=$1 schema=$2 answers=$3 want=$4 prefills=$5 got rc=0
    export CASE="$work/$name"
    mkdir "$CASE"
    printf '%b' "$answers" >"$CASE/answers"
    jq -n --argjson s "$schema" '{properties: {r: {type: "object", properties: {hostName: $s}}}}' >"$CASE/schema.json"
    # script(1): the prompts read /dev/tty.
    IH_SCHEMA="$CASE/schema.json" IH_HAS_SETTINGS=1 timeout 60 \
        script -qec "bash '$scripts/configure.sh' '$CASE/out/settings.json'" /dev/null \
        </dev/null >"$CASE/log" 2>&1 || rc=$?
    if [ -e "$CASE/out/r-settings.json" ]; then
        got=$(jq -c .hostName "$CASE/out/r-settings.json")
    else
        got=none
        [ "$rc" -ne 0 ] || got="no file, but exit 0"
    fi
    if [ "$got" = "$want" ] && [ ! -e "$CASE/asked-too-often" ] &&
        [ "$(cat "$CASE/prefilled")" = "$(printf '%b' "$prefills")" ]; then
        echo "ok   $name"
    else
        echo "FAIL $name: got $got (exit $rc), wanted $want; prefilled with:"
        cat "$CASE/prefilled" "$CASE/log"
        failed=1
    fi
}

required='{"type":"string","pattern":"^[a-z]+$","description":"Lowercase letters."}'
default='{"type":"string","pattern":"^[a-z]+$","default":"nixos"}'

case_ accepts "$default" 'good\n' '"good"' 'nixos'
case_ asks-again-with-the-rejected-answer "$default" 'Bad\ngood\n' '"good"' 'nixos\nBad'
case_ empty-takes-the-default "$default" '\n' '"nixos"' 'nixos'
case_ empty-is-refused-without-a-default "$required" '\ngood\n' '"good"' '\n'
case_ cancel "$required" 'CANCEL\n' none ''
case_ cancel-with-a-default "$default" 'CANCEL\n' none 'nixos'
case_ cancel-after-a-rejected-answer "$required" 'Bad\nCANCEL\n' none '\nBad'
case_ null-default '{"type":["string","null"],"default":null}' '\n' null ''
case_ unusable-pattern-is-accepted '{"type":"string","pattern":"["}' 'x\n' '"x"' ''
exit "$failed"
