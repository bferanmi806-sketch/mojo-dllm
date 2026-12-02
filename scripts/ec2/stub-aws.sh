#!/usr/bin/env bash
# Stub `aws` for selftest.sh. Answers with the text the real CLI would print for the exact --query/--output
# forms the scripts use. State lives in $STUB_DIR; every call is appended to $STUB_DIR/calls.log.
#   mode (file)        allowed | denied | runfail | stuck | volleft | inconclusive | listfail
#   inst (file)        none | running | terminated
#   console.txt        what get-console-output prints
#   groups (file)      security group ids that "exist" with our tag
#   sgperms (file)     JSON the inbound-rules query of a reused group prints ("FAIL" makes the call fail)
#   itype (file)       what describe-instance-types prints: arch, default vCPUs, first GPU name (tab separated); "FAIL" makes the call fail
#   price.json (file)  the PriceList[0] JSON document pricing get-products prints ("FAIL" makes the call fail)
#   cpuopts (file)     running instances for the quota check: type, cores, threads per core, one line each
# STUB_DENY_OPS: space-separated op names that answer UnauthorizedOperation in mode denied (default RunInstances).
set -u
d="${STUB_DIR:?STUB_DIR not set}"
mode="$(cat "$d/mode" 2>/dev/null || echo allowed)"
inst="$(cat "$d/inst" 2>/dev/null || echo none)"

# Drop the global --region pair so the dispatch below sees `service subcommand ...`.
argv=()
while [ $# -gt 0 ]; do
    case "$1" in
        --region) shift 2 ;;
        *) argv+=("$1"); shift ;;
    esac
done
set -- "${argv[@]}"
printf '%s [key=%s]\n' "$*" "${AWS_ACCESS_KEY_ID:-}" >>"$d/calls.log"
all=" $* "
has() { [[ $all == *"$1"* ]]; }

camel() { # run-instances -> RunInstances
    local out="" part
    IFS=- read -ra parts <<<"$1"
    for part in "${parts[@]}"; do out+="$(tr '[:lower:]' '[:upper:]' <<<"${part:0:1}")${part:1}"; done
    printf '%s' "$out"
}
dry() { # $1 = subcommand; answers like EC2 does for --dry-run
    local op denied
    op="$(camel "$1")"
    if [ "$mode" = inconclusive ] && [ "$1" = run-instances ]; then
        echo "An error occurred (InvalidAMIID.NotFound) when calling the RunInstances operation: The image id does not exist" >&2
        exit 254
    fi
    denied=" ${STUB_DENY_OPS:-RunInstances} "
    if [ "$mode" = denied ] && [[ $denied == *" $op "* ]]; then
        echo "An error occurred (UnauthorizedOperation) when calling the $op operation: You are not authorized to perform this operation." >&2
    else
        echo "An error occurred (DryRunOperation) when calling the $op operation: Request would have succeeded, but DryRun flag is set." >&2
    fi
    exit 254
}

