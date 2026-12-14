#!/usr/bin/env bash
# Run each offline benchmark-tool unittest module separately and pin the total.
#
#   scripts/run-py-tests.sh                         run and verify tests/py/test-count.txt
#   UPDATE_TEST_COUNT=1 scripts/run-py-tests.sh     rewrite the count after adding/removing tests
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

if ! command -v python3 >/dev/null 2>&1; then
    echo "missing tool: python3" >&2
    exit 1
fi
if ! python3 -c 'import numpy' >/dev/null 2>&1; then
    echo "missing tool: numpy (install the pinned fixtures group with uv)" >&2
    exit 1
fi

files=(tests/py/test_*.py)
if [ "${#files[@]}" -eq 0 ] || [ ! -e "${files[0]}" ]; then
    echo "FAIL: no Python benchmark test files found under tests/py/" >&2
    exit 1
fi

total=0
failures=()
for file in "${files[@]}"; do
    name="$(basename "$file")"
    if out="$(python3 -m unittest discover -s tests/py -p "$name" -v 2>&1)"; then
        rc=0
    else
        rc=$?
    fi
    printf '%s\n' "$out"
    summary="$(grep -E '^Ran [0-9]+ tests? in ' <<<"$out" | tail -1)"
    count="$(sed -E 's/^Ran ([0-9]+) tests? in .*/\1/' <<<"$summary")"
    success="$(grep -E '^OK( \(skipped=[0-9]+\))?$' <<<"$out" | tail -1)"
    if [ "$rc" -ne 0 ] || [ -z "$summary" ] || [ -z "$success" ] || grep -q 'skipped' <<<"$out" || [ "${count:-0}" -eq 0 ]; then
        failures+=("$name (rc=$rc, tests=${count:-?})")
        continue
    fi
    printf '  %-30s %3d tests passed\n' "$name" "$count"
    total=$((total + count))
done

if [ "${#failures[@]}" -gt 0 ]; then
    printf 'FAIL: %s\n' "${failures[*]}" >&2
    exit 1
fi

pin_file=tests/py/test-count.txt
if [ "${UPDATE_TEST_COUNT:-0}" = "1" ]; then
    echo "$total" >"$pin_file"
    echo "pinned Python benchmark test count: $total ($pin_file)"
    exit 0
fi

pinned="$(cat "$pin_file" 2>/dev/null || echo missing)"
if ! [[ "$pinned" =~ ^[0-9]+$ ]]; then
    echo "FAIL: $pin_file does not contain a test count (found '$pinned')." >&2
    exit 1
fi
if [ "$pinned" != "$total" ]; then
    echo "FAIL: $total Python benchmark tests passed but $pin_file pins $pinned." >&2
    echo "      If you added or removed tests on purpose: UPDATE_TEST_COUNT=1 $0" >&2
    exit 1
fi
echo "OK: $total Python benchmark tests passed (pinned $pinned)"
