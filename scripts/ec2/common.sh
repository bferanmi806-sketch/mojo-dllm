# shellcheck shell=bash
# shellcheck disable=SC2034
# Shared settings and helpers for the EC2 parity run. Sourced by the other scripts, never run on its own.
#
# Every setting can be replaced from the environment:
#   EC2_REGION          us-east-2
#   EC2_TYPE            m7i.4xlarge   (16 vCPU, 64 GiB; peak RSS of one pass is 25.6 GiB, so 32 GiB classes are out)
#   EC2_DISK_GB         100           (model 17 GB + references 6.5 GB + outputs 4.3 GB + toolchains)
#   EC2_MAX_MINUTES     240           hard cap: the instance powers itself off, and terminates, after this long
#   EC2_GRACE_MINUTES   15            how long the instance keeps re-printing the result before it powers off
#   EC2_STATE_DIR       <here>/state  run records, the user-data that was sent, verified results
#   EC2_THREADS         8             threads of the reference and candidate passes (launch.sh --threads)
#   EC2_BUDGET_USD      (none)        refuse a launch whose worst case would take the ledger past this (--budget-usd)
#   EC2_WINDOW_HOURS    (none)        refuse a launch that would end after this many hours from the first one (--window-hours)
#   EC2_PRICE_PER_HOUR  (looked up)   on-demand price of the type; the Pricing API answers when it is not set
#   EC2_POLL_SECONDS    15            pause between polls (tests set 0)
#   EC2_START_POLLS     48            polls for the START marker after launch (48 x 15 s = 12 min)
#   EC2_TERM_POLLS      40            polls while waiting for the security group to be free (40 x 15 s)

EC2_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EC2_REGION="${EC2_REGION:-us-east-2}"
EC2_TYPE="${EC2_TYPE:-m7i.4xlarge}"
EC2_DISK_GB="${EC2_DISK_GB:-100}"
EC2_MAX_MINUTES="${EC2_MAX_MINUTES:-240}"
EC2_GRACE_MINUTES="${EC2_GRACE_MINUTES:-15}"
# awk and printf follow the locale: a comma decimal would split a ledger row, so every script reads and writes numbers in C.
export LC_ALL=C
EC2_STATE_DIR="${EC2_STATE_DIR:-$EC2_HERE/state}"
EC2_POLL_SECONDS="${EC2_POLL_SECONDS:-15}"
EC2_START_POLLS="${EC2_START_POLLS:-48}"
EC2_TERM_POLLS="${EC2_TERM_POLLS:-40}"
EC2_REPO_URL="${EC2_REPO_URL:-https://github.com/dllm-labs/mojo-dllm.git}"
# A polling count of 0 or text would make the launcher terminate a healthy instance at once, or spin on the API.
for _v in EC2_POLL_SECONDS EC2_START_POLLS EC2_TERM_POLLS; do
    [[ ${!_v} =~ ^[0-9]+$ ]] || { printf 'common.sh: %s must be a whole number, got [%s]\n' "$_v" "${!_v:0:20}" >&2; exit 2; }
done
[ "$EC2_START_POLLS" -ge 1 ] && [ "$EC2_TERM_POLLS" -ge 1 ] || { echo "common.sh: EC2_START_POLLS and EC2_TERM_POLLS must be at least 1" >&2; exit 2; }
# On-demand price of the default type in us-east-2 (instances.vantage.sh, read 2026-11-27). Used only to print a cap.
EC2_DEFAULT_TYPE=m7i.4xlarge
EC2_DEFAULT_PRICE=0.8064
EC2_PRICE_PER_HOUR="${EC2_PRICE_PER_HOUR:-}"
EC2_THREADS="${EC2_THREADS:-8}" # the DiffusionGemma bound was calibrated at 8 threads
EC2_BUDGET_USD="${EC2_BUDGET_USD:-}"
EC2_WINDOW_HOURS="${EC2_WINDOW_HOURS:-}"
EC2_LEDGER="${EC2_LEDGER:-$EC2_STATE_DIR/ledger.csv}"
EC2_PROJECT_KEY=Project
EC2_PROJECT_VALUE=mojo-dllm-cpu-parity
EC2_RUN_KEY=mojo-dllm-run
# Canonical's public AMI pointer for Ubuntu 24.04 (glibc 2.39; the toolchain is developed on Ubuntu).
EC2_AMI_PARAM=/aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id
EC2_LIVE_STATES=pending,running,stopping,stopped,shutting-down

