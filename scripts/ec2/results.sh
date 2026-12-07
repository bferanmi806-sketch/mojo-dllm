#!/usr/bin/env bash
# results.sh: read a run's result block off the instance's console, verify it, print it.
#
#   results.sh [--run <id>] [--wait <seconds>] [--console-file <file>]
#
# --run defaults to the last launch. --wait polls every RESULT_POLL_SECONDS (300: few API calls) until a final block (STATUS
# complete or partial) verifies, the time is up, or the instance is gone. A STATUS running block is progress, not an end. --console-file parses saved console text instead of asking AWS.
# A block counts only when its line count and sha256 match (parse-console.py); a copy damaged on the serial line is
# skipped. The verified text is kept in state/<run>.result.txt.
# Exit: 0 verified and complete, 4 verified but partial or still running, 3 nothing verified yet, 1 AWS could not be asked, 2 usage.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 2
# shellcheck source=common.sh
. "$HERE/common.sh"

RUN=""
WAIT=0
CFILE=""
POLL="${RESULT_POLL_SECONDS:-300}"
while [ $# -gt 0 ]; do
    case "$1" in
        --run) RUN="${2:-}"; shift ;;
        --wait) WAIT="${2:-}"; shift ;;
        --console-file) CFILE="${2:-}"; shift ;;
        -h | --help) sed -n '2,12p' "$0"; exit 0 ;;
        *) echo "results.sh: unknown argument $1" >&2; exit 2 ;;
    esac
    shift
done
[[ $WAIT =~ ^[0-9]+$ ]] || { echo "results.sh: --wait takes seconds" >&2; exit 2; }
[[ $POLL =~ ^[1-9][0-9]*$ ]] || { echo "results.sh: RESULT_POLL_SECONDS must be a positive whole number, got [${POLL:0:20}]" >&2; exit 2; }
if [ -z "$RUN" ]; then
    [ -s "$EC2_STATE_DIR/latest" ] || { echo "results.sh: no --run and no recorded launch" >&2; exit 2; }
    RUN="$(cat "$EC2_STATE_DIR/latest")"
fi
[[ $RUN =~ ^[A-Za-z0-9._-]+$ ]] || { echo "results.sh: odd run id [$RUN]" >&2; exit 2; }

IID=""
if [ -z "$CFILE" ]; then
    banner
    check_account
    if [ -f "$EC2_STATE_DIR/$RUN.env" ]; then
        IID="$(sed -n 's/^INSTANCE_ID=//p' "$EC2_STATE_DIR/$RUN.env")"
    fi
    if [ -z "$IID" ]; then
        RAW="$(ec2 describe-instances --filters "Name=tag:$EC2_RUN_KEY,Values=$RUN" \
            --query 'Reservations[].Instances[].InstanceId' --output text 2>&1)" || { say "!! describe-instances failed: ${RAW:0:300}" >&2; exit 1; }
        IID="$(clean_ids "$RAW")"
    fi
    [[ $IID =~ ^i-[0-9a-f]+$ ]] || { say "!! no instance found for run $RUN (got [${IID:0:80}])" >&2; exit 1; }
    DL=""
    [ ! -f "$EC2_STATE_DIR/$RUN.env" ] || DL="$(sed -n 's/^DEADLINE_EPOCH=//p' "$EC2_STATE_DIR/$RUN.env")"
    if [[ $DL =~ ^[0-9]+$ ]] && [ "$(date +%s)" -gt "$DL" ]; then
        say "note: the time cap of run $RUN passed at $(date -d "@$DL" '+%F %T'). If the instance has ended, AWS keeps its console for a short while only: read the result now." >&2
    fi
fi

CONSOLE=""
fetch() { # [plain]: sets CONSOLE; returns 1 when AWS cannot be asked. --latest is documented for a running instance only, so
    # a failing --latest read is retried without it (the buffered output AWS keeps after a state change), and `fetch plain` asks for that first.
    if [ -n "$CFILE" ]; then
        CONSOLE="$(cat "$CFILE")" || return 1
        return 0
    fi
    if [ "${1:-}" != plain ]; then
        CONSOLE="$(ec2 get-console-output --instance-id "$IID" --latest --query Output --output text 2>&1)" && return 0
    fi
    CONSOLE="$(ec2 get-console-output --instance-id "$IID" --query Output --output text 2>&1)" || {
        say "!! get-console-output failed: ${CONSOLE:0:300}" >&2
        return 1
    }
}

BODY=""
verify() { # sets BODY; 0 verified, 3 not (yet)
    local out rc
    out="$(python3 -I "$HERE/parse-console.py" "$RUN" <<<"$CONSOLE")"
    rc=$?
    if [ "$rc" -eq 0 ]; then
        BODY="$out"
        return 0
    fi
    [ "$rc" -eq 3 ] || { say "!! parse-console.py failed with rc=$rc" >&2; exit 1; }
    return 3
}

END_AT=$((SECONDS + WAIT))
GOT=0
AWS_OK=1
while :; do
    if fetch; then
        AWS_OK=1
        verify && GOT=1
    else
        AWS_OK=0
    fi
    if [ "$GOT" = 1 ] && [[ $BODY != "STATUS: running"* ]]; then break; fi
    [ "$SECONDS" -ge "$END_AT" ] && break
    if [ -z "$CFILE" ]; then
        ST="$(ec2 describe-instances --instance-ids "$IID" --query 'Reservations[0].Instances[0].State.Name' --output text 2>&1)" || ST=unknown
        case "$ST" in terminated | shutting-down)
            say "instance is $ST; one last read (the buffered output first, then the latest)"
            fetch plain && verify && GOT=1
            [ "$GOT" = 1 ] || { fetch && verify && GOT=1; }
            break
            ;;
        esac
    fi
    say "no complete block yet (verified a partial one: $([ "$GOT" = 1 ] && echo yes || echo no)); next read in ${POLL}s"
    sleep "$POLL"
done

if [ "$GOT" = 1 ]; then
    printf '%s\n' "$BODY" >"$EC2_STATE_DIR/$RUN.result.txt"
    printf '%s\n' "$BODY"
    if [[ $BODY == "STATUS: complete"* ]]; then exit 0; fi
    if [[ $BODY == "STATUS: running"* ]]; then
        say "verified, but the run was still in progress at its last block" >&2
    else
        say "verified, but the run reported a partial result" >&2
    fi
    exit 4
fi
[ "$AWS_OK" = 1 ] || exit 1
say "no verified result block for run $RUN yet" >&2
exit 3
