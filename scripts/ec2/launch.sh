#!/usr/bin/env bash
# launch.sh: start ONE EC2 instance that builds mojo-dllm and the llama.cpp reference, runs the DiffusionGemma
# CPU parity passes and shuts itself down. Dry run unless --go.
#
#   launch.sh                    every check plus `run-instances --dry-run`; launches nothing
#   launch.sh --go               launch for real; returns when the instance has printed its START marker
#   launch.sh --print-user-data  print the user-data and exit (no AWS call)
#
# Options: --sha <40 hex>  commit of mojo-dllm to run (default: main on GitHub)
#          --type T        instance type (default $EC2_TYPE)      --max-minutes N  hard cap (default $EC2_MAX_MINUTES)
#          --subnet S      subnet (default: a subnet of the default VPC)
#          --sg G          use this existing security group (default: a new one with no inbound rule, deleted by kill.sh).
#                          With --go it also skips the pre-launch dry runs: a refusal then leaves nothing behind.
#          --ami A         use this AMI (default: Canonical's Ubuntu 24.04 pointer, which costs three lookups)
#          --name N        the Name tag (default: $EC2_NAME, else the project tag value); match the account's convention
#          --account A     REQUIRED with --go (or $EC2_ACCOUNT): the 12-digit account you mean to launch in. The launch is
#                          refused when the credentials belong to another account. It is recorded in state/account, and
#                          kill.sh and results.sh refuse to run under credentials for a different account.
#          --tag K=V       an extra tag on the instance, its volume and its group (repeatable, at most 5, no repeated key); K and
#                          V take letters, digits and . _ - only, and K may not be Name, Project or mojo-dllm-run
#          --threads N     threads of the reference and candidate passes (default $EC2_THREADS, 8: the calibrated count)
#          --budget-usd N  refuse the launch when the ledger (state/ledger.csv) plus this run's worst case would pass N dollars
#          --window-hours N  refuse a launch that would end after N hours from the first launch in the ledger
#          --rehearse      a rehearsal of the console path: a t3.micro for at most 30 minutes that runs the guest script in
#                          dry mode (no build, no model), prints a console-sized evidence payload and powers itself off. A few
#                          cents at most. It proves start marker, result block, evidence transport, poweroff and the sweep.
#          --skip-sg-check with --sg: accept a group that has an inbound rule open to the internet (default: refuse)
# Fewest calls and resources: with --ami --subnet --sg --name the launch makes one identity call, one describe-security-groups
# (the inbound check), one describe-instances (the one-instance-at-a-time check), one run-instances, one wait and a few
# console reads.
#
# Exit: 0 launched (or dry run would succeed), 1 refused or denied, 3 dry run inconclusive, 2 usage.
# The kill chain, in order: the instance terminates itself on any shutdown (instance-initiated-shutdown-behavior),
# a `shutdown -h +N` timer and a forced poweroff are the first lines of the user-data, the root volume is deleted
# with the instance, and this script terminates what it started if the START marker never appears.
# kill.sh does the rest and proves nothing is left.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 2
# shellcheck source=common.sh
. "$HERE/common.sh"