export AWS_PAGER=""
mkdir -p "$EC2_STATE_DIR" 2>/dev/null || true

say() { printf '%s %s\n' "$(date '+%F %T')" "$*"; }
die() {
    say "!! $*" >&2
    exit 1
}
nap() { sleep "$EC2_POLL_SECONDS"; }

# ec2 <subcommand> ...: the aws CLI pinned to the region of this run.
ec2() { aws --region "$EC2_REGION" ec2 "$@"; }

# classify_dry_run "<combined stdout+stderr of a --dry-run call>"
# DryRunOperation = the call would have succeeded. UnauthorizedOperation = the identity may not do it.
# Anything else (a bad AMI id, expired credentials, a throttle, nothing at all) proves neither, so it is INCONCLUSIVE.
classify_dry_run() {
    case "$1" in
        *UnauthorizedOperation*) echo DENIED ;;
        *DryRunOperation*) echo ALLOWED ;;
        *) echo INCONCLUSIVE ;;
    esac
}

# Strict instance-id shape; the aws CLI prints "None" for an empty --query result.
clean_ids() {
    local x out=""
    for x in $1; do
        [ "$x" = None ] && continue
        out="$out $x"
    done
    printf '%s' "${out# }"
}

# live_ids <tag-key> <tag-value>: ids of instances with that tag in any state that still costs money.
# A failed call is an error, never an empty answer (a guard that cannot ask must not read as "nothing there").
live_ids() {
    local raw
    raw="$(ec2 describe-instances \
        --filters "Name=tag:$1,Values=$2" "Name=instance-state-name,Values=$EC2_LIVE_STATES" \
        --query 'Reservations[].Instances[].InstanceId' --output text 2>&1)" || {
        say "!! describe-instances failed: ${raw:0:300}" >&2
        return 1
    }
    clean_ids "$raw"
}

# tagged_volumes / tagged_groups <tag-key> <tag-value>
tagged_volumes() {
    local raw
    raw="$(ec2 describe-volumes --filters "Name=tag:$1,Values=$2" \
        --query 'Volumes[].VolumeId' --output text 2>&1)" || {
        say "!! describe-volumes failed: ${raw:0:300}" >&2
        return 1
    }
    clean_ids "$raw"
}
tagged_groups() {
    local raw
    raw="$(ec2 describe-security-groups --filters "Name=tag:$1,Values=$2" \
        --query 'SecurityGroups[].GroupId' --output text 2>&1)" || {
        say "!! describe-security-groups failed: ${raw:0:300}" >&2
        return 1
    }
    clean_ids "$raw"
}

# banner: which account and region every script is about to touch.
banner() {
    local acct
    acct="$(aws sts get-caller-identity --query Account --output text 2>&1)" ||
        die "no usable AWS credentials (sts get-caller-identity failed): ${acct:0:200}"
    [[ $acct =~ ^[0-9]{12}$ ]] || die "odd account id from sts: [${acct:0:60}]"
    CALLER_ACCOUNT="$acct"
    say "account $acct, region $EC2_REGION"
}

# check_account: refuse to act in an account other than the one the last launch recorded. Without it, credentials that
# expired and fell back to another profile see no instances and a sweep there prints "clean" about the wrong account.
check_account() {
    local want
    [ -s "$EC2_STATE_DIR/account" ] || return 0
    want="$(cat "$EC2_STATE_DIR/account")"
    [ "$want" = "$CALLER_ACCOUNT" ] ||
        die "these credentials are for account $CALLER_ACCOUNT, but the last launch was in $want. Nothing was done."
}

