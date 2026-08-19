#!/bin/bash
# Verifies each binding is a current projection of the master, per the
# "Projection check" section of coding-rules-master.txt. A binding failing
# either leg is stale and must not be injected.
#
# Usage: projection-check.sh [rules-dir]
# Exit: 0 all bindings current; 1 at least one stale.
set -uo pipefail

refs="${1:-$(dirname "$0")}"
master="$refs/coding-rules-master.txt"

if [ ! -f "$master" ]; then
  echo "ERROR: master not found at $master" >&2
  exit 1
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

grep -oE 'CR-[0-9]+\.[0-9]+' "$master" | sort -u > "$work/master-tokens"
head -1 "$master" | grep -oE 'coding-rules-master v[0-9]+\.[0-9]+' > "$work/master-version"

failed=0
for binding in "$refs"/binding-*.txt; do
  name=$(basename "$binding")

  # leg 1: every master token appears in the binding (bound or not_applicable)
  grep -oE 'CR-[0-9]+\.[0-9]+' "$binding" | sort -u > "$work/binding-tokens"
  if ! diff -q "$work/master-tokens" "$work/binding-tokens" >/dev/null; then
    echo "STALE $name: token set differs from master" >&2
    diff "$work/master-tokens" "$work/binding-tokens" | sed 's/^/    /' >&2
    failed=1
    continue
  fi

  # leg 2: version lockstep. Token equality does not prove currency — a
  # text-only master bump leaves token sets identical while an untouched
  # binding projects stale obligation text.
  grep -m1 'parent: coding-rules-master' "$binding" \
    | grep -oE 'coding-rules-master v[0-9]+\.[0-9]+' > "$work/binding-version"
  if ! diff -q "$work/master-version" "$work/binding-version" >/dev/null; then
    echo "STALE $name: parent version $(cat "$work/binding-version") != $(cat "$work/master-version")" >&2
    failed=1
    continue
  fi

  echo "ok $name ($(wc -l < "$work/binding-tokens") tokens, $(cat "$work/binding-version"))"
done

# leg 3: the router declares the same parent as the bindings. It is thin and
# rarely edited, which is exactly how a stale header survives a master bump
# while every binding is correctly in lockstep.
router="$refs/SKILL.md"
master_short=$(grep -oE 'v[0-9]+\.[0-9]+' "$work/master-version")

if [ ! -f "$router" ]; then
  echo "no SKILL.md beside the rules — router check skipped"
else
  router_version=$(grep -m1 -oE 'router \(master v[0-9]+\.[0-9]+\)' "$router" \
    | grep -oE 'v[0-9]+\.[0-9]+')
  if [ -z "$router_version" ]; then
    echo "STALE SKILL.md: declares no master version in its title" >&2
    failed=1
  elif [ "$router_version" != "$master_short" ]; then
    echo "STALE SKILL.md: declares master $router_version, master is $master_short" >&2
    failed=1
  else
    echo "ok SKILL.md (router at master $master_short)"
  fi
fi

exit $failed
