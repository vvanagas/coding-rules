#!/bin/bash
# Verifies that files mirroring the master's always-on invariants are current.
#
# The master's "Mirror note" pins a subset of rules into other files (~/CLAUDE.md
# on deployed hosts, a repo CLAUDE.md). Those copies are paraphrases, so this
# cannot prove they still SAY the same thing. What it does is detect that the
# source moved — turning silent drift into a failing check that forces a re-read.
# A human still reconciles the prose; this only makes the debt visible.
#
# The mirrored rule set is parsed out of the mirror note itself, so widening the
# note (naming another rule) is picked up without editing this script.
#
# Usage: mirror-check.sh [--rules-dir DIR] [--stamp] <target>...
#   --stamp   record the current master state into each target, after review
# Exit: 0 every target current; 1 at least one stale, unstamped, or unreadable.
set -uo pipefail

rules_dir="$(dirname "$0")"
do_stamp=0
targets=()

while [ $# -gt 0 ]; do
  case "$1" in
    --rules-dir) rules_dir="${2:-}"; shift 2 ;;
    --stamp) do_stamp=1; shift ;;
    -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
    *) targets+=("$1"); shift ;;
  esac
done

master="$rules_dir/coding-rules-master.txt"
[ -f "$master" ] || { echo "ERROR: master not found at $master" >&2; exit 1; }
[ ${#targets[@]} -gt 0 ] || { echo "ERROR: no target file given" >&2; exit 1; }

master_version=$(head -1 "$master" | grep -oE 'coding-rules-master v[0-9]+\.[0-9]+')
[ -n "$master_version" ] || { echo "ERROR: no version on the master's first line" >&2; exit 1; }

# --- the mirrored rule set, parsed from the note ------------------------------

note=$(awk '/^Mirror note:/{f=1} f&&/^$/{exit} f{print}' "$master")
[ -n "$note" ] || { echo "ERROR: no 'Mirror note:' paragraph in $master" >&2; exit 1; }

# The note writes ranges with an en dash; normalise so one regex covers both.
note_norm=$(printf '%s' "$note" | sed 's/–/-/g')

expand_ranges() {
  printf '%s' "$1" | grep -oE 'CR-[0-9]+\.[0-9]+-[0-9]+\.[0-9]+' | while read -r range; do
    lo_major=$(printf '%s' "$range" | sed -E 's/^CR-([0-9]+)\..*/\1/')
    lo_minor=$(printf '%s' "$range" | sed -E 's/^CR-[0-9]+\.([0-9]+)-.*/\1/')
    hi_major=$(printf '%s' "$range" | sed -E 's/.*-([0-9]+)\.[0-9]+$/\1/')
    hi_minor=$(printf '%s' "$range" | sed -E 's/.*\.([0-9]+)$/\1/')
    if [ "$lo_major" != "$hi_major" ]; then
      echo "ERROR: cross-section range in mirror note: $range" >&2
      continue
    fi
    for ((minor = lo_minor; minor <= hi_minor; minor++)); do
      printf 'CR-%s.%s\n' "$lo_major" "$minor"
    done
  done
}

# Strip ranges before collecting singles, or their endpoints get counted twice.
singles=$(printf '%s' "$note_norm" \
  | sed -E 's/CR-[0-9]+\.[0-9]+-[0-9]+\.[0-9]+//g' \
  | grep -oE 'CR-[0-9]+\.[0-9]+')

tokens=$({ expand_ranges "$note_norm"; printf '%s\n' "$singles"; } \
  | grep -E '^CR-[0-9]+\.[0-9]+$' | sort -u -V)
[ -n "$tokens" ] || { echo "ERROR: mirror note names no rules" >&2; exit 1; }

token_count=$(printf '%s\n' "$tokens" | grep -c '^CR-')

# Re-collapse consecutive rules into the note's own range notation. The stamp
# rides in CLAUDE.md, which is loaded every session, so it is kept to one short
# line rather than a listing.
format_run() {
  if [ "$2" = "$3" ]; then
    printf '%s.%s' "$1" "$2"
  else
    printf '%s.%s-%s.%s' "$1" "$2" "$1" "$3"
  fi
}

compress_tokens() {
  local out="" run_major="" run_lo="" run_hi="" token major minor
  while read -r token; do
    [ -n "$token" ] || continue
    major=${token#CR-}; major=${major%%.*}
    minor=${token##*.}
    if [ -n "$run_major" ] && [ "$major" = "$run_major" ] && [ "$minor" -eq $((run_hi + 1)) ]; then
      run_hi=$minor
      continue
    fi
    [ -n "$run_major" ] && out+="${out:+,}$(format_run "$run_major" "$run_lo" "$run_hi")"
    run_major=$major; run_lo=$minor; run_hi=$minor
  done
  [ -n "$run_major" ] && out+="${out:+,}$(format_run "$run_major" "$run_lo" "$run_hi")"
  printf 'CR-%s' "$out"
}

tokens_csv=$(compress_tokens <<< "$tokens")

# --- fingerprint of those rules' text ----------------------------------------

rule_text() {
  local token_re="${1//./\\.}"
  awk -v re="^- ${token_re} \\\\[" '
    $0 ~ re { found = 1; print; next }
    found && /^  / { print; next }
    found { exit }
  ' "$master" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//'
}

fingerprint_input=""
while read -r token; do
  [ -n "$token" ] || continue
  text=$(rule_text "$token")
  if [ -z "$text" ]; then
    echo "ERROR: mirror note names ${token}, but the master defines no such rule" >&2
    exit 1
  fi
  fingerprint_input+="${token}|${text}"$'\n'
done <<< "$tokens"

# Truncated deliberately: this detects accidental drift, not a forged collision,
# and every byte here is paid on every session load.
fingerprint=$(printf '%s' "$fingerprint_input" | sha256sum | cut -c1-8)
master_version_short=${master_version##* }

# --- per-target verification --------------------------------------------------

strip_stamp() {
  awk '
    /<!-- mirror-check:/ { skip = 1 }
    skip == 1 { if (/-->/) skip = 0; next }
    { print }
  ' "$1"
}

write_stamp() {
  local file="$1" body
  body=$(strip_stamp "$file")
  {
    printf '%s\n' "$body"
    printf '\n<!-- mirror-check: %s %s sha256:%s -->\n' \
      "$master_version_short" "$tokens_csv" "$fingerprint"
  } > "$file.mirror-tmp"
  mv "$file.mirror-tmp" "$file"
}

failed=0
for target in "${targets[@]}"; do
  name=$(basename "$target")

  if [ ! -f "$target" ]; then
    echo "ERROR $name: no such file: $target" >&2
    failed=1
    continue
  fi

  if [ "$do_stamp" -eq 1 ]; then
    write_stamp "$target"
    echo "stamped $name ($master_version_short, $token_count rules)"
    continue
  fi

  stamp=$(grep -m1 '<!-- mirror-check:' "$target")
  if [ -z "$stamp" ]; then
    echo "STALE $name: no mirror stamp — run with --stamp after reviewing" >&2
    failed=1
    continue
  fi

  stamp_version=$(printf '%s' "$stamp" | sed -nE 's/.*mirror-check: (v[0-9]+\.[0-9]+) .*/\1/p')
  stamp_rules=$(printf '%s' "$stamp" | sed -nE 's/.*mirror-check: v[0-9]+\.[0-9]+ ([^ ]+) sha256:.*/\1/p')
  stamp_hash=$(printf '%s' "$stamp" | sed -nE 's/.*sha256:([0-9a-f]+).*/\1/p')

  # Order matters: widening the note changes the rule set AND the hash, and the
  # rule-set message is the one that explains why.
  if [ "$stamp_rules" != "$tokens_csv" ]; then
    echo "STALE $name: mirrored rule set changed" >&2
    echo "    stamped: $stamp_rules" >&2
    echo "    master:  $tokens_csv" >&2
    failed=1
    continue
  fi

  if [ "$stamp_hash" != "$fingerprint" ]; then
    echo "STALE $name: rule text changed in the master since this was stamped" >&2
    echo "    re-read these against the mirror, then re-stamp:" >&2
    while read -r token; do
      [ -n "$token" ] || continue
      echo "      $token" >&2
    done <<< "$tokens"
    failed=1
    continue
  fi

  if [ "$stamp_version" != "$master_version_short" ]; then
    echo "STALE $name: master version is $master_version_short, stamp says $stamp_version" >&2
    failed=1
    continue
  fi

  echo "ok $name ($master_version_short, $token_count rules mirrored)"
done

exit $failed