GO=0
PRINT_UD=0
SHA=""
SUBNET=""
SG=""
AMI=""
NAME="${EC2_NAME:-}"
ACCOUNT="${EC2_ACCOUNT:-}"
SKIP_SG=0
EXTRA_TAGS=""
TAG_KEYS=","
N_EXTRA=0
REHEARSE=0
while [ $# -gt 0 ]; do
    case "$1" in
        --go) GO=1 ;;
        --print-user-data) PRINT_UD=1 ;;
        --sha) SHA="${2:-}"; shift ;;
        --type) EC2_TYPE="${2:-}"; shift ;;
        --max-minutes) EC2_MAX_MINUTES="${2:-}"; shift ;;
        --subnet) SUBNET="${2:-}"; shift ;;
        --sg) SG="${2:-}"; shift ;;
        --ami) AMI="${2:-}"; shift ;;
        --name) NAME="${2:-}"; shift ;;
        --account) ACCOUNT="${2:-}"; shift ;;
        --tag)
            [[ ${2:-} =~ ^([A-Za-z0-9._-]+)=([A-Za-z0-9._-]+)$ ]] || die "--tag wants K=V (letters, digits and . _ - only), got [${2:-}]"
            case "${BASH_REMATCH[1]}" in
                Name | Project | "$EC2_RUN_KEY") die "--tag key [${BASH_REMATCH[1]}] is reserved" ;;
            esac
            case "$TAG_KEYS" in *",${BASH_REMATCH[1]},"*) die "--tag key [${BASH_REMATCH[1]}] given twice" ;; esac
            TAG_KEYS+="${BASH_REMATCH[1]},"
            N_EXTRA=$((N_EXTRA + 1))
            [ "$N_EXTRA" -le 5 ] || die "--tag: at most 5"
            EXTRA_TAGS+=",{Key=${BASH_REMATCH[1]},Value=${BASH_REMATCH[2]}}"
            shift ;;
        --skip-sg-check) SKIP_SG=1 ;;
        --rehearse) REHEARSE=1 ;;
        --threads) EC2_THREADS="${2:-}"; shift ;;
        --budget-usd) EC2_BUDGET_USD="${2:-}"; shift ;;
        --window-hours) EC2_WINDOW_HOURS="${2:-}"; shift ;;
        -h | --help) awk 'NR > 1 && /^#/ { print; next } NR > 1 { exit }' "$0"; exit 0 ;;
        *) echo "launch.sh: unknown argument $1" >&2; exit 2 ;;
    esac
    shift
done
if [ "$REHEARSE" = 1 ]; then # the cheapest instance and the shortest cap; --type and --max-minutes given with it are replaced
    EC2_TYPE=t3.micro
    EC2_MAX_MINUTES=30
    EC2_GRACE_MINUTES=2
    # shellcheck disable=SC2034 # read by price_note in common.sh, which this script sources
    EC2_PRICE_PER_HOUR=0.0104
    EC2_DISK_GB=60
fi
[[ $EC2_MAX_MINUTES =~ ^[0-9]+$ ]] && [ "$EC2_MAX_MINUTES" -ge 30 ] && [ "$EC2_MAX_MINUTES" -le 720 ] ||
    die "--max-minutes must be a number from 30 to 720, got [$EC2_MAX_MINUTES]"
[[ $EC2_TYPE =~ ^[a-z0-9]+\.[a-z0-9]+$ ]] || die "odd instance type [$EC2_TYPE]"
export EC2_BUDGET_USD EC2_WINDOW_HOURS # read by budget_check in common.sh
if [ -n "$EC2_PRICE_PER_HOUR" ]; then
    [[ $EC2_PRICE_PER_HOUR =~ ^[0-9]+(\.[0-9]+)?$ ]] && awk -v p="$EC2_PRICE_PER_HOUR" 'BEGIN { exit (p > 0) ? 0 : 1 }' ||
        die "EC2_PRICE_PER_HOUR must be a positive number, got [${EC2_PRICE_PER_HOUR:0:20}]"
fi
[[ $EC2_THREADS =~ ^[0-9]+$ ]] && [ "$EC2_THREADS" -ge 1 ] && [ "$EC2_THREADS" -le 512 ] ||
    die "--threads must be a number from 1 to 512, got [${EC2_THREADS:0:20}]"
NAME="${NAME:-$EC2_PROJECT_VALUE}"
[[ $NAME =~ ^[A-Za-z0-9._:/@-]+$ ]] || die "odd Name tag [$NAME] (letters, digits and . _ : / @ - only)"
[ -z "$AMI" ] || [[ $AMI =~ ^ami-[0-9a-f]+$ ]] || die "odd --ami [$AMI]"
[ -z "$SG" ] || [[ $SG =~ ^sg-[0-9a-f]+$ ]] || die "odd --sg [$SG]"
[ -z "$SUBNET" ] || [[ $SUBNET =~ ^subnet-[0-9a-f]+$ ]] || die "odd --subnet [$SUBNET]"
[ -z "$ACCOUNT" ] || [[ $ACCOUNT =~ ^[0-9]{12}$ ]] || die "--account must be 12 digits, got [$ACCOUNT]"
# These reach the user-data, which a root shell runs: a stray quote or newline there is code.
[[ $EC2_GRACE_MINUTES =~ ^[0-9]+$ ]] && [ "$EC2_GRACE_MINUTES" -ge 1 ] && [ "$EC2_GRACE_MINUTES" -le 240 ] ||
    die "EC2_GRACE_MINUTES must be a number from 1 to 240, got [$EC2_GRACE_MINUTES]"
