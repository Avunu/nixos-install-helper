#!/usr/bin/env bash
set -euo pipefail
# ════════════════════════════════════════════════════════════════════════════
#  configure.sh — render the derived JSON Schema as a gum questionnaire and write
#  a conforming settings.json. Runs on the technician's workstation.
#
#  Env (set by the mkProject app wrapper):
#    IH_SCHEMA       path to the derived Draft-07 schema
#    IH_HINTS        path to { "<dotted.path>": "disk-device" | "net-iface" }
#    IH_HAS_SETTINGS "1" if the schema has any properties, else "0"
#  Arg 1: output path (default ./installer/settings.json).
# ════════════════════════════════════════════════════════════════════════════

OUT="${1:-installer/settings.json}"

if [ "${IH_HAS_SETTINGS:-0}" != "1" ]; then
    gum style --foreground 42 "This project exposes no install-time options — nothing to configure."
    echo "Run the installer directly:  nix run .#install"
    exit 0
fi

SCHEMA=$(cat "$IH_SCHEMA")
HINTS=$(cat "${IH_HINTS:-/dev/null}" 2>/dev/null || echo '{}')

# Resolve a possibly-array JSON Schema `type` to a single primitive (nullable
# types appear as ["string","null"]).
prim_type() {
    jq -r '
      (.type // (if has("enum") then "enum" else "string" end)) as $t
      | if ($t|type) == "array" then ($t | map(select(. != "null")) | .[0]) else $t end
    ' <<<"$1"
}

hint_for() { jq -r --arg n "$1" '.[$n] // empty' <<<"$HINTS"; }

choose_disk() {
    lsblk -dn -o NAME,SIZE,MODEL 2>/dev/null | awk '{printf "/dev/%s  (%s %s)\n",$1,$2,$3}' \
        | gum choose --header "$1" | awk '{print $1}'
}
choose_iface() {
    ip -br link show 2>/dev/null | awk '$1!="lo"{print $1}' | gum choose --header "$1"
}

# Collect one value for a (sub)schema. Prints a JSON value.
#
# Interactive gum widgets read from the controlling terminal (</dev/tty) rather
# than inherited stdin — otherwise, when collect_value runs inside collect_object's
# key loop (or under the wizard, which may redirect stdin), a widget would drain
# the caller's stdin and starve the loop.
collect_value() {
    local schema="$1" name="$2"
    local t; t=$(prim_type "$schema")
    # The default as JSON, if the schema has one. `// empty` would drop a null default, and a nullable option needs null.
    local def; def=$(jq -c 'if has("default") then .default else empty end' <<<"$schema")
    local hint; hint=$(hint_for "$name")
    local desc; desc=$(jq -r '.description // empty' <<<"$schema")
    local header="$name"; [ -n "$desc" ] && header="$name — $desc"

    case "$t" in
      object) collect_object "$schema" "${name}." ;;
      boolean)
        if gum confirm "$header" --default="$(jq -r 'if .default==true then "true" else "false" end' <<<"$schema")" </dev/tty; then echo true; else echo false; fi ;;
      enum)
        local v; v=$(jq -r '.enum[]' <<<"$schema" | gum choose --header "$header")
        jq -n --arg v "$v" '$v' ;;
      integer|number)
        local d; d=$(jq -r '.default // "" | tostring' <<<"$schema")
        local v; v=$(gum input --header "$header" --value "$d" </dev/tty)
        if [ -z "$v" ]; then echo "${def:-null}"; else jq -n --argjson v "$v" '$v'; fi ;;
      array)
        # array of strings → one per line
        local lines; lines=$(gum write --header "$header (one per line)" </dev/tty)
        if [ -z "$lines" ]; then echo '[]'; else jq -R -s 'split("\n") | map(select(length>0))' <<<"$lines"; fi ;;
      string|*)
        local v
        case "$hint" in
          disk-device) v=$(choose_disk "$header") ;;
          net-iface)   v=$(choose_iface "$header") ;;
          *)
            # Free text: asked again until the answer matches the schema's pattern.
            local d pat rc shown
            d=$(jq -r '.default // ""' <<<"$schema")
            pat=$(jq -r '.pattern // empty' <<<"$schema")
            shown="$d"
            while :; do
              # A re-ask is prefilled with the rejected answer, not the default.
              # Cancelling it (Ctrl-C) ends the questionnaire: asked again, it could not be left.
              v=$(gum input --header "$header" --value "$shown" </dev/tty) || return
              # An empty answer takes the default below, unchecked, when the schema has one.
              # Without a default, an empty answer is checked like any other: a pattern may refuse it.
              [ -z "$v" ] && [ -n "$def" ] && break
              [ -z "$pat" ] && break
              rc=0
              jq -en --arg v "$v" --arg p "$pat" '$v | test($p)' >/dev/null 2>&1 || rc=$?
              [ "$rc" -eq 0 ] && break
              if [ "$rc" -ne 1 ]; then
                # jq exits 1 for no match. Any other status means the pattern does not
                # compile: accept the answer unchecked, rather than ask forever.
                echo "$name: the schema pattern cannot be checked (jq exit $rc); accepted unchecked." >&2
                break
              fi
              # What is expected, then the pattern it is checked against.
              if [ -n "$desc" ]; then
                  echo "$name: '$v' is not valid. Expected: ${desc%.}. Pattern: $pat" >&2
              else
                  echo "$name: '$v' is not valid. Pattern: $pat" >&2
              fi
              shown="$v"
            done ;;
        esac
        if [ -z "$v" ]; then echo "${def:-\"\"}"; else jq -n --arg v "$v" '$v'; fi ;;
    esac
}

