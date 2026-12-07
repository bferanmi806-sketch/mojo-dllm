#!/usr/bin/env bash
# harvest.sh: the end of a run in one command. It waits for the run's final result block, verifies it, restores the evidence
# file, then terminates the run and proves nothing is left. The instance goes the moment the result is in, whatever the result
# says, so the account is billed for no longer than the run took.
#
#   harvest.sh [--run <id>] [--wait <seconds>]
#
# --wait defaults to the time left until the run's cap plus 5 minutes (state/<run>.env). Polls every HARVEST_POLL_SECONDS (120).
# The run is terminated when the final block is in, or when its cap has passed. A run that is still going (an explicit short
# --wait) is left alone and the exit status says so. Ctrl-C stops the waiting and terminates NOTHING: it names the kill command,
# and the instance's own timers still end the run at the cap.
# Writes state/<run>.result.txt (the verified block) and state/<run>.evidence/ (the evidence file, when the run shipped one).
# Exit: 0 complete result and a clean sweep, 1 anything else (read the lines above; a final run is terminated and swept anyway).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 2
# shellcheck source=common.sh
. "$HERE/common.sh"

RUN=""
WAIT=""
while [ $# -gt 0 ]; do
    case "$1" in
        --run) RUN="${2:-}"; shift ;;
        --wait) WAIT="${2:-}"; shift ;;
        -h | --help) sed -n '2,15p' "$0"; exit 0 ;;
        *) echo "harvest.sh: unknown argument $1" >&2; exit 2 ;;
    esac
    shift
done
if [ -z "$RUN" ]; then
    [ -s "$EC2_STATE_DIR/latest" ] || { echo "harvest.sh: no --run and no recorded launch" >&2; exit 2; }
    RUN="$(cat "$EC2_STATE_DIR/latest")"
fi
[[ $RUN =~ ^[A-Za-z0-9._-]+$ ]] || { echo "harvest.sh: odd run id [$RUN]" >&2; exit 2; }
ENVF="$EC2_STATE_DIR/$RUN.env"
load_run_env "$RUN"
DEADLINE=""
LAUNCHED=""
if [ -f "$ENVF" ]; then
    DEADLINE="$(sed -n 's/^DEADLINE_EPOCH=//p' "$ENVF")"
    LAUNCHED="$(sed -n 's/^LAUNCH_EPOCH=//p' "$ENVF")"
fi
if [ -z "$WAIT" ]; then
    if [[ $DEADLINE =~ ^[0-9]+$ ]]; then
        WAIT=$((DEADLINE - $(date +%s) + 300))
        [ "$WAIT" -ge 60 ] || WAIT=60
    else
        WAIT=5400
    fi
fi
[[ $WAIT =~ ^[0-9]+$ ]] || { echo "harvest.sh: --wait takes seconds" >&2; exit 2; }

trap 'echo "harvest interrupted: NOTHING was terminated. Run: bash $HERE/kill.sh --run $RUN" >&2; exit 130' INT TERM
say "harvest of run $RUN: waiting up to ${WAIT}s for the final result block"
RESULT_POLL_SECONDS="${HARVEST_POLL_SECONDS:-120}" bash "$HERE/results.sh" --run "$RUN" --wait "$WAIT"
RRC=$?
trap - INT TERM

STATUS_LINE=""
[ ! -s "$EC2_STATE_DIR/$RUN.result.txt" ] || STATUS_LINE="$(sed -n 1p "$EC2_STATE_DIR/$RUN.result.txt")"
ERC=3
if [ "$RRC" = 0 ] || [ "$RRC" = 4 ]; then
    python3 -I "$HERE/extract-evidence.py" "$EC2_STATE_DIR/$RUN.result.txt" "$EC2_STATE_DIR/$RUN.evidence"
    ERC=$?
fi

# Terminate when the run is over: a final block, or the cap passed. Never a run that is still going.
OVER=0
if [ "$RRC" = 0 ] || { [ "$RRC" = 4 ] && [[ $STATUS_LINE != "STATUS: running"* ]]; }; then OVER=1; fi
if [[ $DEADLINE =~ ^[0-9]+$ ]] && [ "$(date +%s)" -gt "$DEADLINE" ]; then OVER=1; fi
if [ "$OVER" = 0 ]; then
    say "!! run $RUN is still going and its cap has not passed: NOT terminated. Run harvest.sh again, or kill.sh --run $RUN to stop it" >&2
    exit 1
fi
bash "$HERE/kill.sh" --run "$RUN"
KRC=$?

if [[ $LAUNCHED =~ ^[0-9]+$ ]]; then
    MIN=$((($(date +%s) - LAUNCHED + 59) / 60))
    say "ran about $MIN min since launch; $(price_note "$(awk -v m="$MIN" 'BEGIN { printf "%.3f", m / 60 }')")"
fi
say "result exit $RRC (0 complete, 4 partial or running), evidence exit $ERC (0 restored, 3 none shipped), sweep exit $KRC (0 clean)"
if [ "$RRC" = 0 ] && [ "$KRC" = 0 ]; then exit 0; fi
exit 1