[ "$EC2_GRACE_MINUTES" -lt "$EC2_MAX_MINUTES" ] || die "EC2_GRACE_MINUTES ($EC2_GRACE_MINUTES) must be less than --max-minutes ($EC2_MAX_MINUTES)"
[[ $EC2_DISK_GB =~ ^[0-9]+$ ]] && [ "$EC2_DISK_GB" -ge 60 ] && [ "$EC2_DISK_GB" -le 2000 ] ||
    die "EC2_DISK_GB must be a number from 60 to 2000, got [$EC2_DISK_GB]"
[[ $EC2_REPO_URL =~ ^https://[A-Za-z0-9._/-]+$ ]] || die "odd EC2_REPO_URL [$EC2_REPO_URL] (https and plain path characters only)"
[[ $EC2_REGION =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+$ ]] || die "odd EC2_REGION [$EC2_REGION]"

RUN_ID="${EC2_RUN_ID:-dg-$(date -u +%Y%m%dT%H%M%SZ)}"
[[ $RUN_ID =~ ^[A-Za-z0-9._-]+$ ]] || die "odd run id [$RUN_ID]"

if [ -z "$SHA" ]; then
    REMOTE_MAIN="$(git ls-remote "$EC2_REPO_URL" refs/heads/main)" || die "git ls-remote $EC2_REPO_URL failed"
    SHA="${REMOTE_MAIN%%[[:space:]]*}"
fi
[[ $SHA =~ ^[0-9a-f]{40}$ ]] || die "--sha must be 40 hex characters, got [$SHA]"

# ---------------------------------------------------------------- user data
build_user_data() {
    local header
    header="$(
        cat <<'EOF'
#!/bin/bash
# Hard cap first, before anything that can hang: a timer, then a forced poweroff behind it.
shutdown -h +@MAX@ >/dev/null 2>&1 || poweroff -f
( sleep @BACKSTOP@; poweroff -f ) >/dev/null 2>&1 &
systemctl disable --now ssh.socket ssh.service >/dev/null 2>&1
printf 'DGRUN START @RUN@\n' >>/dev/ttyS0
export DG_RUN_ID=@RUN@ DG_SHA=@SHA@ DG_GRACE_MIN=@GRACE@ DG_MAX_MIN=@MAX@ DG_REPO_URL=@REPO@ DG_INSTANCE_TYPE=@TYPE@ DG_THREADS=@THREADS@ @REHEARSE_ENV@
mkdir -p /opt/dg
EOF
    )"
    header="${header//@MAX@/$EC2_MAX_MINUTES}"
    header="${header//@BACKSTOP@/$((EC2_MAX_MINUTES * 60 + 300))}"
    header="${header//@RUN@/$RUN_ID}"
    header="${header//@SHA@/$SHA}"
    header="${header//@GRACE@/$EC2_GRACE_MINUTES}"
    header="${header//@REPO@/$EC2_REPO_URL}"
    header="${header//@TYPE@/$EC2_TYPE}"
    header="${header//@THREADS@/$EC2_THREADS}"
    if [ "$REHEARSE" = 1 ]; then header="${header//@REHEARSE_ENV@/DG_DRY=1 DG_REHEARSE=1}"; else header="${header//@REHEARSE_ENV@/}"; fi
    printf '%s\n' "$header"
    # The two guest scripts travel as one gzip tarball in base64: together they are over EC2's 16 KB user-data limit as
    # plain text. Decode it with: sed -n "/^base64 -d/,/^DG_PACK_EOF/p" <file> | sed '1d;$d' | base64 -d | tar -xz
    printf "base64 -d <<'DG_PACK_EOF' | tar -xzf - -C /opt/dg\n"
    tar -cf - --mtime=@0 --owner=0 --group=0 --numeric-owner -C "$HERE" remote-run.sh report.py | gzip -9n | base64 -w 76
    printf 'DG_PACK_EOF\n'
    # A pack that did not unpack must not leave a paid instance idle until the timer.
    printf '[ -s /opt/dg/remote-run.sh ] && [ -s /opt/dg/report.py ] || { printf "DGERR the script pack did not unpack\\n" >>/dev/ttyS0; poweroff -f; }\n'
    printf 'bash /opt/dg/remote-run.sh\n'
    printf 'printf "DGRUN GUEST SCRIPT RETURNED rc=%%s\\n" "$?" >>/dev/ttyS0\n'
    printf 'sleep 120\npoweroff -f\n'
}

UD_FILE="$EC2_STATE_DIR/$RUN_ID.userdata.sh"
build_user_data >"$UD_FILE" || die "could not build the user-data"
# The pack is built inside a function whose status is its last printf: decode it here and compare, before any AWS call.
verify_pack() {
    local dir rc
    dir="$(mktemp -d)" || return 1
    sed -n "/^base64 -d/,/^DG_PACK_EOF/p" "$UD_FILE" | sed '1d;$d' | base64 -d | tar -xzf - -C "$dir" || { rm -rf "$dir"; return 1; }
    cmp -s "$dir/remote-run.sh" "$HERE/remote-run.sh" && cmp -s "$dir/report.py" "$HERE/report.py"
    rc=$?
    rm -rf "$dir"
    return "$rc"
}
verify_pack || die "the script pack in the user-data does not restore remote-run.sh and report.py"
UD_BYTES="$(wc -c <"$UD_FILE")"
[ "$UD_BYTES" -lt 16000 ] || die "user-data is $UD_BYTES bytes; EC2 accepts 16384"
FIRST_CMD="$(awk 'NR > 1 && $0 !~ /^[[:space:]]*(#|$)/ { print; exit }' "$UD_FILE")"
[[ $FIRST_CMD == "shutdown -h +"* ]] || die "the hard cap is not the first command of the user-data (it is: ${FIRST_CMD:0:60})"
if [ "$PRINT_UD" = 1 ]; then
    cat "$UD_FILE"
    exit 0
fi

# ---------------------------------------------------------------- facts from AWS
banner
if [ "$GO" = 1 ]; then
    [ -n "$ACCOUNT" ] || die "--go needs --account <12 digits>: the account you mean to launch in (these credentials are for $CALLER_ACCOUNT)"
    [ "$ACCOUNT" = "$CALLER_ACCOUNT" ] || die "--account $ACCOUNT, but these credentials are for $CALLER_ACCOUNT. Nothing was launched."
    # kill.sh and results.sh run at the end, with whatever credentials exist then. Credentials that die earlier leave a
    # running instance that only its own timer can stop, so refuse a session that will not outlive the cleanup window.
    NEED=$(($(date +%s) + (EC2_MAX_MINUTES + EC2_GRACE_MINUTES) * 60 + 600))
    if [[ ${EC2_SESSION_EXPIRES:-} =~ ^[0-9]+$ ]]; then
        [ "$EC2_SESSION_EXPIRES" -ge "$NEED" ] ||
            die "the stored session ends $(date -d "@$EC2_SESSION_EXPIRES" '+%F %T'), before the run's cleanup window ($(date -d "@$NEED" '+%F %T')). Run session.sh again, then launch."
    else
        say "note: cannot tell when these credentials expire; kill.sh and results.sh need valid ones at $(date -d "@$NEED" '+%F %T')"
    fi
fi
AMI_RAW=""
if [ -n "$AMI" ]; then
    ROOT_DEV="${EC2_ROOT_DEV:-/dev/sda1}"
    say "using --ami $AMI, root device $ROOT_DEV (no image lookups)"
else
    AMI_RAW="$(aws --region "$EC2_REGION" ssm get-parameter --name "$EC2_AMI_PARAM" --query Parameter.Value --output text 2>&1)"
    if [[ $AMI_RAW =~ ^ami-[0-9a-f]+$ ]]; then
        AMI="$AMI_RAW"
    else
        say "ssm parameter gave no AMI (${AMI_RAW:0:120}); asking describe-images"
        AMI_RAW="$(ec2 describe-images --owners 099720109477 \
            --filters 'Name=name,Values=ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*' 'Name=state,Values=available' \
            --query 'sort_by(Images,&CreationDate)[-1].ImageId' --output text 2>&1)"
        [[ $AMI_RAW =~ ^ami-[0-9a-f]+$ ]] && AMI="$AMI_RAW"
    fi
    [ -n "$AMI" ] || die "could not resolve an Ubuntu 24.04 AMI: ${AMI_RAW:0:200}"
    ROOT_DEV="$(ec2 describe-images --image-ids "$AMI" --query 'Images[0].RootDeviceName' --output text 2>&1)" || ROOT_DEV=""
    [[ $ROOT_DEV =~ ^/dev/[a-z0-9/]+$ ]] || { say "root device of $AMI unknown (${ROOT_DEV:0:80}); assuming /dev/sda1"; ROOT_DEV=/dev/sda1; }
fi

if [ -z "$SUBNET" ]; then
    VPC="$(ec2 describe-vpcs --filters Name=is-default,Values=true --query 'Vpcs[0].VpcId' --output text 2>&1)" || VPC=""
    [[ $VPC =~ ^vpc-[0-9a-f]+$ ]] || die "no default VPC here (${VPC:0:120}); pass --subnet"
    SUBNET="$(ec2 describe-subnets --filters "Name=vpc-id,Values=$VPC" Name=default-for-az,Values=true \
        --query 'Subnets[0].SubnetId' --output text 2>&1)" || SUBNET=""
fi
[[ $SUBNET =~ ^subnet-[0-9a-f]+$ ]] || die "no usable subnet (${SUBNET:0:120}); pass --subnet"
VPC=""
if [ -z "$SG" ]; then # the VPC is only needed to create or probe a security group
    VPC="$(ec2 describe-subnets --subnet-ids "$SUBNET" --query 'Subnets[0].VpcId' --output text 2>&1)" || VPC=""
    [[ $VPC =~ ^vpc-[0-9a-f]+$ ]] || die "cannot read the VPC of $SUBNET (${VPC:0:120})"
fi

if [ -n "$SG" ] && [ "$SKIP_SG" != 1 ]; then
    SG_JSON="$(ec2 describe-security-groups --group-ids "$SG" --query 'SecurityGroups[0].IpPermissions' --output json 2>&1)" ||
        die "cannot read the inbound rules of $SG (${SG_JSON:0:200}); pass --skip-sg-check to go without the check"
    SG_OPEN="$(python3 -I -c 'import json, sys
p = json.load(sys.stdin)
assert isinstance(p, list), "no IpPermissions list"
print(sum(1 for r in p if any(x.get("CidrIp") == "0.0.0.0/0" for x in r.get("IpRanges", [])) or any(x.get("CidrIpv6") == "::/0" for x in r.get("Ipv6Ranges", []))))' <<<"$SG_JSON" 2>&1)" ||
        die "could not read the inbound rules of $SG: ${SG_OPEN:0:200}"
    [[ $SG_OPEN =~ ^[0-9]+$ ]] || die "odd answer reading the rules of $SG: ${SG_OPEN:0:100}"
    [ "$SG_OPEN" -eq 0 ] || die "$SG has $SG_OPEN inbound rule(s) open to the internet. Use a closed group, or pass --skip-sg-check."
fi

LIVE="$(live_ids "$EC2_PROJECT_KEY" "$EC2_PROJECT_VALUE")" || die "cannot list live instances, so cannot prove there is only one"
if [ -n "$LIVE" ]; then
    if [ "$GO" = 1 ]; then die "an instance of this project is already live ($LIVE); run kill.sh --all first"; fi
    say "note: an instance of this project is live ($LIVE); --go would refuse"
fi

# This toolkit's job runs x86_64 only (the Mojo toolchain needs it) and has no NVIDIA driver image yet. RunInstances would
# fail on an architecture mismatch anyway, at no cost; a GPU type would launch and bill with no use of the card.
if type_info "$EC2_TYPE"; then
    case "$ITYPE_ARCH" in
        x86_64 | None | "") ;;
        *) die "$EC2_TYPE is $ITYPE_ARCH; this toolkit runs x86_64 only (the Mojo toolchain needs it). Nothing was launched." ;;
    esac
    case "$ITYPE_GPU" in
        None | "") ;;
        *) die "$EC2_TYPE has a GPU ($ITYPE_GPU) and there is no NVIDIA driver image yet. Nothing was launched." ;;
    esac