# effective_price: the price per hour used for caps and the ledger: EC2_PRICE_PER_HOUR, else the built-in price of the
# default type, else nothing.
effective_price() {
    if [ -n "$EC2_PRICE_PER_HOUR" ]; then
        printf '%s' "$EC2_PRICE_PER_HOUR"
    elif [ "$EC2_TYPE" = "$EC2_DEFAULT_TYPE" ]; then
        printf '%s' "$EC2_DEFAULT_PRICE"
    fi
}

price_note() { # $1 = hours; prints the cost cap, or says the price is unknown
    local p
    p="$(effective_price)"
    if [ -z "$p" ]; then
        echo "price of $EC2_TYPE unknown here; set EC2_PRICE_PER_HOUR to print a cap"
    else
        awk -v h="$1" -v p="$p" -v t="$EC2_TYPE" 'BEGIN { printf "%s at $%.4f/h for at most %.2f h = at most $%.2f (compute only)\n", t, p, h, h * p }'
    fi
}

# price_lookup <type>: the on-demand Linux price per hour in $EC2_REGION from the Pricing API (its endpoint is in
# us-east-1), trailing zeros trimmed. Prints nothing and returns 1 when it cannot say: no permission, no product, or
# two different prices. A capacity-block product comes back beside the plain one with a price of 0; only the plain
# RunInstances product with a price above 0 counts.
price_lookup() {
    local raw out
    raw="$(aws --region us-east-1 pricing get-products --service-code AmazonEC2 --max-results 20 \
        --filters "Type=TERM_MATCH,Field=instanceType,Value=$1" "Type=TERM_MATCH,Field=regionCode,Value=$EC2_REGION" \
        Type=TERM_MATCH,Field=operatingSystem,Value=Linux Type=TERM_MATCH,Field=tenancy,Value=Shared \
        Type=TERM_MATCH,Field=preInstalledSw,Value=NA Type=TERM_MATCH,Field=capacitystatus,Value=Used \
        --query PriceList --output json 2>&1)" || return 1
    out="$(python3 -I -c '
import json, sys
from decimal import Decimal
seen = set()
for item in json.loads(sys.stdin.read()):
    doc = json.loads(item) if isinstance(item, str) else item
    if doc.get("product", {}).get("attributes", {}).get("operation") != "RunInstances":
        continue
    for term in doc.get("terms", {}).get("OnDemand", {}).values():
        for dim in term.get("priceDimensions", {}).values():
            v = Decimal(dim["pricePerUnit"]["USD"])
            if v > 0:
                seen.add(v)
if len(seen) != 1:
    sys.exit(1)
s = format(seen.pop(), "f")
print(s.rstrip("0").rstrip(".") if "." in s else s)
' <<<"$raw" 2>/dev/null)" || return 1
    [[ $out =~ ^[0-9]+(\.[0-9]+)?$ ]] || return 1
    printf '%s' "$out"
}

# load_run_env <run>: the type and price a run was launched with, from the record launch.sh wrote, so a later script
# prices the run it is about and not the default type. An explicit EC2_PRICE_PER_HOUR still wins.
load_run_env() {
    local f="$EC2_STATE_DIR/$1.env" t p
    [ -f "$f" ] || return 0
    t="$(sed -n 's/^TYPE=//p' "$f" | tail -n 1)"
    p="$(sed -n 's/^PRICE_PER_HOUR=//p' "$f" | tail -n 1)"
    [[ $t =~ ^[a-z0-9]+\.[a-z0-9]+$ ]] && EC2_TYPE="$t"
    if [ -z "$EC2_PRICE_PER_HOUR" ] && [[ $p =~ ^[0-9]+(\.[0-9]+)?$ ]]; then EC2_PRICE_PER_HOUR="$p"; fi
    return 0
}

