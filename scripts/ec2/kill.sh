#!/usr/bin/env bash
# kill.sh: terminate the instance(s) of the parity run, delete what they leave, and prove nothing is left.
#
#   kill.sh --run <id>               instances tagged mojo-dllm-run=<id>
#   kill.sh --all                    every instance tagged Project=mojo-dllm-cpu-parity
#   kill.sh --sweep-only --run|--all  terminate nothing, only list what exists (run it once while an instance is
#                                     up: it must print the instance, or the sweep cannot see what it claims to)
#
# Exit: 0 the sweep found nothing, 1 residue (or AWS could not be asked), 2 usage.
# The sweep prints one line, `SWEEP: instances=[...] volumes=[...] groups=[...]`, and the account and region it ran in.
# Empty brackets from the wrong account or region look the same as a clean sweep, so read the banner.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 2
# shellcheck source=common.sh
. "$HERE/common.sh"

RUN=""
ALL=0
SWEEP_ONLY=0
while [ $# -gt 0 ]; do
    case "$1" in
        --run) RUN="${2:-}"; shift ;;
        --all) ALL=1 ;;
        --sweep-only) SWEEP_ONLY=1 ;;
        -h | --help) sed -n '2,12p' "$0"; exit 0 ;;
        *) echo "kill.sh: unknown argument $1" >&2; exit 2 ;;
    esac
    shift
done
if { [ -z "$RUN" ] && [ "$ALL" = 0 ]; } || { [ -n "$RUN" ] && [ "$ALL" = 1 ]; }; then
    echo "kill.sh: give exactly one of --run <id> or --all" >&2
    exit 2
fi
if [ -n "$RUN" ]; then
    [[ $RUN =~ ^[A-Za-z0-9._-]+$ ]] || { echo "kill.sh: odd run id [$RUN]" >&2; exit 2; }
    KEY="$EC2_RUN_KEY"
    VAL="$RUN"
else
    KEY="$EC2_PROJECT_KEY"
    VAL="$EC2_PROJECT_VALUE"
fi

banner
check_account
say "target: tag $KEY=$VAL$([ "$SWEEP_ONLY" = 1 ] && echo ' (sweep only, nothing will be terminated)')"

IDS="$(live_ids "$KEY" "$VAL")" || { say "!! cannot list instances; nothing can be proven" >&2; exit 1; }

if [ "$SWEEP_ONLY" = 0 ]; then
    if [ -z "$IDS" ]; then
        say "no live instance to terminate"
    else
        read -ra ID_ARR <<<"$IDS"
        say "terminating ${ID_ARR[*]}"
        T_OUT="$(ec2 terminate-instances --instance-ids "${ID_ARR[@]}" 2>&1)" || say "!! terminate-instances failed: ${T_OUT:0:300}" >&2
        W_OUT="$(ec2 wait instance-terminated --instance-ids "${ID_ARR[@]}" 2>&1)" || say "!! wait for termination failed: ${W_OUT:0:300}" >&2
    fi

    # Leftovers of a run that is gone: the root volume (DeleteOnTermination should have removed it) and the group.
    # The one wait above gives up after 10 minutes or on any error: ask again for as long as the polls last, then clean up.
    for ((i = 1; i <= EC2_TERM_POLLS; i++)); do
        LIVE_NOW="$(live_ids "$KEY" "$VAL")" || { say "!! cannot list instances after the terminate" >&2; exit 1; }
        [ -z "$LIVE_NOW" ] && break
        nap
    done
    if [ -z "$LIVE_NOW" ]; then
        # The instance is gone: stop the meter in the ledger. A run that powered itself off earlier is closed at this
        # moment, so its recorded cost can only be too high, never too low.
        # Only in the region the run was launched in: a sweep of another region sees no instance and proves nothing.
        for r in ${RUN:-$(ledger_open_runs)}; do
            reg="$(sed -n 's/^REGION=//p' "$EC2_STATE_DIR/$r.env" 2>/dev/null | tail -n 1)"
            if [ -n "$reg" ] && [ "$reg" != "$EC2_REGION" ]; then
                say "!! ledger row $r stays open: the run was launched in $reg and this sweep looked in $EC2_REGION" >&2
            else
                ledger_close "$r"
            fi
        done
        for ((i = 1; i <= EC2_TERM_POLLS; i++)); do
            VOLS="$(tagged_volumes "$KEY" "$VAL")" || break
            [ -z "$VOLS" ] && break
            for v in $VOLS; do
                D_OUT="$(ec2 delete-volume --volume-id "$v" 2>&1)" || say "   volume $v not deletable yet: ${D_OUT:0:160}"
            done
            nap
        done
        for ((i = 1; i <= EC2_TERM_POLLS; i++)); do
            GRPS="$(tagged_groups "$KEY" "$VAL")" || break
            [ -z "$GRPS" ] && break
            for g in $GRPS; do
                G_OUT="$(ec2 delete-security-group --group-id "$g" 2>&1)" && say "deleted security group $g" ||
                    say "   group $g not deletable yet (the network interface may still be detaching): ${G_OUT:0:160}"
            done
            nap
        done
    else
        say "!! instances still live after terminate: $LIVE_NOW; leaving their volumes and groups alone" >&2
    fi
fi

# The sweep: ask again, from the other end, after everything above.
FINAL_I="$(live_ids "$KEY" "$VAL")" || { say "!! sweep cannot list instances" >&2; exit 1; }
FINAL_V="$(tagged_volumes "$KEY" "$VAL")" || { say "!! sweep cannot list volumes" >&2; exit 1; }
FINAL_G="$(tagged_groups "$KEY" "$VAL")" || { say "!! sweep cannot list security groups" >&2; exit 1; }
echo "SWEEP: instances=[$FINAL_I] volumes=[$FINAL_V] groups=[$FINAL_G]"
if [ -z "$FINAL_I$FINAL_V$FINAL_G" ]; then
    say "clean: nothing tagged $KEY=$VAL is left in $EC2_REGION"
    exit 0
fi
say "!! RESIDUE: still there: instances=[$FINAL_I] volumes=[$FINAL_V] groups=[$FINAL_G]. They bill until they are gone." >&2
exit 1