elif [ "$GO" = 1 ]; then
    die "cannot read the properties of $EC2_TYPE, so the architecture and GPU checks cannot run. Nothing was launched."
fi
# Accelerator families that EC2 does not report as a GPU (Inferentia, Trainium, Gaudi, FPGA) are x86_64 hosts with no use here.
case "${EC2_TYPE%%.*}" in
    inf* | trn* | dl* | f1*) die "$EC2_TYPE is an accelerator type this toolkit has no driver for. Nothing was launched." ;;
esac

# RunInstances fails on its own when the vCPU quota is short, and the dry run does not say so: read the quota first.
# The quota is per family group (Standard, G and VT, P), and only running instances of the same group count against it.
# Unknown is said, never read as enough.
quota_check() {
    local qinfo code label need q rows have t c th
    if ! qinfo="$(quota_for_type "$EC2_TYPE")"; then
        say "note: the vCPU quota family of $EC2_TYPE is not known here; the quota is not checked"
        return 0
    fi
    code="${qinfo%%$'\t'*}"
    label="${qinfo#*$'\t'}"
    need="$ITYPE_VCPUS"
    [[ $need =~ ^[0-9]+$ ]] || { say "note: the vCPU count of $EC2_TYPE is not known here; the quota is not checked"; return 0; }
    if ! q="$(aws --region "$EC2_REGION" service-quotas get-service-quota --service-code ec2 --quota-code "$code" --query Quota.Value --output text 2>&1)"; then
        say "note: the vCPU quota could not be read (${q:0:100}); RunInstances itself refuses when it is too low"
        return 0
    fi
    [[ $q =~ ^[0-9]+(\.[0-9]+)?$ ]] || { say "note: odd answer reading the vCPU quota [${q:0:60}]"; return 0; }
    if ! rows="$(ec2 describe-instances --filters Name=instance-state-name,Values=pending,running \
        --query 'Reservations[].Instances[].[InstanceType,CpuOptions.CoreCount,CpuOptions.ThreadsPerCore]' --output text 2>&1)"; then
        say "note: running vCPUs could not be counted (${rows:0:100}); the quota is $q"
        return 0
    fi
    have=0
    while read -r t c th; do
        [[ $c =~ ^[0-9]+$ && $th =~ ^[0-9]+$ ]] || continue
        [ "$(quota_for_type "$t" 2>/dev/null | cut -f1)" = "$code" ] || continue
        have=$((have + c * th))
    done <<<"$rows"
    say "vCPU quota (running on-demand $label): $q, running now: $have, this run needs $need"
    awk -v q="$q" -v h="$have" -v n="$need" 'BEGIN { exit (q - h >= n) ? 0 : 1 }' ||
        die "not enough vCPU quota: $q allowed, $have running, $need needed. Ask for a quota increase or stop something first. Nothing was launched."
}
quota_check