# type_info <type>: sets ITYPE_ARCH, ITYPE_VCPUS and ITYPE_GPU (the first GPU's name, "None" without one).
type_info() {
    local raw
    ITYPE_ARCH="" ITYPE_VCPUS="" ITYPE_GPU=""
    raw="$(ec2 describe-instance-types --instance-types "$1" \
        --query 'InstanceTypes[0].[ProcessorInfo.SupportedArchitectures[0],VCpuInfo.DefaultVCpus,GpuInfo.Gpus[0].Name]' --output text 2>&1)" || {
        say "note: could not read the properties of $1 (${raw:0:100}); the architecture, GPU and vCPU checks are skipped"
        return 1
    }
    IFS=$'\t' read -r ITYPE_ARCH ITYPE_VCPUS ITYPE_GPU <<<"$raw"
}

# quota_for_type <type>: prints "<quota code><TAB><label>" for the on-demand vCPU quota that governs the type, or returns
# 1 for a family this script does not know. Standard covers A, C, D, H, I, M, R, T and Z; G and VT share a quota; P has
# its own. Inf, HPC, DL, Trn, Mac, U and X have separate quotas and are not guessed.
quota_for_type() {
    case "${1%%.*}" in
        inf* | hpc* | dl* | trn* | mac*) return 1 ;;
        g* | vt*) printf 'L-DB2E81BA\tG and VT\n' ;;
        p*) printf 'L-417A185B\tP\n' ;;
        [acdhimrtz]*) printf 'L-1216C47A\tstandard\n' ;;
        *) return 1 ;;
    esac
}

# ---------------------------------------------------------------- ledger
# One row per launch in $EC2_LEDGER (state/ledger.csv): launch.sh opens it, kill.sh closes it with the real minutes.
# An open row counts at its worst case (price x cap), a closed row at price x minutes.
LEDGER_HEADER='run,type,price_per_hour,launch_epoch,cap_minutes,end_epoch,minutes,cost_usd'
ledger_open() { # run type price launch_epoch cap_minutes
    [ -s "$EC2_LEDGER" ] || printf '%s\n' "$LEDGER_HEADER" >"$EC2_LEDGER"
    printf '%s,%s,%s,%s,%s,,,\n' "$1" "$2" "$3" "$4" "$5" >>"$EC2_LEDGER"
}
ledger_close() { # run: idempotent, a closed row is left alone
    [ -s "$EC2_LEDGER" ] || return 0
    local tmp="$EC2_LEDGER.tmp.$$"
    awk -F, -v OFS=, -v run="$1" -v now="$(date +%s)" '
        NR == 1 { print; next }
        $1 == run && $6 == "" && $4 ~ /^[0-9]+$/ {
            m = (now - $4) / 60
            if (m < 1) m = 1 # EC2 bills at least a minute
            $6 = now
            $7 = sprintf("%.1f", m)
            $8 = ($3 ~ /^[0-9.]+$/) ? sprintf("%.2f", $3 * m / 60) : ""
        }
        { print }' "$EC2_LEDGER" >"$tmp" && mv "$tmp" "$EC2_LEDGER"
}
ledger_open_runs() { # the run ids that have an open row
    [ -s "$EC2_LEDGER" ] || return 0
    awk -F, 'NR > 1 && $6 == "" { print $1 }' "$EC2_LEDGER"
}
ledger_totals() { # spent=<usd> open_worst=<usd> unknown=<rows with no price>
    if [ ! -s "$EC2_LEDGER" ]; then echo "spent=0.00 open_worst=0.00 unknown=0"; return 0; fi
    awk -F, '
        NR == 1 { next }
        $6 != "" { if ($8 ~ /^[0-9.]+$/) spent += $8; else unknown++; next }
        { if ($3 ~ /^[0-9.]+$/ && $5 ~ /^[0-9]+$/) open += $3 * $5 / 60; else unknown++ }
        END { printf "spent=%.2f open_worst=%.2f unknown=%d\n", spent, open, unknown }' "$EC2_LEDGER"
}
ledger_first_launch() { # epoch of the earliest launch, or nothing
    [ -s "$EC2_LEDGER" ] || return 0
    awk -F, 'NR > 1 && $4 ~ /^[0-9]+$/ && (min == "" || $4 < min) { min = $4 } END { if (min != "") print min }' "$EC2_LEDGER"
}