# Walk an object schema's properties, building a JSON object. Keys are read into
# an array first so the loop does NOT hold stdin — otherwise an interactive gum
# widget in collect_value would consume the remaining keys and truncate the walk.
collect_object() {
    local schema="$1" prefix="$2"
    local out='{}'
    local keys=()
    mapfile -t keys < <(jq -r '.properties // {} | keys[]' <<<"$schema" 2>/dev/null)
    local key sub val
    for key in "${keys[@]}"; do
        [ -z "$key" ] && continue
        sub=$(jq -c --arg k "$key" '.properties[$k]' <<<"$schema")
        val=$(collect_value "$sub" "${prefix}${key}") || return
        out=$(jq -c --arg k "$key" --argjson v "$val" '. + {($k): $v}' <<<"$out")
    done
    echo "$out"
}

gum style --border double --padding "1 2" --border-foreground 212 \
    "Install configuration" "Answer the prompts; flat per-root settings files are written."

# Walk the (nested) schema — its top-level properties are the option roots.
RESULT=$(collect_object "$SCHEMA" "") || {
    rc=$?
    echo "Stopped before the last question: nothing was written." >&2
    exit "$rc"
}

# Validate against the schema before writing (best-effort; non-fatal if the
# validator is unavailable).
if command -v check-jsonschema >/dev/null 2>&1; then
    if ! echo "$RESULT" | check-jsonschema --schemafile "$IH_SCHEMA" /dev/stdin >/dev/null 2>&1; then
        gum style --foreground 196 "Warning: the result did not validate against the schema (continuing)."
    fi
fi

# Write one FLAT <root>-settings.json per option root (the top-level keys of RESULT).
# Each file holds that root's option values directly — no <root> wrapper — so it is
# the exact shape the synthesized /etc/nixos flake (and Cockpit) reads/writes.
OUTDIR=$(dirname "$OUT")
mkdir -p "$OUTDIR"
written=()
while IFS= read -r root; do
    [ -z "$root" ] && continue
    dest="${OUTDIR}/${root}-settings.json"
    jq --arg r "$root" '.[$r]' <<<"$RESULT" > "$dest"
    written+=("$dest")
done < <(jq -r 'keys[]' <<<"$RESULT")

if [ "${#written[@]}" -eq 0 ]; then
    gum style --foreground 214 "No option roots — nothing written."
else
    gum style --foreground 42 "Wrote: ${written[*]}"
fi
[ -n "${IH_CONFIGURE_NO_NEXT:-}" ] || echo "Next:  nix run .#install"