if [ -z "$EC2_PRICE_PER_HOUR" ]; then
    if PRICE_FOUND="$(price_lookup "$EC2_TYPE")"; then
        EC2_PRICE_PER_HOUR="$PRICE_FOUND"
    else
        say "note: the price of $EC2_TYPE could not be read from the Pricing API"
    fi
fi
budget_check "$(effective_price)" "$EC2_MAX_MINUTES"

HOURS="$(awk -v m="$EC2_MAX_MINUTES" 'BEGIN { printf "%.2f", m / 60 }')"
say "plan: run $RUN_ID, name $NAME, $EC2_TYPE, $AMI, $SUBNET (${VPC:-vpc not looked up}), sg ${SG:-new}, ${EC2_DISK_GB} GB gp3 root ($ROOT_DEV)"
say "plan: mojo-dllm $SHA, hard cap $EC2_MAX_MINUTES min"
say "plan: $(price_note "$HOURS")"

TAGS="Key=$EC2_PROJECT_KEY,Value=$EC2_PROJECT_VALUE},{Key=$EC2_RUN_KEY,Value=$RUN_ID}${EXTRA_TAGS}"
TAGS="${TAGS%\}}"; TAGS="${TAGS#\{}"
launch_args() { # $1 = security group id
    printf '%s\n' \
        --image-id "$AMI" --instance-type "$EC2_TYPE" --count 1 \
        --subnet-id "$SUBNET" --security-group-ids "$1" --associate-public-ip-address \
        --instance-initiated-shutdown-behavior terminate \
        --metadata-options HttpTokens=required,HttpEndpoint=enabled,HttpPutResponseHopLimit=1 \
        --block-device-mappings "DeviceName=$ROOT_DEV,Ebs={VolumeSize=$EC2_DISK_GB,VolumeType=gp3,DeleteOnTermination=true}" \
        --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$NAME},{$TAGS}]" \
        "ResourceType=volume,Tags=[{$TAGS}]" \
        --user-data "file://$UD_FILE"
}