# budget_check <price per hour> <cap minutes>: dies when this run, with what the ledger already holds, would pass
# EC2_BUDGET_USD, or would end after the EC2_WINDOW_HOURS window that began at the first launch. A budget it cannot
# check (no price, a past run with no price) refuses: the guard never passes because it could not ask.
budget_check() {
    local price="$1" cap="$2" t spent open unk worst first end
    if [ -n "$EC2_BUDGET_USD" ]; then
        [[ $EC2_BUDGET_USD =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "--budget-usd must be a number, got [${EC2_BUDGET_USD:0:20}]"
        [[ $price =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "cannot check the budget without a price for $EC2_TYPE; set EC2_PRICE_PER_HOUR"
        t="$(ledger_totals)"
        IFS=' =' read -r _ spent _ open _ unk <<<"$t"
        [ "$unk" = 0 ] || die "the ledger holds $unk run(s) with no price, so the budget cannot be checked"
        worst="$(awk -v p="$price" -v m="$cap" 'BEGIN { printf "%.2f", p * m / 60 }')"
        awk -v s="$spent" -v o="$open" -v w="$worst" -v b="$EC2_BUDGET_USD" 'BEGIN { exit (s + o + w <= b) ? 0 : 1 }' ||
            die "budget \$$EC2_BUDGET_USD: spent \$$spent, open runs \$$open at worst, this run \$$worst at worst. Nothing was launched."
        say "budget \$$EC2_BUDGET_USD: spent \$$spent, open \$$open, this run at most \$$worst"
    fi
    if [ -n "$EC2_WINDOW_HOURS" ]; then
        [[ $EC2_WINDOW_HOURS =~ ^[0-9]+$ ]] && [ "$EC2_WINDOW_HOURS" -ge 1 ] ||
            die "--window-hours must be a whole number of hours, got [${EC2_WINDOW_HOURS:0:20}]"
        first="$(ledger_first_launch)"
        if [[ $first =~ ^[0-9]+$ ]]; then
            end=$(($(date +%s) + cap * 60))
            [ "$end" -le $((first + 10#$EC2_WINDOW_HOURS * 3600)) ] ||
                die "this run would end after the $EC2_WINDOW_HOURS hour window that began at $(date -d "@$first" '+%F %T'). Nothing was launched."
        fi
    fi
}

# ---------------------------------------------------------------- credentials
# creds_from_json: stdin is an sts JSON document; prints the three values, one per line, never the document.
creds_from_json() {
    python3 -I -c 'import json,sys; c=json.load(sys.stdin)["Credentials"]; print(c["AccessKeyId"]); print(c["SecretAccessKey"]); print(c["SessionToken"])'
}

# use_creds <sts json>: exports the credentials into THIS shell. Call it inside a subshell to scope it.
use_creds() {
    local parsed ak sk st
    parsed="$(creds_from_json <<<"$1")" || return 1
    { read -r ak; read -r sk; read -r st; } <<<"$parsed"
    [ -n "$ak" ] && [ -n "$sk" ] && [ -n "$st" ] || return 1
    export AWS_ACCESS_KEY_ID="$ak" AWS_SECRET_ACCESS_KEY="$sk" AWS_SESSION_TOKEN="$st"
}

# list_profiles: sets PROFILES (array) from the aws CLI.
list_profiles() {
    local raw
    raw="$(aws configure list-profiles 2>&1)" || {
        echo "aws configure list-profiles failed: ${raw:0:200}" >&2
        return 1
    }
    mapfile -t PROFILES <<<"$raw"
}

# find_base_profile: sets BASE to the profile that holds access keys (EC2_BASE_PROFILE wins; one candidate is used;
# several are asked for). A role profile is never a candidate.
find_base_profile() {
    local p key
    BASE="${EC2_BASE_PROFILE:-}"
    if [ -z "$BASE" ]; then
        list_profiles || return 1
        CANDS=()
        for p in "${PROFILES[@]}"; do
            [ -n "$p" ] || continue
            key="$(aws configure get aws_access_key_id --profile "$p" 2>/dev/null)" || continue
            [ -n "$key" ] || continue
            aws configure get role_arn --profile "$p" >/dev/null 2>&1 && continue
            CANDS+=("$p")
        done
        case "${#CANDS[@]}" in
            0) echo "no profile with access keys found; run again with EC2_BASE_PROFILE=<name>" >&2; return 1 ;;
            1) BASE="${CANDS[0]}" ;;
            *)
                echo "several profiles hold access keys: ${CANDS[*]}" >&2
                read -r -p "profile to use: " BASE
                ;;
        esac
    fi
    [[ $BASE =~ ^[A-Za-z0-9._@-]+$ ]] || { echo "odd profile name [$BASE]" >&2; return 1; }
}

# mfa_serial_for <profile>: sets SERIAL (EC2_MFA_SERIAL wins, else the profile's own device).
mfa_serial_for() {
    SERIAL="${EC2_MFA_SERIAL:-}"
    if [ -z "$SERIAL" ]; then
        # The caller names itself: a policy for self-service MFA lists only user/<name>, so the call needs --user-name.
        local who uname
        who="$(aws sts get-caller-identity --profile "$1" --query Arn --output text 2>&1)" || {
            echo "cannot identify $1 (${who:0:200})" >&2
            return 1
        }
        uname="${who##*/}"
        [[ $who == *:user/* && $uname =~ ^[A-Za-z0-9+=,.@_-]+$ ]] || {
            echo "profile $1 is not an IAM user ($who); set EC2_MFA_SERIAL=<arn>" >&2
            return 1
        }
        SERIAL="$(aws iam list-mfa-devices --profile "$1" --user-name "$uname" --query 'MFADevices[0].SerialNumber' --output text 2>&1)" || {
            echo "cannot read the MFA device of $uname (${SERIAL:0:200}); set EC2_MFA_SERIAL=<arn>" >&2
            return 1
        }
    fi
    [[ $SERIAL =~ ^arn:aws:iam::[0-9]+:mfa/.+ ]] || { echo "no MFA device found for $1 (got [${SERIAL:0:100}]); set EC2_MFA_SERIAL=<arn>" >&2; return 1; }
}

# load_session: with no credentials in the environment, use the session session.sh stored, if it has not expired.
# It runs for every script that sources this file, so launch, results and kill all see the same session.
load_session() {
    local f="$EC2_STATE_DIR/session.env" exp
    [ -z "${EC2_NO_SESSION:-}" ] || return 0 # scripts that probe other profiles leave the stored session alone
    [ -z "${AWS_ACCESS_KEY_ID:-}" ] || return 0
    [ -f "$f" ] || return 0
    exp="$(sed -n 's/^# expires_epoch=//p' "$f")"
    if [[ $exp =~ ^[0-9]+$ ]] && [ "$(date +%s)" -lt "$exp" ]; then
        # shellcheck source=/dev/null
        . "$f"
        EC2_SESSION_EXPIRES="$exp"
        say "using the session stored in state/session.env (expires $(date -d "@$exp" '+%F %T'))" >&2
    else
        say "the session stored in state/session.env has expired; ignoring it (run session.sh again)" >&2
    fi
}
load_session