svc="${1:-}"
sub="${2:-}"
case "$svc" in
    ec2)
        if has " --dry-run "; then dry "$sub"; fi
        case "$sub" in
            describe-instances)
                if has "CpuOptions"; then
                    cat "$d/cpuopts" 2>/dev/null
                    exit 0
                fi
                if [ "$mode" = listfail ]; then
                    echo "An error occurred (RequestLimitExceeded) when calling the DescribeInstances operation: slow down" >&2
                    exit 254
                fi
                if has "State.Name"; then
                    case "$inst" in none) echo None ;; *) echo "$inst" ;; esac
                else
                    if [ -s "$d/lingers" ] && [ "$(cat "$d/lingers")" -gt 0 ]; then
                        echo $(($(cat "$d/lingers") - 1)) >"$d/lingers"
                        echo "i-0aaaabbbbccccdddd"
                    else
                        case "$inst" in running) echo "i-0aaaabbbbccccdddd" ;; esac
                    fi
                fi
                ;;
            run-instances)
                if [ "$mode" = runfail ]; then
                    echo "An error occurred (UnauthorizedOperation) when calling the RunInstances operation: nope" >&2
                    exit 254
                fi
                echo running >"$d/inst"
                echo "i-0aaaabbbbccccdddd"
                ;;
            terminate-instances)
                [ "$mode" = stuck ] || echo terminated >"$d/inst"
                [ "$mode" != lingering ] || echo 2 >"$d/lingers"
                ;;
            wait)
                case "${3:-}" in
                    instance-running) : ;;
                    instance-terminated)
                        if [ "$(cat "$d/inst")" = terminated ]; then :; else
                            echo "Waiter InstanceTerminated failed: Max attempts exceeded" >&2
                            exit 255
                        fi
                        ;;
                esac
                ;;
            get-console-output)
                if has " --latest " && [ -e "$d/latestfail" ]; then
                    echo "An error occurred (InvalidParameterValue) when calling the GetConsoleOutput operation: latest is not available" >&2
                    exit 254
                fi
                cat "$d/console.txt" 2>/dev/null
                ;;
            describe-volumes) [ "$mode" = volleft ] && echo "vol-0123456789abcdef0" ;;
            delete-volume) : >/dev/null ;;
            describe-security-groups)
                if has "IpPermissions"; then
                    if [ "$(cat "$d/sgperms" 2>/dev/null)" = FAIL ]; then
                        echo "An error occurred (UnauthorizedOperation) when calling the DescribeSecurityGroups operation: nope" >&2
                        exit 254
                    fi
                    cat "$d/sgperms" 2>/dev/null || echo "[]"
                elif has "group-name,Values=default"; then echo "sg-0def0def0def0def0"; else cat "$d/groups" 2>/dev/null; fi
                ;;
            create-security-group) echo "sg-0123456789abcdef0" | tee "$d/groups" ;;
            delete-security-group) : >"$d/groups" ;;
            describe-vpcs) echo "vpc-0123456789abcdef0" ;;
            describe-subnets)
                if has "VpcId"; then echo "vpc-0123456789abcdef0"; else echo "subnet-0123456789abcdef0"; fi
                ;;
            describe-images)
                if has "RootDeviceName"; then echo "/dev/sda1"; else echo "ami-0123456789abcdef0"; fi
                ;;
            describe-instance-types)
                # arch, default vCPUs, first GPU name: one tab-separated line, as --output text prints the list
                it="$(cat "$d/itype" 2>/dev/null || printf 'x86_64\t16\tNone')"
                if [ "$it" = FAIL ]; then echo "An error occurred (UnauthorizedOperation) when calling the DescribeInstanceTypes operation" >&2; exit 254; fi
                printf '%s\n' "$it"
                ;;
            create-tags) : ;;
            *) echo "stub aws: unhandled ec2 $sub" >&2; exit 99 ;;
        esac
        ;;
    ssm) echo "ami-0123456789abcdef0" ;;
    sts)
        case "$sub" in
            get-caller-identity)
                if has "Arn"; then echo "arn:aws:iam::123456789012:user/stub-user"; else echo "123456789012"; fi
                ;;
            get-session-token | assume-role)
                echo '{"Credentials":{"AccessKeyId":"AKIASTUB","SecretAccessKey":"stubsecretvalue","SessionToken":"stubtokenvalue","Expiration":"2030-01-01T00:00:00Z"}}'
                ;;
            *) echo "stub aws: unhandled sts $sub" >&2; exit 99 ;;
        esac
        ;;
    iam)
        if [ "$mode" = noname ] && ! has " --user-name "; then
            echo "An error occurred (AccessDenied) when calling the ListMFADevices operation: not authorized on resource: user" >&2
            exit 254
        fi
        echo "arn:aws:iam::123456789012:mfa/stub-user"
        ;;
    service-quotas)
        if [ "$(cat "$d/quota" 2>/dev/null)" = FAIL ]; then
            echo "An error occurred (AccessDeniedException) when calling the GetServiceQuota operation: nope" >&2
            exit 254
        fi
        cat "$d/quota" 2>/dev/null || echo "32.0"
        ;;
    pricing)
        if [ "$(cat "$d/price.json" 2>/dev/null)" = FAIL ]; then
            echo "An error occurred (AccessDeniedException) when calling the GetProducts operation: nope" >&2
            exit 254
        fi
        cat "$d/price.json" 2>/dev/null || echo None
        ;;
    configure)
        case "$sub" in
            list-profiles) printf 'base\nrole-a\nrole-b\n' ;;
            get)
                key="${3:-}"
                prof=""
                for ((i = 1; i <= $#; i++)); do
                    [ "${!i}" = "--profile" ] && { j=$((i + 1)); prof="${!j}"; }
                done
                case "$key:$prof" in
                    aws_access_key_id:base) echo "AKIABASESTUB" ;;
                    role_arn:role-a) echo "arn:aws:iam::123456789012:role/role-a" ;;
                    role_arn:role-b) echo "arn:aws:iam::123456789012:role/role-b" ;;
                    *) exit 1 ;;
                esac
                ;;
            *) exit 1 ;;
        esac
        ;;
    *) echo "stub aws: unhandled $svc" >&2; exit 99 ;;
esac
exit 0