# ---------------------------------------------------------------- dry run (skipped for --go with --sg)
if [ "$GO" = 1 ] && [ -n "$SG" ]; then
    say "no dry run: --sg given, so a refusal by RunInstances leaves nothing behind"
else
    PROBE_SG="$SG"
    if [ -z "$PROBE_SG" ]; then
        PROBE_SG="$(ec2 describe-security-groups --filters "Name=vpc-id,Values=$VPC" Name=group-name,Values=default \
            --query 'SecurityGroups[0].GroupId' --output text 2>&1)" || PROBE_SG=""
        [[ $PROBE_SG =~ ^sg-[0-9a-f]+$ ]] || PROBE_SG=sg-00000000000000000
    fi
    mapfile -t ARGS < <(launch_args "$PROBE_SG")
    DRY_OUT="$(ec2 run-instances --dry-run "${ARGS[@]}" 2>&1)"
    VERDICT="$(classify_dry_run "$DRY_OUT")"
    say "RunInstances dry run: $VERDICT"
    [ "$VERDICT" = ALLOWED ] || say "   ${DRY_OUT:0:300}"
    SG_VERDICT=ALLOWED
    if [ -z "$SG" ]; then
        SG_OUT="$(ec2 create-security-group --dry-run --group-name "dry-$RUN_ID" --description "mojo-dllm parity run, no inbound" --vpc-id "$VPC" \
            --tag-specifications "ResourceType=security-group,Tags=[{$TAGS}]" 2>&1)"
        SG_VERDICT="$(classify_dry_run "$SG_OUT")"
        say "CreateSecurityGroup dry run: $SG_VERDICT"
    fi
    if [ "$VERDICT" != ALLOWED ] || [ "$SG_VERDICT" != ALLOWED ]; then
        say "refusing: not allowed (or not provable) with this identity. Nothing was launched."
        if [ "$VERDICT" = DENIED ] || [ "$SG_VERDICT" = DENIED ]; then exit 1; fi
        exit 3
    fi
    if [ "$GO" != 1 ]; then
        say "dry run only: nothing was launched. Add --go to launch."
        exit 0
    fi
