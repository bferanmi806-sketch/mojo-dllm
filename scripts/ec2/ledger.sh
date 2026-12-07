#!/usr/bin/env bash
# ledger.sh: what the runs of this toolkit have cost so far, from state/ledger.csv (launch.sh opens a row, kill.sh closes it).
#
#   ledger.sh        one line per run, then the totals
#
# A closed run is priced at its real minutes, an open run at its worst case (price x cap). Compute only: the root volume
# and traffic are extra and small. A run that powered itself off is closed when kill.sh next runs, so a closed cost can
# only be too high. No AWS call: this reads a local file.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 2
# shellcheck source=common.sh
. "$HERE/common.sh"

[ $# -eq 0 ] || { echo "ledger.sh takes no arguments" >&2; exit 2; }
if [ ! -s "$EC2_LEDGER" ]; then
    echo "ledger: no runs recorded yet ($EC2_LEDGER)"
    exit 0
fi

while IFS=, read -r run type price launch cap end minutes cost; do
    [ "$run" = run ] && continue
    when="$(date -d "@$launch" '+%F %T' 2>/dev/null)" || when="$launch"
    if [ -n "$end" ]; then
        printf '%s %s $%s/h launched %s, %s min, $%s\n' "$run" "$type" "${price:-?}" "$when" "$minutes" "${cost:-?}"
    else
        worst="$(awk -v p="$price" -v m="$cap" 'BEGIN { if (p ~ /^[0-9.]+$/ && m ~ /^[0-9]+$/) printf "%.2f", p * m / 60; else printf "?" }')"
        printf '%s %s $%s/h launched %s, cap %s min, open, worst case $%s\n' "$run" "$type" "${price:-?}" "$when" "$cap" "$worst"
    fi
done <"$EC2_LEDGER"

totals="$(ledger_totals)"
IFS=' =' read -r _ spent _ open _ unknown <<<"$totals"
committed="$(awk -v s="$spent" -v o="$open" 'BEGIN { printf "%.2f", s + o }')"
printf 'spent $%s, open worst case $%s, committed $%s' "$spent" "$open" "$committed"
if [ "$unknown" != 0 ]; then printf ' (%s run(s) with no price are not counted)' "$unknown"; fi
printf '\n'