fi

# ---------------------------------------------------------------- launch for real
LAUNCHED=0
CONFIRMED=0
IID=""
cleanup() {
    local rc=$?
    trap '' INT TERM # a second Ctrl-C must not stop the cleanup half way
    if [ "$LAUNCHED" = 1 ] && [ "$CONFIRMED" != 1 ]; then
        say "!! launch not confirmed; terminating run $RUN_ID" >&2
        if [[ $IID =~ ^i-[0-9a-f]+$ ]]; then # the instance we know first, by id: one call, no tag lookup
            T_OUT="$(ec2 terminate-instances --instance-ids "$IID" 2>&1)" || say "!! terminate $IID failed: ${T_OUT:0:200}" >&2
        fi
        bash "$HERE/kill.sh" --run "$RUN_ID" || say "!! kill.sh failed; run: bash $HERE/kill.sh --all" >&2
    fi
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

printf '%s\n' "$CALLER_ACCOUNT" >"$EC2_STATE_DIR/account" # kill.sh and results.sh refuse another account
LAUNCHED=1 # before the first creating call: a failure inside it still gets the tag-based kill
if [ -z "$SG" ]; then
    SG="$(ec2 create-security-group --group-name "mojo-dllm-$RUN_ID" --description "mojo-dllm parity run, no inbound" \
        --vpc-id "$VPC" --tag-specifications "ResourceType=security-group,Tags=[{$TAGS}]" --query GroupId --output text 2>&1)" ||
        die "create-security-group failed: ${SG:0:300}"
    [[ $SG =~ ^sg-[0-9a-f]+$ ]] || die "odd security group id [${SG:0:100}]"
    say "security group $SG: no inbound rule (the default outbound rule stays)"
fi
LAUNCH_AT="$(date +%s)"
DEADLINE=$((LAUNCH_AT + EC2_MAX_MINUTES * 60))
{
    echo "RUN_ID=$RUN_ID"
    echo "ACCOUNT=$CALLER_ACCOUNT"
    echo "REGION=$EC2_REGION"
    echo "TYPE=$EC2_TYPE"
    echo "PRICE_PER_HOUR=$(effective_price)"
    echo "THREADS=$EC2_THREADS"
    echo "SG_ID=$SG"
    echo "SHA=$SHA"
    echo "DEADLINE_EPOCH=$DEADLINE"
    echo "LAUNCH_EPOCH=$LAUNCH_AT"
} >"$EC2_STATE_DIR/$RUN_ID.env"
printf '%s\n' "$RUN_ID" >"$EC2_STATE_DIR/latest"
# The row opens before the call that creates the instance: a run-instances that fails after EC2 made the instance still
# bills, and an open row is the conservative state (kill.sh closes it once nothing is live).
ledger_open "$RUN_ID" "$EC2_TYPE" "$(effective_price)" "$LAUNCH_AT" "$EC2_MAX_MINUTES"

mapfile -t ARGS < <(launch_args "$SG")
IID="$(ec2 run-instances "${ARGS[@]}" --query 'Instances[0].InstanceId' --output text 2>&1)" ||
    die "run-instances failed: ${IID:0:300}"
[[ $IID =~ ^i-[0-9a-f]+$ ]] || die "odd instance id [${IID:0:100}]"
echo "INSTANCE_ID=$IID" >>"$EC2_STATE_DIR/$RUN_ID.env"
say "launched $IID (run $RUN_ID); waiting for the START marker on the console"

W="$(ec2 wait instance-running --instance-ids "$IID" 2>&1)" || die "instance did not reach running: ${W:0:200}"
for ((i = 1; i <= EC2_START_POLLS; i++)); do
    CON="$(ec2 get-console-output --instance-id "$IID" --latest --query Output --output text 2>&1)" || CON=""
    if [[ $CON == *"DGRUN START $RUN_ID"* ]]; then
        CONFIRMED=1
        break
    fi
    nap
done
[ "$CONFIRMED" = 1 ] || die "no START marker after $EC2_START_POLLS polls"

say "CONFIRMED: $IID runs the bootstrap. Hard cap in $EC2_MAX_MINUTES min ($(date -d "@$DEADLINE" '+%F %T'))."
say "end of the run, one command: bash $HERE/harvest.sh --run $RUN_ID   (waits for the result, restores the evidence, terminates, sweeps)"
say "read only:           bash $HERE/results.sh --run $RUN_ID --wait 5400"
say "kill it any time:    bash $HERE/kill.sh --run $RUN_ID"
