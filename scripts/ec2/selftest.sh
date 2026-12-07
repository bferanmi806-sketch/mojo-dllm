#!/usr/bin/env bash
# selftest.sh: tests for the EC2 scripts, against a stub `aws` (stub-aws.sh). No network, no AWS account.
#   bash scripts/ec2/selftest.sh
# Exit 0 only when every check ran and passed; the last line says how many ran.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 2
T="$(mktemp -d)" || exit 2
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"
cp "$HERE/stub-aws.sh" "$T/bin/aws" && chmod +x "$T/bin/aws" || exit 2

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf 'ok    %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '      %s\n' "$2" | cut -c1-300; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "got [$2] want [$3]"; fi; }
has() { if [[ $2 == *"$3"* ]]; then ok "$1"; else bad "$1" "missing [$3] in: ${2:0:240}"; fi; }
hasnt() { if [[ $2 != *"$3"* ]]; then ok "$1"; else bad "$1" "unexpected [$3]"; fi; }

SHA=0123456789abcdef0123456789abcdef01234567
export PATH="$T/bin:$PATH"
export STUB_DIR="$T/stub" EC2_STATE_DIR="$T/state"
export EC2_ACCOUNT=123456789012
export EC2_RUN_ID=r1 EC2_POLL_SECONDS=0 EC2_START_POLLS=3 EC2_TERM_POLLS=3 EC2_REGION=us-east-2
unset AWS_PROFILE AWS_DEFAULT_PROFILE AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN

reset() { # $1 mode, $2 inst state, $3 console text (default empty)
    rm -rf "$STUB_DIR" "$EC2_STATE_DIR"
    mkdir -p "$STUB_DIR" "$EC2_STATE_DIR"
    printf '%s\n' "${1:-allowed}" >"$STUB_DIR/mode"
    printf '%s\n' "${2:-none}" >"$STUB_DIR/inst"
    printf '%s' "${3:-}" >"$STUB_DIR/console.txt"
    : >"$STUB_DIR/calls.log"
    : >"$STUB_DIR/groups"
}
OUT=""
RC=0
run() { OUT="$("$@" 2>&1)"; RC=$?; }
count() { # lines of calls.log matching a bash regex
    local n=0 line
    while IFS= read -r line; do [[ $line =~ $1 ]] && n=$((n + 1)); done <"$STUB_DIR/calls.log"
    echo "$n"
}
real_calls() { # calls of a subcommand that are NOT dry runs
    local all dry
    all="$(count "^ec2 $1 ")"
    dry="$(count "^ec2 $1 .*--dry-run")"
    echo $((all - dry))
}

# ---------------------------------------------------------------- 1. classification
# shellcheck source=common.sh
. "$HERE/common.sh"
eq "classify: DryRunOperation is ALLOWED" "$(classify_dry_run 'An error occurred (DryRunOperation) when calling the RunInstances operation: Request would have succeeded')" ALLOWED
eq "classify: UnauthorizedOperation is DENIED" "$(classify_dry_run 'An error occurred (UnauthorizedOperation) when calling the RunInstances operation: nope')" DENIED
eq "classify: AuthFailure is INCONCLUSIVE" "$(classify_dry_run 'An error occurred (AuthFailure) when calling the RunInstances operation: bad creds')" INCONCLUSIVE
eq "classify: empty output is INCONCLUSIVE" "$(classify_dry_run '')" INCONCLUSIVE
eq "classify: a bad AMI id is INCONCLUSIVE, never ALLOWED" "$(classify_dry_run 'An error occurred (InvalidAMIID.NotFound) when calling the RunInstances operation')" INCONCLUSIVE

# ---------------------------------------------------------------- 2. user data
reset allowed
run bash "$HERE/launch.sh" --print-user-data --sha "$SHA"
UD="$OUT"
eq "user-data: printing it exits 0" "$RC" 0
eq "user-data: makes no aws call" "$(wc -l <"$STUB_DIR/calls.log")" 0
has "user-data: is a shell script" "${UD:0:20}" "#!/bin/bash"
has "user-data: has the shutdown timer" "$UD" "shutdown -h +240"
pre="${UD%%base64 -d*}"
has "user-data: the timer comes before the script pack" "$pre" "shutdown -h +"
has "user-data: the script pack is there at all" "$UD" "base64 -d <<'DG_PACK_EOF' | tar -xzf - -C /opt/dg"
PK="$T/pack"
rm -rf "$PK"
mkdir -p "$PK"
printf '%s\n' "$UD" | sed -n "/^base64 -d/,/^DG_PACK_EOF/p" | sed '1d;$d' | base64 -d | tar -xzf - -C "$PK"
eq "user-data: the pack restores remote-run.sh exactly" "$(cmp -s "$PK/remote-run.sh" "$HERE/remote-run.sh" && echo same || echo different)" same
eq "user-data: the pack restores report.py exactly" "$(cmp -s "$PK/report.py" "$HERE/report.py" && echo same || echo different)" same
has "user-data: a pack that did not unpack powers off" "$UD" "DGERR the script pack did not unpack"
GUARD="$(printf '%s\n' "$UD" | /usr/bin/grep -m1 '^\[ -s /opt/dg/remote-run.sh \]')"
eq "user-data: the pack guard line is there" "$([ -n "$GUARD" ] && echo yes || echo no)" yes
GD="$T/guard"
rm -rf "$GD"
mkdir -p "$GD"
G="${GUARD//\/opt\/dg/$GD}"
G="${G//\/dev\/ttyS0/$GD/console}"
GOUT="$(bash -c 'poweroff() { echo "POWEROFF $*"; }; '"$G" 2>&1)"
has "user-data: with no pack on the disk, a pack that did not unpack powers off" "$GOUT" "POWEROFF -f"
has "user-data: and the console says why" "$(cat "$GD/console" 2>/dev/null)" "the script pack did not unpack"
echo x >"$GD/remote-run.sh"
echo x >"$GD/report.py"
GOUT="$(bash -c 'poweroff() { echo "POWEROFF $*"; }; '"$G" 2>&1)"
hasnt "user-data: with the pack on the disk, the guard leaves the instance running" "$GOUT" "POWEROFF"
: >"$GD/report.py"
GOUT="$(bash -c 'poweroff() { echo "POWEROFF $*"; }; '"$G" 2>&1)"
has "user-data: an empty report.py counts as a pack that did not unpack" "$GOUT" "POWEROFF -f"
has "user-data: the guest script is not exec'd, so a stray return still powers off" "$UD" "sleep 120"
has "user-data: has the forced poweroff backstop" "$UD" "poweroff -f"
has "user-data: forced poweroff backstop at the cap" "$UD" "( sleep 14700; poweroff -f )"
has "user-data: a failed shutdown timer powers off at once" "$UD" "shutdown -h +240 >/dev/null 2>&1 || poweroff -f"
has "user-data: hands the run its time cap" "$UD" "DG_MAX_MIN=240"
has "user-data: stops sshd" "$UD" "systemctl disable --now ssh.socket ssh.service"
has "user-data: prints the START marker" "$UD" "DGRUN START"
hasnt "user-data: carries no access key" "$UD" "AKIA"
hasnt "user-data: carries no secret key text" "$UD" "aws_secret"
eq "user-data: under 16000 bytes" "$([ "${#UD}" -lt 16000 ] && echo yes || echo "no, ${#UD}")" yes
has "user-data: pins the sha" "$UD" "$SHA"
run bash "$HERE/launch.sh" --print-user-data --sha deadbeef
eq "user-data: a short sha is refused" "$([ "$RC" -ne 0 ] && echo refused || echo accepted)" refused

# ---------------------------------------------------------------- 3. launch: dry run is the default
reset allowed
run bash "$HERE/launch.sh" --sha "$SHA"
eq "launch dry: exits 0 when RunInstances would succeed" "$RC" 0
has "launch dry: says it launched nothing" "$OUT" "nothing was launched"
eq "launch dry: one run-instances call, a dry one" "$(count '^ec2 run-instances .*--dry-run')" 1
eq "launch dry: no real run-instances" "$(real_calls run-instances)" 0
eq "launch dry: no real create-security-group" "$(real_calls create-security-group)" 0
eq "launch dry: no terminate" "$(count '^ec2 terminate-instances')" 0
reset denied
run bash "$HERE/launch.sh" --sha "$SHA"
eq "launch dry: exits 1 when RunInstances is denied" "$RC" 1
has "launch dry: names the denial" "$OUT" "DENIED"

# ---------------------------------------------------------------- 4. launch --go
START_CONSOLE=$'noise\nDGRUN START r1\nmore noise\n'
reset allowed none "$START_CONSOLE"
run bash "$HERE/launch.sh" --go --sha "$SHA"
eq "launch go: exits 0 when the instance reports START" "$RC" 0
eq "launch go: exactly one real run-instances" "$(real_calls run-instances)" 1
RI=""
while IFS= read -r l; do [[ $l == "ec2 run-instances "* && $l != *--dry-run* ]] && RI="$l"; done <"$STUB_DIR/calls.log"
has "launch go: shutdown behavior is terminate" "$RI" "--instance-initiated-shutdown-behavior terminate"
has "launch go: IMDSv2 required" "$RI" "HttpTokens=required"
has "launch go: root volume deleted on termination" "$RI" "DeleteOnTermination=true"
has "launch go: root device taken from the AMI" "$RI" "DeviceName=/dev/sda1"
has "launch go: instance tagged with the project" "$RI" "Key=Project,Value=mojo-dllm-cpu-parity"
has "launch go: volume tagged too" "$RI" "ResourceType=volume"
has "launch go: dedicated security group" "$RI" "--security-group-ids sg-0123456789abcdef0"
eq "launch go: one real security group created" "$(real_calls create-security-group)" 1
eq "launch go: no ingress rule added" "$(count 'authorize-security-group-ingress')" 0
eq "launch go: no terminate once confirmed" "$(count '^ec2 terminate-instances')" 0
RID="$(cat "$EC2_STATE_DIR/latest" 2>/dev/null)"
eq "launch go: run id recorded" "$([ -n "$RID" ] && echo yes || echo no)" yes
STATE_TXT="$(cat "$EC2_STATE_DIR/$RID.env" 2>/dev/null)"
has "launch go: state file has the instance id" "$STATE_TXT" "INSTANCE_ID=i-0aaaabbbbccccdddd"
has "launch go: state file has the deadline" "$STATE_TXT" "DEADLINE_EPOCH="
has "launch go: the user-data sent is kept for audit" "$(cat "$EC2_STATE_DIR/$RID.userdata.sh" 2>/dev/null | head -1)" "#!/bin/bash"
has "launch go: tells how to kill" "$OUT" "kill.sh --run $RID"

# a second launch while one is live must refuse
run bash "$HERE/launch.sh" --go --sha "$SHA"
eq "launch go: refuses while a tagged instance is live" "$([ "$RC" -ne 0 ] && echo refused || echo launched)" refused
eq "launch go: the refused launch made no second run-instances" "$(real_calls run-instances)" 1

# START never appears: the launcher must kill what it started
reset allowed none "boot noise only"
run bash "$HERE/launch.sh" --go --sha "$SHA"
eq "launch go: exits non-zero without START" "$([ "$RC" -ne 0 ] && echo failed || echo passed)" failed
eq "launch go: terminates the unconfirmed instance" "$(count '^ec2 terminate-instances')" 1
eq "launch go: the instance ends terminated" "$(cat "$STUB_DIR/inst")" terminated
eq "launch go: the security group is deleted again" "$(count '^ec2 delete-security-group')" 1
has "launch go: says it terminated" "$OUT" "terminating run"

# run-instances itself fails after the security group exists
reset runfail none "$START_CONSOLE"
run bash "$HERE/launch.sh" --go --sha "$SHA"
eq "launch go: run-instances failure exits non-zero" "$([ "$RC" -ne 0 ] && echo failed || echo passed)" failed
eq "launch go: the group made for a failed launch is deleted" "$(count '^ec2 delete-security-group')" 1

# minimal footprint: everything given, so no lookups, no new group, no dry runs
reset allowed none "$START_CONSOLE"
run bash "$HERE/launch.sh" --go --sha "$SHA" --ami ami-0123456789abcdef0 --subnet subnet-0123456789abcdef0 \
    --sg sg-0fedcba9876543210 --name my-box
eq "minimal launch: exits 0" "$RC" 0
eq "minimal launch: no ssm lookup" "$(count '^ssm ')" 0
eq "minimal launch: no describe-images" "$(count '^ec2 describe-images')" 0
eq "minimal launch: no vpc or subnet lookup" "$(( $(count '^ec2 describe-vpcs') + $(count '^ec2 describe-subnets') ))" 0
eq "minimal launch: no security group created" "$(count '^ec2 create-security-group')" 0
eq "minimal launch: no dry run at all" "$(count '--dry-run')" 0
eq "minimal launch: one real run-instances" "$(real_calls run-instances)" 1
RI=""
while IFS= read -r l; do [[ $l == "ec2 run-instances "* ]] && RI="$l"; done <"$STUB_DIR/calls.log"
has "minimal launch: uses the given group" "$RI" "--security-group-ids sg-0fedcba9876543210"
has "minimal launch: uses the given name" "$RI" "Key=Name,Value=my-box"
has "minimal launch: uses the given ami" "$RI" "--image-id ami-0123456789abcdef0"
run bash "$HERE/kill.sh" --run r1
eq "minimal launch: kill never deletes a group it did not make" "$(count '^ec2 delete-security-group')" 0
run bash "$HERE/launch.sh" --sha "$SHA" --name "bad name"
eq "launch: a Name tag with a space is refused" "$([ "$RC" -ne 0 ] && echo refused || echo accepted)" refused
reset allowed none "$START_CONSOLE"
run bash "$HERE/launch.sh" --go --sha "$SHA" --account 123456789012 --ami ami-0123456789abcdef0 --subnet subnet-0123456789abcdef0 \
    --sg sg-0fedcba9876543210 --name demo-x --tag project=demo --tag cost-center=a.b
eq "tag: extra tags launch fine" "$RC" 0
RI=""
while IFS= read -r l; do [[ $l == "ec2 run-instances "* ]] && RI="$l"; done <"$STUB_DIR/calls.log"
has "tag: the extra tag reaches the instance" "$RI" "{Key=project,Value=demo}"
has "tag: the second extra tag too" "$RI" "{Key=cost-center,Value=a.b}"
has "tag: the project tag is still there" "$RI" "Key=Project,Value=mojo-dllm-cpu-parity"
has "tag: the run tag is still there" "$RI" "Key=mojo-dllm-run,Value="
for bad in "Name=x" "Project=x" "mojo-dllm-run=x" "aws:x=y" "novalue" "k=v w" 'k=v}' "k=v,{Key=z"; do
    run bash "$HERE/launch.sh" --sha "$SHA" --tag "$bad"
    eq "tag: [$bad] is refused" "$([ "$RC" -ne 0 ] && echo refused || echo accepted)" refused
done
run bash "$HERE/launch.sh" --sha "$SHA" --tag a=1 --tag b=2 --tag c=3 --tag d=4 --tag e=5 --tag f=6
eq "tag: a sixth tag is refused" "$([ "$RC" -ne 0 ] && echo refused || echo accepted)" refused
run bash "$HERE/launch.sh" --sha "$SHA" --sg nope
eq "launch: a malformed --sg is refused" "$([ "$RC" -ne 0 ] && echo refused || echo accepted)" refused

# ---------------------------------------------------------------- 4b. launch hardening
reset allowed none "$START_CONSOLE"
run env -u EC2_ACCOUNT bash "$HERE/launch.sh" --go --sha "$SHA"
eq "account: --go without --account is refused" "$([ "$RC" -ne 0 ] && echo refused || echo launched)" refused
has "account: says what is needed" "$OUT" "--go needs --account"
eq "account: nothing was launched without --account" "$(real_calls run-instances)" 0
run bash "$HERE/launch.sh" --go --sha "$SHA" --account 999999999999
eq "account: a different account is refused" "$([ "$RC" -ne 0 ] && echo refused || echo launched)" refused
has "account: names both accounts" "$OUT" "999999999999, but these credentials are for 123456789012"
eq "account: the mismatch launched nothing" "$(real_calls run-instances)" 0
eq "account: the mismatch recorded nothing" "$([ -e "$EC2_STATE_DIR/account" ] && echo present || echo none)" none
run bash "$HERE/launch.sh" --sha "$SHA" --account 12345
eq "account: a short --account is refused" "$([ "$RC" -ne 0 ] && echo refused || echo accepted)" refused
run bash "$HERE/launch.sh" --go --sha "$SHA"
eq "account: the launch with the right account (from EC2_ACCOUNT) exits 0" "$RC" 0
eq "account: the launch records the account" "$(cat "$EC2_STATE_DIR/account" 2>/dev/null)" 123456789012
has "account: the run file carries it too" "$(cat "$EC2_STATE_DIR/r1.env" 2>/dev/null)" "ACCOUNT=123456789012"
printf '999999999999\n' >"$EC2_STATE_DIR/account"
: >"$STUB_DIR/calls.log"
run bash "$HERE/kill.sh" --run r1
eq "account: kill.sh refuses credentials of another account" "$([ "$RC" -ne 0 ] && echo refused || echo ran)" refused
has "account: kill.sh names the recorded account" "$OUT" "last launch was in 999999999999"
eq "account: kill.sh terminated nothing" "$(count '^ec2 terminate-instances')" 0
run bash "$HERE/results.sh" --run r1
eq "account: results.sh refuses credentials of another account" "$([ "$RC" -ne 0 ] && echo refused || echo ran)" refused
eq "account: results.sh read no console" "$(count '^ec2 get-console-output')" 0
printf '123456789012\n' >"$EC2_STATE_DIR/account"
run bash "$HERE/kill.sh" --run r1
eq "account: control, kill.sh works under the recorded account" "$RC" 0

# a stored session that ends before the cleanup window is refused (cleanup needs credentials at the end)
reset allowed none "$START_CONSOLE"
run bash -c "printf '123456\n' | bash '$HERE/session.sh'"
sed -i "s/^# expires_epoch=.*/# expires_epoch=$(($(date +%s) + 3600))/" "$EC2_STATE_DIR/session.env"
run bash "$HERE/launch.sh" --go --sha "$SHA"
eq "session: a session that ends before the cleanup window is refused" "$([ "$RC" -ne 0 ] && echo refused || echo launched)" refused
has "session: says why" "$OUT" "before the run's cleanup window"
eq "session: the short session launched nothing" "$(real_calls run-instances)" 0
sed -i "s/^# expires_epoch=.*/# expires_epoch=$(($(date +%s) + 20000))/" "$EC2_STATE_DIR/session.env"
run bash "$HERE/launch.sh" --go --sha "$SHA"
eq "session: control, a session that outlives the window launches" "$RC" 0

# a reused group with an inbound rule open to the internet is refused; a failed read is refused too
SGARGS=(--go --sha "$SHA" --ami ami-0123456789abcdef0 --subnet subnet-0123456789abcdef0 --sg sg-0fedcba9876543210)
OPEN4='[{"IpProtocol":"tcp","FromPort":22,"ToPort":22,"IpRanges":[{"CidrIp":"0.0.0.0/0"}],"Ipv6Ranges":[]}]'
OPEN6='[{"IpProtocol":"tcp","FromPort":22,"ToPort":22,"IpRanges":[],"Ipv6Ranges":[{"CidrIpv6":"::/0"}]}]'
CLOSED='[{"IpProtocol":"tcp","FromPort":443,"ToPort":443,"IpRanges":[{"CidrIp":"10.0.0.0/8"}],"Ipv6Ranges":[]}]'
reset allowed none "$START_CONSOLE"
printf '%s\n' "$OPEN4" >"$STUB_DIR/sgperms"
run bash "$HERE/launch.sh" "${SGARGS[@]}"
eq "sg check: an IPv4 open group is refused" "$([ "$RC" -ne 0 ] && echo refused || echo launched)" refused
has "sg check: says open to the internet" "$OUT" "open to the internet"
eq "sg check: the refused launch made no run-instances" "$(real_calls run-instances)" 0
printf '%s\n' "$OPEN6" >"$STUB_DIR/sgperms"
run bash "$HERE/launch.sh" "${SGARGS[@]}"
eq "sg check: an IPv6 open group is refused" "$([ "$RC" -ne 0 ] && echo refused || echo launched)" refused
printf 'FAIL\n' >"$STUB_DIR/sgperms"
run bash "$HERE/launch.sh" "${SGARGS[@]}"
eq "sg check: a group that cannot be read is refused" "$([ "$RC" -ne 0 ] && echo refused || echo launched)" refused
has "sg check: says it could not read the rules" "$OUT" "cannot read the inbound rules"
printf 'null\n' >"$STUB_DIR/sgperms"
run bash "$HERE/launch.sh" "${SGARGS[@]}"
eq "sg check: an answer that is not a rule list is refused" "$([ "$RC" -ne 0 ] && echo refused || echo launched)" refused
eq "sg check: no refusal launched anything" "$(real_calls run-instances)" 0
printf '%s\n' "$CLOSED" >"$STUB_DIR/sgperms"
run bash "$HERE/launch.sh" "${SGARGS[@]}"
eq "sg check: control, a group closed to the internet launches" "$RC" 0
reset allowed none "$START_CONSOLE"
printf '%s\n' "$OPEN4" >"$STUB_DIR/sgperms"
run bash "$HERE/launch.sh" "${SGARGS[@]}" --skip-sg-check
eq "sg check: --skip-sg-check accepts an open group" "$RC" 0
eq "sg check: --skip-sg-check reads no rules" "$(count 'IpPermissions')" 0

# values that reach the root shell of the instance are validated
for bad in 'EC2_GRACE_MINUTES=5;reboot' 'EC2_GRACE_MINUTES=300' 'EC2_DISK_GB=abc' 'EC2_DISK_GB=10' \
    "EC2_REPO_URL=https://x.invalid/y';reboot;'" 'EC2_REPO_URL=http://x.invalid/y' 'EC2_REGION=us-east-2;x'; do
    reset allowed none
    run env "$bad" bash "$HERE/launch.sh" --print-user-data --sha "$SHA"
    eq "validate: $bad is refused" "$([ "$RC" -ne 0 ] && echo refused || echo accepted)" refused
done
reset allowed none
run env EC2_GRACE_MINUTES=300 bash "$HERE/launch.sh" --print-user-data --sha "$SHA" --max-minutes 720
eq "validate: a grace period over 240 is refused" "$([ "$RC" -ne 0 ] && echo refused || echo accepted)" refused
run env EC2_GRACE_MINUTES=60 bash "$HERE/launch.sh" --print-user-data --sha "$SHA" --max-minutes 60
eq "validate: a grace period as long as the cap is refused" "$([ "$RC" -ne 0 ] && echo refused || echo accepted)" refused
run env EC2_GRACE_MINUTES=30 bash "$HERE/launch.sh" --print-user-data --sha "$SHA" --max-minutes 60
eq "validate: control, a grace period shorter than the cap prints" "$RC" 0

# the group dry run carries the tags of the real call
reset allowed none
run bash "$HERE/launch.sh" --sha "$SHA"
eq "launch dry: the group dry run carries the tags" "$(count '^ec2 create-security-group .*--dry-run .*ResourceType=security-group')" 1
run bash "$HERE/launch.sh" -h
has "launch: --help lists --account" "$OUT" "--account"
has "launch: --help lists the exit codes" "$OUT" "Exit: 0 launched"

# an unconfirmed launch is terminated by id even when kill.sh is not there
mkdir -p "$T/nokill"
cp "$HERE/common.sh" "$HERE/launch.sh" "$HERE/report.py" "$HERE/remote-run.sh" "$T/nokill/"
reset allowed none "boot noise only"
run bash "$T/nokill/launch.sh" --go --sha "$SHA"
eq "launch go: an unconfirmed launch is terminated by id without kill.sh" "$(count '^ec2 terminate-instances --instance-ids i-0aaaabbbbccccdddd')" 1
eq "launch go: and the instance ends terminated" "$(cat "$STUB_DIR/inst")" terminated

# ---------------------------------------------------------------- 5. kill
reset allowed running
run bash "$HERE/kill.sh" --run r1
eq "kill: exits 0 when the sweep is clean" "$RC" 0
eq "kill: terminated the live instance by id" "$(count '^ec2 terminate-instances --instance-ids i-0aaaabbbbccccdddd')" 1
has "kill: prints the empty sweep" "$OUT" "SWEEP: instances=[] volumes=[] groups=[]"
has "kill: prints account and region" "$OUT" "us-east-2"

reset allowed running
run bash "$HERE/kill.sh"
eq "kill: no target is a usage error" "$RC" 2
eq "kill: no target means no terminate" "$(count '^ec2 terminate-instances')" 0

reset allowed running
run bash "$HERE/kill.sh" --sweep-only --all
eq "kill sweep: positive control exits 1 while an instance is up" "$RC" 1
has "kill sweep: lists the live instance" "$OUT" "i-0aaaabbbbccccdddd"
eq "kill sweep: sweep-only terminates nothing" "$(count '^ec2 terminate-instances')" 0
reset allowed terminated
run bash "$HERE/kill.sh" --sweep-only --all
eq "kill sweep: exits 0 when nothing is left" "$RC" 0

reset stuck running
run bash "$HERE/kill.sh" --run r1
eq "kill: refuses to report success when terminate did nothing" "$RC" 1
has "kill: names the residue" "$OUT" "RESIDUE"

reset volleft terminated
run bash "$HERE/kill.sh" --run r1
eq "kill: a leftover tagged volume is residue" "$RC" 1

reset allowed terminated
printf 'sg-0123456789abcdef0\n' >"$STUB_DIR/groups"
run bash "$HERE/kill.sh" --run r1
eq "kill: deletes the tagged security group" "$(count '^ec2 delete-security-group --group-id sg-0123456789abcdef0')" 1
eq "kill: clean after deleting the group" "$RC" 0

# ---------------------------------------------------------------- 6. remote-run, dry, into the console contract
CONS="$T/console.out"
: >"$CONS"
run env DG_DRY=1 DG_CONSOLE="$CONS" DG_WORK="$T/work" DG_LOG="$T/run.log" DG_RUN_ID=r1 DG_SHA="$SHA" \
    DG_GRACE_MIN=0 DG_THREADS=2 DG_REPO_URL=https://example.invalid/x.git bash "$HERE/remote-run.sh"
eq "remote dry: exits 0" "$RC" 0
CT="$(cat "$CONS")"
has "remote dry: console has a BEGIN line" "$CT" "DGR ==== BEGIN r1 ===="
has "remote dry: console has an END line with n and sha256" "$CT" "sha256="
has "remote dry: STATUS complete" "$CT" "DGR STATUS: complete"
has "remote dry: reports the sha it ran" "$CT" "DGR sha: $SHA"

# the script's own guards, driven by sourcing it (DG_SOURCE_ONLY=1 loads the functions without running main)
RR="$HERE/remote-run.sh"
rrun() { # env assignments, then the command; the console, work dir and log are plain files under $T
    rm -rf "$T/rrwork" "$T/rr.console" "$T/rr.log" "$T/pwn"
    run env DG_NO_POWEROFF=1 DG_CONSOLE="$T/rr.console" DG_WORK="$T/rrwork" DG_LOG="$T/rr.log" DG_RUN_ID=r1 DG_SHA="$SHA" \
        DG_GRACE_MIN=0 DG_THREADS=2 "$@"
}
rrun DG_DRY=1 "DG_GRACE_MIN=a[\$(touch $T/pwn)]" bash "$RR"
eq "remote validate: a non-numeric grace period is refused" "$([ "$RC" -ne 0 ] && echo refused || echo ran)" refused
has "remote validate: says which variable" "$(cat "$T/rr.console")" "DGERR DG_GRACE_MIN is not a number"
eq "remote validate: the injected command did not run" "$([ -e "$T/pwn" ] && echo RAN || echo no)" no
rrun DG_DRY=1 'DG_RUN_ID=r1;reboot' bash "$RR"
eq "remote validate: an odd run id is refused" "$([ "$RC" -ne 0 ] && echo refused || echo ran)" refused
rrun DG_DRY=1 DG_SHA=abc bash "$RR"
eq "remote validate: a short sha is refused" "$([ "$RC" -ne 0 ] && echo refused || echo ran)" refused

rrun DG_SOURCE_ONLY=1 bash -c '. "$0"; res "x: 1"; exit 7' "$RR"
eq "remote exit trap: the early exit keeps its status" "$RC" 7
has "remote exit trap: an early exit prints a partial block" "$(cat "$T/rr.console")" "DGR FAIL: remote-run exited early (rc=7)"
has "remote exit trap: and powers off" "$(cat "$T/rr.log")" "would power off now"
rrun DG_SOURCE_ONLY=1 bash -c '. "$0"; finish complete; exit 0' "$RR"
eq "remote exit trap: a finished run prints one block, not two" "$(/usr/bin/grep -c 'BEGIN r1' "$T/rr.console")" 1

rrun DG_SOURCE_ONLY=1 DG_MAX_MIN=1 bash -c '. "$0"; step noop true; echo SURVIVED' "$RR"
eq "remote budget: an exhausted budget refuses a step" "$([ "$RC" -ne 0 ] && echo refused || echo ran)" refused
hasnt "remote budget: the run did not go on" "$OUT" SURVIVED
has "remote budget: says why" "$(cat "$T/rr.log")" "time budget exhausted before step noop"
rrun DG_SOURCE_ONLY=1 DG_MAX_MIN=240 bash -c '. "$0"; step noop true; echo SURVIVED' "$RR"
has "remote budget: control, a fresh budget runs the step" "$OUT" SURVIVED
rrun DG_SOURCE_ONLY=1 DG_MAX_MIN=29 DG_GRACE_MIN=30 DG_BUDGET_MARGIN=0 bash -c '. "$0"; echo "left=$(budget_left)"' "$RR"
has "remote budget: the grace period is reserved" "$OUT" "left=-"
T0=$SECONDS
rrun DG_SOURCE_ONLY=1 DG_MAX_MIN=4 DG_BUDGET_MARGIN=236 bash -c '. "$0"; step slow sleep 60; echo SURVIVED' "$RR"
eq "remote budget: a hung step is cut off, not waited for" "$([ $((SECONDS - T0)) -lt 40 ] && echo cut || echo "waited $((SECONDS - T0)) s")" cut
has "remote budget: the cut shows as a timeout" "$(cat "$T/rr.log")" "rc=124"
rrun DG_SOURCE_ONLY=1 DG_MAX_MIN=1 bash -c '. "$0"; mojo_pass /x/case0 unified; cat "$RES"' "$RR"
has "remote budget: a pass is skipped when no time is left" "$OUT" "SKIP: case0 unified (time budget exhausted"

# A stub uv: logs its arguments, writes the output and the receipt the way dg_candidate does, exits with STUB_UV_RC.
mkdir -p "$T/uvbin"
cat >"$T/uvbin/uv" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$STUB_UV_LOG"
d=""; v=""; prev=""
for a in "$@"; do
    [ "$prev" = bench/dg_candidate.py ] && d="$a"
    [ "$prev" = --variant ] && v="$a"
    prev="$a"
done
if [ -n "$d" ] && [ "${STUB_UV_WRITE:-1}" = 1 ]; then
    echo x >"$d/$v.mojo.f32"
    echo '{}' >"$d/$v.mojo.receipt.json"
fi
case "$*" in
    *"--phase compare"*)
        case "${STUB_COMPARE:-ok}" in
            ok) mkdir -p bench/parity; printf '{"logits": []}\n' >bench/parity/2026-12-01-diffusion-gemma-x.json
                echo "logits {...}"; echo "wrote bench/parity/2026-12-01-diffusion-gemma-x.json" ;;
            big) mkdir -p bench/parity; head -c 40000 /dev/urandom >bench/parity/2026-12-01-diffusion-gemma-x.json
                 echo "wrote bench/parity/2026-12-01-diffusion-gemma-x.json" ;;
            refuse) echo "outside the measured DiffusionGemma fixed-input bound:"; echo "  'Explain' unified: max_rel_rms 0.4 above 0.1"; exit 1 ;;
            nofile) echo "logits {...}" ;;
        esac ;;
esac
exit "${STUB_UV_RC:-0}"
EOF
chmod +x "$T/uvbin/uv"
rpass() { # variant, then env assignments
    local v="$1"
    shift
    rm -rf "$T/rrwork" "$T/rr.console" "$T/rr.log" "$T/uv.log"
    mkdir -p "$T/rrwork/case0"
    run env DG_SOURCE_ONLY=1 DG_NO_POWEROFF=1 DG_CONSOLE="$T/rr.console" DG_WORK="$T/rrwork" DG_LOG="$T/rr.log" DG_RUN_ID=r1 \
        DG_SHA="$SHA" DG_UV="$T/uvbin/uv" STUB_UV_LOG="$T/uv.log" DG_GRACE_MIN=0 DG_THREADS=2 DG_MAX_MIN=240 "$@" \
        bash -c '. "$0"; REV=abc123456789; mojo_pass "$DG_WORK/case0" '"$v"'; cat "$RES"' "$RR"
}
rpass unified
has "remote pass: a good pass is reported" "$OUT" "case0 unified: rc=0"
hasnt "remote pass: and is not a failure" "$OUT" "FAIL"
UVL="$(cat "$T/uv.log")"
has "remote pass: goes through dg_candidate" "$UVL" "bench/dg_candidate.py"
has "remote pass: names the build it runs" "$UVL" "--candidate-revision abc123456789"
has "remote pass: names the variant" "$UVL" "--variant unified"
has "remote pass: hands the binary its thread count" "$UVL" "--threads 2"
has "remote pass: the path comes from the variant" "$UVL" "--path {path}"
hasnt "remote pass: a plain variant takes no previous logits" "$UVL" "--prev"
rpass unified-sc
has "remote pass: a self-conditioned variant passes the previous logits" "$(cat "$T/uv.log")" "--prev {prev} --prev-temp-inv {prev_temp_inv}"
rpass unified STUB_UV_WRITE=0
has "remote pass: exit 0 without a receipt is a failure" "$OUT" "FAIL: case0 unified wrote no receipt"
rpass unified STUB_UV_RC=3
has "remote pass: a failing pass is a failure" "$OUT" "FAIL: case0 unified rc=3"
eq "remote pass: a failing pass leaves no output behind" "$([ -e "$T/rrwork/case0/unified.mojo.f32" ] && echo left || echo gone)" gone
eq "remote pass: nor a receipt" "$([ -e "$T/rrwork/case0/unified.mojo.receipt.json" ] && echo left || echo gone)" gone

# The exact command line of a pass, run through the REAL bench/dg_candidate.py against a fake binary and a tiny case. The
# binary refuses a command line that lacks a flag the real mojo-dllm needs, so a wrong placeholder fails here, not on AWS.
REAL_REPO="${DG_REAL_REPO:-$(cd "$HERE/../.." && pwd)}"
eq "dg_candidate contract: the real bench/dg_candidate.py is there to run against" "$([ -f "$REAL_REPO/bench/dg_candidate.py" ] && echo present || echo missing)" present
if [ -f "$REAL_REPO/bench/dg_candidate.py" ]; then
    rm -rf "$T/rrwork" "$T/rr.console" "$T/rr.log"
    FR="$T/rrwork/repo"
    CD="$FR/build/dg-parity/diffusiongemma-26B-A4B-it-Q4_K_M/case0"
    mkdir -p "$FR/build" "$CD" "$T/rrwork/models"
    ln -s "$REAL_REPO/bench" "$FR/bench"
    printf 'tiny model\n' >"$T/rrwork/models/diffusiongemma-26B-A4B-it-Q4_K_M.gguf"
    head -c 128 /dev/zero >"$CD/unified.ref.f32"
    python3 -I - "$T/rrwork/models/diffusiongemma-26B-A4B-it-Q4_K_M.gguf" "$CD/case.json" <<'PY'
import json, os, sys
st = os.stat(sys.argv[1])
meta = dict(prompt="p", prompt_tokens=[1, 2, 3], canvas_tokens=[10, 11, 12, 13], canvas_seed=66, n_vocab=8, canvas_length=4,
            final_logit_softcapping="30.000000", prev_file="unified.ref.f32", prev_temp_inv=1.25,
            model="diffusiongemma-26B-A4B-it-Q4_K_M.gguf", model_sha256="0" * 64, llama_cpp_commit="1" * 40,
            model_bytes=st.st_size, model_mtime_ns=st.st_mtime_ns, model_path=os.path.realpath(sys.argv[1]))
json.dump(meta, open(sys.argv[2], "w"))
PY
    cat >"$FR/build/mojo-dllm" <<'EOF'
#!/bin/sh
# Stands in for mojo-dllm logits: exits non-zero unless the command line has what the real binary needs.
[ "$1" = logits ] || exit 11
out=""; path=""; prev=""; prevtemp=""; tokens=""; rows=""; threads=""; model=""; last=""
for a in "$@"; do
    case "$last" in
        --out) out="$a" ;; --path) path="$a" ;; --prev) prev="$a" ;; --prev-temp-inv) prevtemp="$a" ;;
        --tokens) tokens="$a" ;; --rows) rows="$a" ;; --threads) threads="$a" ;; --model) model="$a" ;;
    esac
    last="$a"
done
[ "$tokens" = "1,2,3,10,11,12,13" ] || exit 12
[ "$rows" = "3,4,5,6" ] || exit 13
[ "$threads" = 2 ] || exit 14
[ -f "$model" ] || exit 15
case "$path" in unified | cached) ;; *) exit 16 ;; esac
case "$VARIANT_UNDER_TEST" in
    *-sc) [ -f "$prev" ] && [ "$prevtemp" = 1.25 ] || exit 17 ;;
    *) [ -z "$prev" ] || exit 18 ;;
esac
case "$VARIANT_UNDER_TEST" in cached*) [ "$path" = cached ] || exit 19 ;; *) [ "$path" = unified ] || exit 20 ;; esac
head -c 128 /dev/zero >"$out"
EOF
    chmod +x "$FR/build/mojo-dllm"
    cat >"$T/uvbin/realuv" <<'EOF'
#!/bin/sh
shift 5
exec python3 "$@"
EOF
    chmod +x "$T/uvbin/realuv"
    for v in unified cached unified-sc cached-sc; do
        run env DG_SOURCE_ONLY=1 DG_NO_POWEROFF=1 DG_CONSOLE="$T/rr.console" DG_WORK="$T/rrwork" DG_LOG="$T/rr.log" DG_RUN_ID=r1 \
            DG_SHA="$SHA" DG_UV="$T/uvbin/realuv" VARIANT_UNDER_TEST="$v" DG_GRACE_MIN=0 DG_THREADS=2 DG_MAX_MIN=240 \
            bash -c '. "$0"; cd "$REPO"; REV=abc123456789; mojo_pass "$OUT/case0" '"$v"'; cat "$RES"' "$RR"
        has "dg_candidate contract: $v runs with the real wrapper" "$OUT" "case0 $v: rc=0"
        hasnt "dg_candidate contract: $v is not a failure" "$OUT" "FAIL"
        eq "dg_candidate contract: $v left a receipt" "$([ -s "$CD/$v.mojo.receipt.json" ] && echo yes || echo no)" yes
    done
fi

# phase_compare and the evidence file
rcomp() { # STUB_COMPARE mode, then extra env
    local mode="$1"
    shift
    rm -rf "$T/rrwork" "$T/rr.console" "$T/rr.log" "$T/uv.log"
    mkdir -p "$T/rrwork/repo"
    run env DG_SOURCE_ONLY=1 DG_NO_POWEROFF=1 DG_CONSOLE="$T/rr.console" DG_WORK="$T/rrwork" DG_LOG="$T/rr.log" DG_RUN_ID=r1 \
        DG_SHA="$SHA" DG_UV="$T/uvbin/uv" STUB_UV_LOG="$T/uv.log" STUB_COMPARE="$mode" DG_GRACE_MIN=0 DG_THREADS=2 DG_MAX_MIN=240 "$@" \
        bash -c '. "$0"; cd "$REPO"; phase_compare; echo "FAILED=$FAILED"; cat "$RES"' "$RR"
}
rcomp ok
has "compare: an accepted comparison is reported" "$OUT" "compare: ok, wrote bench/parity/2026-12-01-diffusion-gemma-x.json"
has "compare: asks for the compare phase of the diffusion-gemma arch" "$(cat "$T/uv.log")" "bench/parity.py --arch diffusion-gemma --phase compare --model"
has "compare: announces the evidence file with its sha256" "$OUT" "evidence: 2026-12-01-diffusion-gemma-x.json bytes=15 sha256="
has "compare: ships the evidence lines" "$OUT" "EV "
has "compare: an accepted comparison is not a failure" "$OUT" "FAILED=0"
printf '%s\n' "$OUT" | sed -n '/^evidence:/,$p' >"$T/ev.txt"
rm -rf "$T/evout"
run python3 -I "$HERE/extract-evidence.py" "$T/ev.txt" "$T/evout"
eq "evidence: restores the file" "$RC" 0
eq "evidence: byte for byte" "$(cmp -s "$T/evout/2026-12-01-diffusion-gemma-x.json" "$T/rrwork/repo/bench/parity/2026-12-01-diffusion-gemma-x.json" && echo same || echo different)" same
sed 's/^EV \(.\)/EV A\1/' "$T/ev.txt" >"$T/ev-bad.txt"
run python3 -I "$HERE/extract-evidence.py" "$T/ev-bad.txt" "$T/evout2"
eq "evidence: a damaged copy is refused" "$RC" 1
eq "evidence: and nothing is written for it" "$([ -e "$T/evout2" ] && echo written || echo none)" none
printf 'STATUS: complete\n' >"$T/ev-none.txt"
run python3 -I "$HERE/extract-evidence.py" "$T/ev-none.txt" "$T/evout3"
eq "evidence: a result without the file exits 3" "$RC" 3
rcomp big
has "compare: a file too big for the console is announced, not shipped" "$OUT" "not shipped"
hasnt "compare: and no evidence lines follow" "$OUT" "EV "
rcomp refuse
has "compare: a refusal is reported with its exit code" "$OUT" "compare: refused (rc=1)"
has "compare: and with the reason" "$OUT" "compare: outside the measured DiffusionGemma fixed-input bound"
has "compare: a refusal is a result, not a failed run" "$OUT" "FAILED=0"
rcomp nofile
has "compare: exit 0 without a file is a failure" "$OUT" "compare: exit 0 but no evidence file was written"
has "compare: and marks the run" "$OUT" "FAILED=1"
rm -rf "$T/rrwork" "$T/rr.console" "$T/uv.log"
mkdir -p "$T/rrwork/repo"
run env DG_SOURCE_ONLY=1 DG_NO_POWEROFF=1 DG_CONSOLE="$T/rr.console" DG_WORK="$T/rrwork" DG_LOG="$T/rr.log" DG_RUN_ID=r1 DG_SHA="$SHA" \
    DG_UV="$T/uvbin/uv" STUB_UV_LOG="$T/uv.log" DG_GRACE_MIN=0 DG_THREADS=2 DG_MAX_MIN=240 \
    bash -c '. "$0"; cd "$REPO"; FAILED=1; phase_compare; cat "$RES"' "$RR"
has "compare: not run after a failed pass" "$OUT" "compare: not run, an earlier step failed or was skipped"
eq "compare: and the comparison command never ran" "$([ -s "$T/uv.log" ] && echo ran || echo never)" never

# phase_mojo: four variants per case, a running block after each case
rm -rf "$T/rrwork" "$T/rr.console" "$T/rr.log" "$T/uv.log"
MC="$T/rrwork/repo/build/dg-parity/diffusiongemma-26B-A4B-it-Q4_K_M"
mkdir -p "$MC/case0" "$MC/case1"
echo '{}' >"$MC/case0/case.json"
echo '{}' >"$MC/case1/case.json"
run env DG_SOURCE_ONLY=1 DG_NO_POWEROFF=1 DG_CONSOLE="$T/rr.console" DG_WORK="$T/rrwork" DG_LOG="$T/rr.log" DG_RUN_ID=r1 DG_SHA="$SHA" \
    DG_UV="$T/uvbin/uv" STUB_UV_LOG="$T/uv.log" DG_GRACE_MIN=0 DG_THREADS=2 DG_MAX_MIN=240 \
    bash -c '. "$0"; cd "$REPO"; REV=abc123456789; phase_mojo; DONE=1; echo "FAILED=$FAILED"' "$RR"
eq "remote mojo: four variants for each of two cases" "$(/usr/bin/grep -c -e '--variant' "$T/uv.log")" 8
has "remote mojo: a clean run is not marked failed" "$OUT" "FAILED=0"
has "remote mojo: a block after each case says running" "$(cat "$T/rr.console")" "DGR STATUS: running"
hasnt "remote mojo: and none says partial before the end" "$(cat "$T/rr.console")" "STATUS: partial"
eq "remote mojo: one running block per case" "$(/usr/bin/grep -c 'DGR STATUS: running' "$T/rr.console")" 2

# the build stamp: the binary must come from the sha the run was asked for
mkdir -p "$T/stampbin"
printf '#!/bin/sh\necho "mojo-dllm 0.3.0"\necho "commit: %s"\n' "${SHA:0:12}" >"$T/stampbin/good"
printf '#!/bin/sh\necho "mojo-dllm 0.3.0"\necho "commit: %s-dirty"\n' "${SHA:0:12}" >"$T/stampbin/dirty"
printf '#!/bin/sh\necho "mojo-dllm 0.3.0"\necho "commit: 000000000000"\n' >"$T/stampbin/other"
chmod +x "$T/stampbin/good" "$T/stampbin/dirty" "$T/stampbin/other"
for kind in good dirty other; do
    rrun DG_SOURCE_ONLY=1 STAMP="$T/stampbin/$kind" bash -c '. "$0"; mkdir -p "$DG_WORK/s/build"; cp "$STAMP" "$DG_WORK/s/build/mojo-dllm"; cd "$DG_WORK/s"; check_stamp; echo "SURVIVED rev=$REV"' "$RR"
    if [ "$kind" = good ]; then
        has "stamp: a binary built from the asked sha runs on" "$OUT" "SURVIVED rev=${SHA:0:12}"
    else
        hasnt "stamp: a $kind binary ends the run" "$OUT" SURVIVED
        has "stamp: and says what it found" "$(cat "$T/rr.log")" "expected ${SHA:0:12}"
    fi
done

# the order of the protocol: download beside the build, passes, then the comparison
rrun DG_SOURCE_ONLY=1 ORDER="$T/order.txt" bash -c '. "$0"; : >"$ORDER"
    for f in dl_start phase_pkgs phase_clone phase_build phase_model phase_reference phase_mojo phase_compare; do
        eval "$f() { echo $f >>\"\$ORDER\"; }"
    done
    finish() { echo "finish $1" >>"$ORDER"; }
    main' "$RR"
eq "remote main: the phases run in protocol order" "$(tr '\n' ' ' <"$T/order.txt")" "dl_start phase_pkgs phase_clone phase_build phase_model phase_reference phase_mojo phase_compare finish complete "

# the model identity: the measured bound pins the Hugging Face revision and LFS oid, so the guest downloads that revision and
# hands the reference phase a provenance file (without it parity.py records a sha256 identity and compare refuses on every chip)
rrun DG_SOURCE_ONLY=1 bash -c '. "$0"; echo "$MODEL_URL"' "$RR"
has "provenance: the model comes from the pinned revision" "$OUT" "/resolve/f4183a2c7a354128d02545752303c4354d165bf0/"
hasnt "provenance: and not from a moving branch" "$OUT" "/resolve/main/"
rrun DG_SOURCE_ONLY=1 bash -c '. "$0"; write_provenance; cat "$PROVENANCE"' "$RR"
eq "provenance: the file carries what parity.py reads" "$(python3 -I -c 'import json,sys; d=json.loads(sys.stdin.read()); print(sorted(d), d["repository"], d["revision"], d["filename"], d["declared_hf_lfs_oid"], d["verified_bytes"])' <<<"$OUT" 2>&1)" "['declared_hf_lfs_oid', 'filename', 'repository', 'revision', 'verified_bytes'] unsloth/diffusiongemma-26B-A4B-it-GGUF f4183a2c7a354128d02545752303c4354d165bf0 diffusiongemma-26B-A4B-it-Q4_K_M.gguf 24523b6c833c9ce9f5f34f9b333ab1517d73d6f1e76a103645353114c8028bc5 16806810208"
rm -rf "$T/rrwork" "$T/rr.console" "$T/rr.log" "$T/uv.log"
mkdir -p "$T/rrwork/repo"
run env DG_SOURCE_ONLY=1 DG_NO_POWEROFF=1 DG_CONSOLE="$T/rr.console" DG_WORK="$T/rrwork" DG_LOG="$T/rr.log" DG_RUN_ID=r1 DG_SHA="$SHA" \
    DG_UV="$T/uvbin/uv" STUB_UV_LOG="$T/uv.log" DG_GRACE_MIN=0 DG_THREADS=2 DG_MAX_MIN=240 \
    bash -c '. "$0"; cd "$REPO"; phase_reference; DONE=1' "$RR"
has "provenance: the reference phase is given the provenance file" "$(cat "$T/uv.log")" "--model-provenance $T/rrwork/models/diffusiongemma-26B-A4B-it-Q4_K_M.provenance.json"
eq "provenance: and the reference phase writes it first" "$([ -s "$T/rrwork/models/diffusiongemma-26B-A4B-it-Q4_K_M.provenance.json" ] && echo written || echo missing)" written

# the model download beside the build
rrun DG_SOURCE_ONLY=1 bash -c '. "$0"; (exit 0) & DL_PID=$!; DL_STATE=running; sleep 0.3; dl_poll; echo "state=$DL_STATE"' "$RR"
has "download: a finished download is noticed before the next step" "$OUT" "state=finished"
rrun DG_SOURCE_ONLY=1 bash -c '. "$0"; (exit 5) & DL_PID=$!; DL_STATE=running; sleep 0.3; dl_poll; echo SURVIVED' "$RR"
eq "download: a failed download ends the run at the next step" "$([ "$RC" -ne 0 ] && echo ended || echo went-on)" ended
hasnt "download: the run did not go on" "$OUT" SURVIVED
has "download: says what failed" "$(cat "$T/rr.log")" "model download failed (rc=5"
rrun DG_SOURCE_ONLY=1 bash -c '. "$0"; sleep 5 & DL_PID=$!; DL_STATE=running; dl_poll; echo "state=$DL_STATE"; kill "$DL_PID"' "$RR"
has "download: a running download is left alone" "$OUT" "state=running"
mkdir -p "$T/fakecurl"
printf '#!/bin/sh\necho started >>"$CURLLOG"\nsleep 1\n' >"$T/fakecurl/curl"
chmod +x "$T/fakecurl/curl"
: >"$T/curl.log"
rrun DG_SOURCE_ONLY=1 DG_DRY=0 CURLLOG="$T/curl.log" PATH="$T/fakecurl:$PATH" bash -c '. "$0"; dl_start; dl_start; sleep 0.4; echo "state=$DL_STATE"; kill "$DL_PID"' "$RR"
has "download: dl_start begins the download" "$OUT" "state=running"
eq "download: called twice (before and after apt) it starts one download, not two" "$(wc -l <"$T/curl.log")" 1
# the console as AWS returns it: CRLF line ends and kernel noise around the block
{ printf 'kernel: boot\r\n'; sed 's/$/\r/' "$CONS"; printf '[  12.3] kernel: late noise\r\n'; } >"$T/console.crlf"
reset allowed running "$(cat "$T/console.crlf")"
run bash "$HERE/results.sh" --run r1
eq "results: exit 0 for a verified complete block" "$RC" 0
has "results: prints the body" "$OUT" "STATUS: complete"
hasnt "results: strips the DGR prefix" "$OUT" "DGR "
eq "results: saved the verified text" "$([ -s "$EC2_STATE_DIR/r1.result.txt" ] && echo yes || echo no)" yes

# past the run's time cap: warn that the console of an ended instance is not kept for long
reset allowed running "$(cat "$T/console.crlf")"
printf 'RUN_ID=r1\nINSTANCE_ID=i-0aaaabbbbccccdddd\nDEADLINE_EPOCH=1\n' >"$EC2_STATE_DIR/r1.env"
run bash "$HERE/results.sh" --run r1
has "results: warns once the time cap has passed" "$OUT" "the time cap of run r1 passed"
printf 'RUN_ID=r1\nINSTANCE_ID=i-0aaaabbbbccccdddd\nDEADLINE_EPOCH=%s\n' "$(($(date +%s) + 3600))" >"$EC2_STATE_DIR/r1.env"
run bash "$HERE/results.sh" --run r1
hasnt "results: no warning before the time cap" "$OUT" "the time cap of run"

# corrupt the last copy only: the earlier intact copy must win
{ cat "$CONS"; sed 's/STATUS: complete/STATUS: complete (edited)/' "$CONS"; } >"$T/two.txt"
run bash "$HERE/results.sh" --run r1 --console-file "$T/two.txt"
eq "results: an intact earlier copy beats a corrupted last one" "$RC" 0
hasnt "results: the edited text is not returned" "$OUT" "(edited)"

# every copy corrupted
sed 's/STATUS: complete/STATUS: complete (edited)/' "$CONS" >"$T/bad.txt"
run bash "$HERE/results.sh" --run r1 --console-file "$T/bad.txt"
eq "results: exit 3 when no copy verifies" "$RC" 3

printf 'boot noise\nDGRUN START r1\n' >"$T/none.txt"
run bash "$HERE/results.sh" --run r1 --console-file "$T/none.txt"
eq "results: exit 3 when there is no block yet" "$RC" 3

# a block from another run id is not this run's
run bash "$HERE/results.sh" --run other --console-file "$CONS"
eq "results: exit 3 for a different run id" "$RC" 3

# a partial block verifies but exits 4
{ printf 'DGR ==== BEGIN r1 ====\n'; printf 'DGR STATUS: partial\nDGR sha: %s\n' "$SHA"; } >"$T/p.body"
body="$(printf 'STATUS: partial\nsha: %s\n' "$SHA")"
sum="$(printf '%s\n' "$body" | sha256sum | cut -d' ' -f1)"
{ cat "$T/p.body"; printf 'DGR ==== END r1 n=2 sha256=%s ====\n' "$sum"; } >"$T/partial.txt"
run bash "$HERE/results.sh" --run r1 --console-file "$T/partial.txt"
eq "results: exit 4 for a verified partial block" "$RC" 4

# ---------------------------------------------------------------- 7b. session.sh and the stored session
reset allowed running
run bash -c "printf '123456\n' | bash '$HERE/session.sh'"
eq "session: exit 0" "$RC" 0
SF="$EC2_STATE_DIR/session.env"
eq "session: the file exists" "$([ -s "$SF" ] && echo yes || echo no)" yes
eq "session: the file is mode 600" "$(stat -c %a "$SF" 2>/dev/null)" 600
has "session: the file holds an expiry" "$(cat "$SF")" "# expires_epoch="
has "session: the file holds the credentials (positive control)" "$(cat "$SF")" "stubsecretvalue"
hasnt "session: the screen never shows the secret" "$OUT" "stubsecretvalue"
hasnt "session: the screen never shows the token" "$OUT" "stubtokenvalue"
has "session: says when it expires" "$OUT" "expires"
: >"$STUB_DIR/calls.log"
run bash "$HERE/kill.sh" --sweep-only --all
has "session: the next script uses the stored credentials" "$(cat "$STUB_DIR/calls.log")" "[key=AKIASTUB]"
sed -i 's/^# expires_epoch=.*/# expires_epoch=1/' "$SF"
: >"$STUB_DIR/calls.log"
run bash "$HERE/kill.sh" --sweep-only --all
hasnt "session: an expired session is not used" "$(cat "$STUB_DIR/calls.log")" "[key=AKIASTUB]"
has "session: an expired session is announced" "$OUT" "has expired"
run bash "$HERE/session.sh" --revoke
eq "session: --revoke removes the file" "$([ -e "$SF" ] && echo present || echo gone)" gone

reset noname none
run bash -c "printf '123456\n' | bash '$HERE/session.sh'"
eq "session: finds the MFA device only when it names the user (AccessDenied without --user-name)" "$RC" 0
has "session: asks list-mfa-devices for the caller's own name" "$(cat "$STUB_DIR/calls.log")" "--user-name stub-user"
run bash "$HERE/session.sh" --revoke

reset allowed running
run bash -c "printf '123456\n' | bash '$HERE/session.sh' --role-profile role-a --hours 3"
eq "session role: exit 0" "$RC" 0
has "session role: assumed the role" "$(cat "$STUB_DIR/calls.log")" "assume-role"
has "session role: asks for the MFA token on the assume" "$(cat "$STUB_DIR/calls.log")" "--token-code 123456"
reset allowed running
run bash -c "printf 'abc\n' | bash '$HERE/session.sh'"
eq "session: a bad MFA code is a usage error" "$RC" 2
eq "session: a bad code stores nothing" "$([ -e "$EC2_STATE_DIR/session.env" ] && echo present || echo none)" none
run bash "$HERE/session.sh" --hours 99
eq "session: 99 hours is refused" "$RC" 2

# ---------------------------------------------------------------- 8. the policy covers what the scripts call
POLICY_CHECK="$(python3 -I - "$HERE" <<'PY'
import fnmatch, json, pathlib, re, sys
here = pathlib.Path(sys.argv[1])
pol = json.loads((here / "iam-policy.json").read_text())
actions = []
for st in pol["Statement"]:
    a = st["Action"]
    actions += [a] if isinstance(a, str) else a
used = set()
for name in ("launch.sh", "kill.sh", "results.sh", "common.sh"):
    for m in re.finditer(r"\bec2 ([a-z][a-z-]+)", (here / name).read_text()):
        used.add(m.group(1))
used -= {"wait", "tags"}
pricing = set()
for name in ("launch.sh", "common.sh"):
    for m in re.finditer(r"\bpricing ([a-z][a-z-]+)", (here / name).read_text()):
        pricing.add(m.group(1))
missing = []
for svc, subs in (("ec2:", used), ("pricing:", pricing)):
    for sub in sorted(subs):
        act = svc + "".join(p.capitalize() for p in sub.split("-"))
        if not any(fnmatch.fnmatchcase(act, pat) for pat in actions):
            missing.append(act)
print("ok" if not missing else "missing " + ",".join(missing))
print(len(used))
print(len(pricing))
PY
)"
eq "policy: covers every ec2 and pricing call in the scripts" "$(sed -n 1p <<<"$POLICY_CHECK")" ok
eq "policy: the check saw the pricing call" "$(sed -n 3p <<<"$POLICY_CHECK")" 1
eq "policy: the check saw at least 8 distinct calls" "$([ "$(sed -n 2p <<<"$POLICY_CHECK")" -ge 8 ] && echo yes || echo no)" yes
eq "policy: the group creation is tag-scoped" "$(python3 -I -c '
import json, sys
st = json.load(open(sys.argv[1]))["Statement"]
g = [x for x in st if x["Action"] == "ec2:CreateSecurityGroup" and str(x["Resource"]).endswith("security-group/*")]
ok = len(g) == 1 and "aws:RequestTag/Project" in g[0]["Condition"].get("StringEquals", {})
print("yes" if ok and "StringEqualsIfExists" not in json.dumps(st) else "no")' "$HERE/iam-policy.json" 2>&1)" yes
eq "policy: valid JSON with a Statement list" "$(python3 -I -c 'import json,sys; print(type(json.load(open(sys.argv[1]))["Statement"]).__name__)' "$HERE/iam-policy.json" 2>&1)" list

# ---------------------------------------------------------------- 8b. guards that must not fail open
reset listfail running
run bash "$HERE/kill.sh" --run r1
eq "kill: exits 1 when AWS cannot list instances" "$RC" 1
eq "kill: a failed listing terminates nothing" "$(count '^ec2 terminate-instances')" 0
reset listfail none "$START_CONSOLE"
run bash "$HERE/launch.sh" --go --sha "$SHA"
eq "launch go: refuses when it cannot list live instances" "$([ "$RC" -ne 0 ] && echo refused || echo launched)" refused
eq "launch go: a failed listing launches nothing" "$(real_calls run-instances)" 0
reset inconclusive none
run bash "$HERE/launch.sh" --sha "$SHA"
eq "launch dry: exit 3 when the dry run proves nothing" "$RC" 3
has "launch dry: calls it INCONCLUSIVE" "$OUT" "RunInstances dry run: INCONCLUSIVE"
# a block whose line count disagrees with its END line is not a block, even with a matching sha
body2="$(printf 'STATUS: complete\nx: 1\n')"
sum2="$(printf '%s\n' "$body2" | sha256sum | cut -d' ' -f1)"
{ printf 'DGR ==== BEGIN r1 ====\nDGR STATUS: complete\nDGR x: 1\n'; printf 'DGR ==== END r1 n=3 sha256=%s ====\n' "$sum2"; } >"$T/n.txt"
run bash "$HERE/results.sh" --run r1 --console-file "$T/n.txt"
eq "results: exit 3 when n disagrees with the body" "$RC" 3
{ printf 'DGR ==== BEGIN r1 ====\nDGR STATUS: complete\nDGR x: 1\n'; printf 'DGR ==== END r1 n=2 sha256=%s ====\n' "$sum2"; } >"$T/n2.txt"
run bash "$HERE/results.sh" --run r1 --console-file "$T/n2.txt"
eq "results: control, the same block with the right n verifies" "$RC" 0

# two intact copies: the newest one wins (a late block replaces an early partial one)
mkblock() { # <run> <body line>...
    local run="$1" sum
    shift
    sum="$(printf '%s\n' "$@" | sha256sum | cut -d' ' -f1)"
    printf 'DGR ==== BEGIN %s ====\n' "$run"
    printf 'DGR %s\n' "$@"
    printf 'DGR ==== END %s n=%s sha256=%s ====\n' "$run" "$#" "$sum"
}
{ mkblock r1 'STATUS: partial' 'x: 1'; printf 'noise between copies\n'; mkblock r1 'STATUS: complete' 'x: 2'; } >"$T/new.txt"
run bash "$HERE/results.sh" --run r1 --console-file "$T/new.txt"
eq "results: the newest verified copy wins (exit 0, complete)" "$RC" 0
has "results: the newest verified copy wins (its text)" "$OUT" "x: 2"
hasnt "results: the older copy is not mixed in" "$OUT" "x: 1"

# ---------------------------------------------------------------- 5b. results: running blocks, and harvest.sh
reset allowed running "$(mkblock r1 'STATUS: running' 'case0 unified: rc=0')"
run bash "$HERE/results.sh" --run r1
eq "results: a block that says running exits 4" "$RC" 4
has "results: and says the run is still in progress" "$OUT" "still in progress"
reset allowed running "$(mkblock r1 'STATUS: partial' 'FAIL: x')"
T0=$SECONDS
run env RESULT_POLL_SECONDS=8 bash "$HERE/results.sh" --run r1 --wait 16
eq "results: a final partial block ends the wait at once" "$([ $((SECONDS - T0)) -lt 6 ] && echo at-once || echo "waited $((SECONDS - T0)) s")" at-once
eq "results: and exits 4" "$RC" 4
reset allowed running "$(mkblock r1 'STATUS: running' 'case0 unified: rc=0')"
T0=$SECONDS
run env RESULT_POLL_SECONDS=1 bash "$HERE/results.sh" --run r1 --wait 3
eq "results: a running block does not end the wait" "$([ $((SECONDS - T0)) -ge 3 ] && echo waited || echo "stopped after $((SECONDS - T0)) s")" waited

mapfile -t EVL <"$T/ev.txt"
hreset() { # console text, deadline epoch
    reset allowed running "$1"
    printf 'RUN_ID=r1\nINSTANCE_ID=i-0aaaabbbbccccdddd\nDEADLINE_EPOCH=%s\nLAUNCH_EPOCH=%s\n' "$2" "$(($(date +%s) - 600))" >"$EC2_STATE_DIR/r1.env"
}
hreset "$(printf 'boot\n'; mkblock r1 'STATUS: complete' 'x: 1' "${EVL[@]}")" "$(($(date +%s) + 3600))"
run env EC2_PRICE_PER_HOUR=0.8 HARVEST_POLL_SECONDS=1 bash "$HERE/harvest.sh" --run r1 --wait 10
eq "harvest: a complete result and a clean sweep exit 0" "$RC" 0
eq "harvest: terminated the instance" "$(count '^ec2 terminate-instances')" 1
has "harvest: prints the sweep" "$OUT" "SWEEP: instances=[] volumes=[] groups=[]"
eq "harvest: restored the evidence byte for byte" "$(cmp -s "$EC2_STATE_DIR/r1.evidence/2026-12-01-diffusion-gemma-x.json" "$T/evout/2026-12-01-diffusion-gemma-x.json" && echo same || echo different)" same
has "harvest: says how long the run took and what it cost" "$OUT" "min since launch"
hreset "$(mkblock r1 'STATUS: partial' 'FAIL: x')" "$(($(date +%s) + 3600))"
run env HARVEST_POLL_SECONDS=1 bash "$HERE/harvest.sh" --run r1 --wait 10
eq "harvest: a partial result exits 1" "$RC" 1
eq "harvest: but still terminates the instance" "$(count '^ec2 terminate-instances')" 1
hreset "$(mkblock r1 'STATUS: running' 'case0 unified: rc=0')" "$(($(date +%s) + 3600))"
run env HARVEST_POLL_SECONDS=1 bash "$HERE/harvest.sh" --run r1 --wait 2
eq "harvest: a run that is still going exits 1" "$RC" 1
eq "harvest: and is NOT terminated" "$(count '^ec2 terminate-instances')" 0
has "harvest: says so" "$OUT" "NOT terminated"
hreset "boot noise only" "$(($(date +%s) - 10))"
run env HARVEST_POLL_SECONDS=1 bash "$HERE/harvest.sh" --run r1 --wait 2
eq "harvest: no result after the cap exits 1" "$RC" 1
eq "harvest: and the instance is terminated anyway" "$(count '^ec2 terminate-instances')" 1
run bash "$HERE/harvest.sh" --run "bad run"
eq "harvest: an odd run id is a usage error" "$RC" 2

# ---------------------------------------------------------------- 5c. review fixes: console fallback, quota, rehearsal, caps
reset allowed running "$(mkblock r1 'STATUS: complete' 'x: 1')"
: >"$STUB_DIR/latestfail"
run bash "$HERE/results.sh" --run r1
eq "results: a failing --latest read falls back to the plain read" "$RC" 0
eq "results: and the plain read happened" "$(count '^ec2 get-console-output --instance-id [^ ]+ --query')" 1
reset allowed terminated "$(mkblock r1 'STATUS: running' 'x: 1')"
printf 'RUN_ID=r1\nINSTANCE_ID=i-0aaaabbbbccccdddd\n' >"$EC2_STATE_DIR/r1.env"
run env RESULT_POLL_SECONDS=1 bash "$HERE/results.sh" --run r1 --wait 5
has "results: an ended instance gets one last read" "$OUT" "instance is terminated; one last read"
eq "results: the last read asks for the buffered output (no --latest) first" "$(count '^ec2 get-console-output --instance-id [^ ]+ --query')" 1
run env RESULT_POLL_SECONDS=0 bash "$HERE/results.sh" --run r1
eq "results: a zero poll interval is a usage error" "$RC" 2
run env EC2_START_POLLS=0 bash "$HERE/launch.sh" --sha "$SHA"
eq "common: zero START polls is refused before anything runs" "$RC" 2
run env EC2_POLL_SECONDS=abc bash "$HERE/launch.sh" --sha "$SHA"
eq "common: a non-numeric poll pause is refused" "$RC" 2

# kill.sh keeps asking while the instance lingers
reset lingering running
run bash "$HERE/kill.sh" --run r1
eq "kill: an instance that lingers after the terminate is waited for" "$RC" 0
has "kill: and the sweep is clean at the end" "$OUT" "SWEEP: instances=[] volumes=[] groups=[]"

# vCPU quota before the launch
reset allowed none
printf '20.0\n' >"$STUB_DIR/quota"
printf 'm7i.4xlarge\t8\t2\n' >"$STUB_DIR/cpuopts"
run bash "$HERE/launch.sh" --sha "$SHA"
eq "quota: too little headroom refuses the launch" "$RC" 1
has "quota: says the numbers" "$OUT" "20.0 allowed, 16 running, 16 needed"
eq "quota: and no dry run was asked" "$(count '--dry-run')" 0
printf '256.0\n' >"$STUB_DIR/quota"
run bash "$HERE/launch.sh" --sha "$SHA"
eq "quota: enough headroom goes on" "$RC" 0
has "quota: and shows what it read" "$OUT" "vCPU quota (running on-demand standard): 256.0, running now: 16, this run needs 16"
printf 'FAIL\n' >"$STUB_DIR/quota"
run bash "$HERE/launch.sh" --sha "$SHA"
eq "quota: an unreadable quota does not block the launch" "$RC" 0
has "quota: but says it could not be read" "$OUT" "the vCPU quota could not be read"
printf '256.0\n' >"$STUB_DIR/quota"
printf 'x86_64\tNone\tNone\n' >"$STUB_DIR/itype"
run bash "$HERE/launch.sh" --sha "$SHA" --type c7i.metal
has "quota: a type of unknown size is said, not assumed" "$OUT" "not known here"

# rehearsal
run bash "$HERE/launch.sh" --print-user-data --sha "$SHA" --rehearse
RH="$OUT"
has "rehearse: runs the guest script in dry mode" "$RH" "DG_DRY=1 DG_REHEARSE=1"
has "rehearse: on the cheapest type" "$RH" "DG_INSTANCE_TYPE=t3.micro"
has "rehearse: with the shortest cap" "$RH" "DG_MAX_MIN=30"
has "rehearse: and the hard cap timer is still first" "$RH" "shutdown -h +30 >/dev/null 2>&1 || poweroff -f"
hasnt "a real run is not a rehearsal" "$UD" "DG_REHEARSE"
reset allowed none
run bash "$HERE/launch.sh" --sha "$SHA" --rehearse
has "rehearse: the plan names the small instance" "$OUT" "t3.micro"
has "rehearse: and its price cap" "$OUT" "at most \$0.01"
run bash "$HERE/launch.sh" --sha "$SHA" --tag a=1 --tag a=2
eq "tag: a repeated key is refused" "$RC" 1
# a broken pack is caught on the launching machine, before any AWS call
mkdir -p "$T/badtar"
printf '#!/bin/sh\nexit 1\n' >"$T/badtar/tar"
chmod +x "$T/badtar/tar"
reset allowed none
run env PATH="$T/badtar:$PATH" bash "$HERE/launch.sh" --sha "$SHA"
eq "pack: a pack that does not restore the scripts is refused" "$RC" 1
has "pack: says so" "$OUT" "does not restore remote-run.sh and report.py"
eq "pack: before any AWS call" "$(wc -l <"$STUB_DIR/calls.log")" 0

eq "remote download: both curl commands carry stall detection" "$(/usr/bin/grep -c -e '--speed-limit 1000000 --speed-time 120' "$HERE/remote-run.sh")" 2

# remote-run: step caps, a short grace after a failure, the rehearsal's real poweroff and evidence
rrun DG_SOURCE_ONLY=1 DG_MAX_MIN=240 bash -c '. "$0"; step uv-venv true; step build-mojo-dllm true; step plain true' "$RR"
has "remote cap: a short step has its own ceiling" "$(cat "$T/rr.log")" "step uv-venv (at most 300 s)"
has "remote cap: a build has a bigger one" "$(cat "$T/rr.log")" "step build-mojo-dllm (at most 1200 s)"
has "remote cap: an unlisted step has the run's budget" "$(cat "$T/rr.log")" "step plain (at most 1"
rrun DG_SOURCE_ONLY=1 DG_MAX_MIN=240 DG_GRACE_MIN=30 bash -c '. "$0"; sleep() { SECONDS=$((SECONDS + $1)); }; fail "boom"' "$RR"
has "remote fail: a failed run re-prints for at most 5 minutes" "$(cat "$T/rr.log")" "powering off after up to 5 min"
rrun DG_SOURCE_ONLY=1 DG_MAX_MIN=240 DG_GRACE_MIN=3 bash -c '. "$0"; sleep() { SECONDS=$((SECONDS + $1)); }; fail "boom"' "$RR"
has "remote fail: a short grace is not stretched" "$(cat "$T/rr.log")" "powering off after up to 3 min"
SD="$T/shutdown.log"
PSCRIPT='shutdown() { echo "SHUTDOWN $*" >>"$SDLOG"; }; unset DG_NO_POWEROFF; for kv in $PO_ENV; do export "$kv"; done; . "$0"; power_off'
for combo in "DG_DRY=1 DG_REHEARSE=1:shutdown" "DG_DRY=1:none" "DG_DRY=1 DG_REHEARSE=1 DG_NO_POWEROFF=1:none" "DG_DRY=0:shutdown"; do
    rm -f "$SD"
    # shutdown is a shell function here, so the test machine is never shut down
    rrun DG_SOURCE_ONLY=1 SDLOG="$SD" PO_ENV="${combo%%:*}" bash -c "$PSCRIPT" "$RR"
    eq "remote power_off [${combo%%:*}]" "$([ -e "$SD" ] && echo shutdown || echo none)" "${combo##*:}"
done
rrun DG_SOURCE_ONLY=1 DG_DRY=1 DG_REHEARSE=1 bash -c '. "$0"; phase_compare; cat "$RES"' "$RR"
has "rehearse: the dry compare ships a console-sized payload" "$OUT" "evidence: rehearsal-evidence.bin bytes=21000 sha256="
printf '%s\n' "$OUT" | sed -n '/^evidence:/,$p' >"$T/rev.txt"
EVLINES="$(/usr/bin/grep -c '^EV ' "$T/rev.txt")"
eq "rehearse: the payload is big enough to mean something (over 300 lines of 76)" "$([ "$EVLINES" -gt 300 ] && echo big || echo "only $EVLINES")" big
rm -rf "$T/revout"
run python3 -I "$HERE/extract-evidence.py" "$T/rev.txt" "$T/revout"
eq "rehearse: and it restores" "$RC" 0

# ---------------------------------------------------------------- 5d. matrix toolkit: threads, price, quota family, arch, ledger
mkprice() { # operation, usd, ...: the list of JSON strings that pricing get-products prints, one product per pair
    python3 -I -c 'import json, sys
a = sys.argv[1:]
out = []
for op, usd in zip(a[::2], a[1::2]):
    out.append(json.dumps({"product": {"attributes": {"operation": op}}, "terms": {"OnDemand": {"A.B": {"priceDimensions": {"A.B.C": {"pricePerUnit": {"USD": usd}}}}}}}))
print(json.dumps(out))' "$@"
}
PRICE_DOC="$(mkprice RunInstances 0.9273600000)"

# threads: the DiffusionGemma bound was calibrated at 8, and the docs show invariance only between 4 and 8
run bash "$HERE/launch.sh" --print-user-data --sha "$SHA"
has "threads: the default is 8, the calibrated count" "$OUT" "DG_THREADS=8"
run bash "$HERE/launch.sh" --print-user-data --sha "$SHA" --threads 4
has "threads: --threads reaches the user-data" "$OUT" "DG_THREADS=4"
for bad in 0 abc 513 '4;reboot' ''; do
    run bash "$HERE/launch.sh" --print-user-data --sha "$SHA" --threads "$bad"
    eq "threads: [$bad] is refused" "$RC" 1
done
rrun DG_SOURCE_ONLY=1 DG_THREADS=100000 bash -c '. "$0"; validate_env; echo "threads=$DG_THREADS"' "$RR"
eq "remote threads: more threads than CPUs is cut to the CPU count" "$OUT" "threads=$(nproc)"
rrun DG_SOURCE_ONLY=1 DG_THREADS=1 bash -c '. "$0"; validate_env; echo "threads=$DG_THREADS"' "$RR"
eq "remote threads: control, one thread stays one" "$OUT" "threads=1"
rrun DG_SOURCE_ONLY=1 DG_THREADS=0 bash -c '. "$0"; validate_env; echo "rc=$?"' "$RR"
has "remote threads: zero is refused" "$OUT" "rc=1"
has "remote threads: and says why on the console" "$(cat "$T/rr.console")" "DG_THREADS must be at least 1"

# the ISA and topology lines: what a result must record to be read on another chip
printf 'processor : 0\nflags : fpu avx2 avx512f avx512_vnni avx512_bf16 amx_tile amx_int8 sse4_2\n' >"$T/cpuinfo.x86"
printf 'processor : 0\nflags : fpu sse2\n' >"$T/cpuinfo.old"
printf 'Thread(s) per core:   2\nCore(s) per socket:   8\nSocket(s):            1\nNUMA node(s):         1\nModel name:           Test CPU\n' >"$T/lscpu.txt"
printf '#!/bin/sh\ncat "%s"\n' "$T/lscpu.txt" >"$T/fake-lscpu" && chmod +x "$T/fake-lscpu"
rrun DG_SOURCE_ONLY=1 DG_CPUINFO="$T/cpuinfo.x86" bash -c '. "$0"; isa_line' "$RR"
eq "isa: x86 lists the vector flags that matter, in a fixed order" "$OUT" "isa: avx2 avx512f avx512_vnni avx512_bf16 amx_tile amx_int8"
rrun DG_SOURCE_ONLY=1 DG_CPUINFO="$T/cpuinfo.old" bash -c '. "$0"; isa_line' "$RR"
eq "isa: a CPU with none of them says none, not an empty line" "$OUT" "isa: none of the tracked flags"
rrun DG_SOURCE_ONLY=1 DG_LSCPU_CMD="$T/fake-lscpu" bash -c '. "$0"; topology_line' "$RR"
eq "topology: sockets, cores, threads per core, NUMA nodes" "$OUT" "topology: sockets=1 cores_per_socket=8 threads_per_core=2 numa_nodes=1"
rrun DG_SOURCE_ONLY=1 DG_LSCPU_CMD=/nonexistent bash -c '. "$0"; topology_line' "$RR"
eq "topology: no lscpu says unknown" "$OUT" "topology: unknown"
# main writes both lines into the result block that reaches the console, with every phase stubbed out
rrun DG_SOURCE_ONLY=1 DG_DRY=1 DG_INSTANCE_TYPE=m7a.4xlarge DG_CPUINFO="$T/cpuinfo.x86" DG_LSCPU_CMD="$T/fake-lscpu" \
    bash -c '. "$0"; dl_start() { :; }; phase_pkgs() { :; }; phase_clone() { :; }; phase_build() { :; }; phase_model() { :; }
        phase_reference() { :; }; phase_mojo() { :; }; phase_compare() { :; }; main' "$RR"
has "remote main: the console block carries the isa line" "$(cat "$T/rr.console")" "isa: avx2 avx512f avx512_vnni avx512_bf16 amx_tile amx_int8"
has "remote main: and the topology line" "$(cat "$T/rr.console")" "topology: sockets=1 cores_per_socket=8 threads_per_core=2 numa_nodes=1"

# price by type, from the Pricing API; the run keeps its own price
reset allowed none
printf '%s\n' "$PRICE_DOC" >"$STUB_DIR/price.json"
run bash "$HERE/launch.sh" --sha "$SHA" --type m7a.4xlarge
eq "price: a dry run with a looked-up price exits 0" "$RC" 0
has "price: the plan prints the looked-up price" "$OUT" 'm7a.4xlarge at $0.9274/h'
eq "price: one pricing call" "$(count '^pricing get-products')" 1
reset allowed none
printf 'FAIL\n' >"$STUB_DIR/price.json"
run bash "$HERE/launch.sh" --sha "$SHA" --type m7a.4xlarge
eq "price: a failing lookup does not block a dry run" "$RC" 0
has "price: and says the price is unknown" "$OUT" "price of m7a.4xlarge unknown here"
run bash "$HERE/launch.sh" --sha "$SHA"
has "price: the default type falls back to its built-in price" "$OUT" 'm7i.4xlarge at $0.8064/h'
reset allowed none
printf '%s\n' "$PRICE_DOC" >"$STUB_DIR/price.json"
run env EC2_PRICE_PER_HOUR=2 bash "$HERE/launch.sh" --sha "$SHA" --type m7a.4xlarge
eq "price: EC2_PRICE_PER_HOUR wins and nothing is looked up" "$(count '^pricing get-products')" 0
START_CONSOLE=$'noise\nDGRUN START r1\nmore noise\n'
reset allowed none "$START_CONSOLE"
printf '%s\n' "$PRICE_DOC" >"$STUB_DIR/price.json"
run bash "$HERE/launch.sh" --go --sha "$SHA" --type m7a.4xlarge
eq "price: the launch goes on with a looked-up price" "$RC" 0
eq "price: the run records its type" "$(sed -n 's/^TYPE=//p' "$EC2_STATE_DIR/r1.env")" m7a.4xlarge
eq "price: and its price, trailing zeros trimmed" "$(sed -n 's/^PRICE_PER_HOUR=//p' "$EC2_STATE_DIR/r1.env")" 0.92736
eq "price: and its thread count" "$(sed -n 's/^THREADS=//p' "$EC2_STATE_DIR/r1.env")" 8
hreset "$(mkblock r1 'STATUS: complete' 'x: 1')" "$(($(date +%s) + 3600))"
printf 'TYPE=c7i.xlarge\nPRICE_PER_HOUR=0.1785\n' >>"$EC2_STATE_DIR/r1.env"
run env HARVEST_POLL_SECONDS=1 bash "$HERE/harvest.sh" --run r1 --wait 10
has "harvest: the cost line uses the run's own type and price" "$OUT" 'c7i.xlarge at $0.1785/h'
hasnt "harvest: and not the default type" "$OUT" 'm7i.4xlarge at'
hreset "$(mkblock r1 'STATUS: complete' 'x: 1')" "$(($(date +%s) + 3600))"
printf 'TYPE=c7i.xlarge\nPRICE_PER_HOUR=0.1785\n' >>"$EC2_STATE_DIR/r1.env"
run env EC2_PRICE_PER_HOUR=9 HARVEST_POLL_SECONDS=1 bash "$HERE/harvest.sh" --run r1 --wait 10
has "harvest: an explicit EC2_PRICE_PER_HOUR still wins" "$OUT" 'c7i.xlarge at $9.0000/h'

# the lookup itself: a capacity-block product with price 0 comes back beside the plain one and must not win
printf '%s\n' "$(mkprice RunInstances:CB 0.0000000000 RunInstances 21.9576400000)" >"$STUB_DIR/price.json"
eq "price lookup: the capacity-block product at 0 is skipped" "$(price_lookup p4d.24xlarge)" 21.95764
printf '%s\n' "$(mkprice RunInstances:0002 9.9 RunInstances 0.5)" >"$STUB_DIR/price.json"
eq "price lookup: a non-RunInstances product is skipped" "$(price_lookup m7i.4xlarge)" 0.5
printf '%s\n' "$(mkprice RunInstances 1.5 RunInstances 2.5)" >"$STUB_DIR/price.json"
price_lookup m7i.4xlarge >/dev/null && bad "price lookup: two different prices must refuse" "got an answer" || ok "price lookup: two different prices refuse, it does not pick one"
printf '%s\n' "$(mkprice RunInstances 0.0000000000)" >"$STUB_DIR/price.json"
price_lookup m7i.4xlarge >/dev/null && bad "price lookup: only a price of 0 must refuse" "got an answer" || ok "price lookup: a price of 0 is no price"
printf 'None\n' >"$STUB_DIR/price.json"
price_lookup m7i.4xlarge >/dev/null && bad "price lookup: no product must refuse" "got an answer" || ok "price lookup: no product is no price"

# vCPU quota by family, vCPU count from the type, only the same family counted
eq "quota family: m7i is Standard" "$(quota_for_type m7i.4xlarge)" "$(printf 'L-1216C47A\tstandard')"
eq "quota family: a Graviton c7g is Standard" "$(quota_for_type c7g.16xlarge)" "$(printf 'L-1216C47A\tstandard')"
eq "quota family: im4gn is Standard (storage optimised)" "$(quota_for_type im4gn.large)" "$(printf 'L-1216C47A\tstandard')"
eq "quota family: g5 is G and VT" "$(quota_for_type g5.xlarge)" "$(printf 'L-DB2E81BA\tG and VT')"
eq "quota family: vt1 is G and VT" "$(quota_for_type vt1.3xlarge)" "$(printf 'L-DB2E81BA\tG and VT')"
eq "quota family: p4d is P" "$(quota_for_type p4d.24xlarge)" "$(printf 'L-417A185B\tP')"
for f in inf2.xlarge hpc7a.96xlarge dl1.24xlarge trn1.2xlarge mac2.metal x2idn.16xlarge u-6tb1.metal; do
    quota_for_type "$f" >/dev/null && bad "quota family: $f must be unknown" "got an answer" || ok "quota family: $f is unknown, said and not guessed"
done
reset allowed none
printf '256.0\n' >"$STUB_DIR/quota"
printf 'x86_64\t64\tNone\n' >"$STUB_DIR/itype"
printf 'm7i.4xlarge\t8\t2\ng5.xlarge\t2\t2\n' >"$STUB_DIR/cpuopts"
run bash "$HERE/launch.sh" --sha "$SHA" --type m7i.16xlarge
has "quota: the vCPU count comes from the type, and only the same family is counted" "$OUT" "running now: 16, this run needs 64"
reset allowed none
printf '256.0\n' >"$STUB_DIR/quota"
printf 'x86_64\t4\tNone\n' >"$STUB_DIR/itype"
run bash "$HERE/launch.sh" --sha "$SHA" --type x2idn.16xlarge
has "quota: an unknown family is said, not assumed" "$OUT" "quota family of x2idn.16xlarge is not known"
eq "quota: and the quota was not read" "$(count '^service-quotas')" 0
run bash "$HERE/launch.sh" --sha "$SHA" --type inf2.xlarge
eq "accelerator: an Inferentia type is refused" "$RC" 1
has "accelerator: and says so" "$OUT" "accelerator type"
reset allowed none
printf 'FAIL\n' >"$STUB_DIR/itype"
run bash "$HERE/launch.sh" --go --sha "$SHA"
eq "type info: a --go that cannot read the type is refused" "$RC" 1
has "type info: and says the checks cannot run" "$OUT" "checks cannot run"
eq "type info: nothing was launched" "$(count '^ec2 run-instances')" 0

# the architecture and GPU guards: this toolkit's job needs x86_64 and no GPU driver
reset allowed none
printf 'arm64\t16\tNone\n' >"$STUB_DIR/itype"
run bash "$HERE/launch.sh" --sha "$SHA" --type m8g.4xlarge
eq "arch: an arm64 type is refused" "$RC" 1
has "arch: and says why" "$OUT" "x86_64 only"
eq "arch: nothing was launched or asked of RunInstances" "$(count '^ec2 run-instances')" 0
printf 'x86_64\t4\tA10G\n' >"$STUB_DIR/itype"
run bash "$HERE/launch.sh" --sha "$SHA" --type g5.xlarge
eq "gpu: a GPU type is refused" "$RC" 1
has "gpu: and says there is no driver image yet" "$OUT" "no NVIDIA driver image"
printf 'x86_64\t16\tNone\n' >"$STUB_DIR/itype"
run bash "$HERE/launch.sh" --sha "$SHA" --type m7i.4xlarge
eq "arch: control, an x86_64 CPU type goes on" "$RC" 0

# ledger: one row per launch, closed with the real minutes, budget and window refused before anything is created
LG="$EC2_STATE_DIR/ledger.csv"
reset allowed none "$START_CONSOLE"
run bash "$HERE/launch.sh" --go --sha "$SHA"
eq "ledger: a launch writes one open row" "$(/usr/bin/grep -c '^r1,' "$LG")" 1
IFS=, read -r _ l_type l_price _ l_cap l_end _ _ <<<"$(/usr/bin/grep '^r1,' "$LG")"
eq "ledger: the row names the type" "$l_type" m7i.4xlarge
eq "ledger: the price" "$l_price" 0.8064
eq "ledger: and the cap in minutes" "$l_cap" 240
eq "ledger: the row is open, no end yet" "${l_end:-open}" open
run bash "$HERE/ledger.sh"
has "ledger.sh: shows the open row" "$OUT" "r1 m7i.4xlarge"
has "ledger.sh: counts the worst case of an open run" "$OUT" 'open, worst case $3.23'
printf 'run,type,price_per_hour,launch_epoch,cap_minutes,end_epoch,minutes,cost_usd\nr1,m7i.4xlarge,1.0,%s,60,,,\n' "$(($(date +%s) - 3600))" >"$LG"
ledger_close r1
IFS=, read -r _ _ _ _ _ _ l_min l_cost <<<"$(/usr/bin/grep '^r1,' "$LG")"
eq "ledger: closing a row records the minutes" "${l_min%%.*}" 60
eq "ledger: and the cost from price and minutes" "$l_cost" 1.00
before="$(cat "$LG")"
ledger_close r1
eq "ledger: closing twice changes nothing" "$(cat "$LG")" "$before"
printf 'run,type,price_per_hour,launch_epoch,cap_minutes,end_epoch,minutes,cost_usd\nold,m7i.4xlarge,1.0,1,60,2,60.0,1.00\n' >"$LG"
before="$(cat "$LG")"
ledger_close old
eq "ledger: a row closed long ago is not recomputed" "$(cat "$LG")" "$before"
run bash "$HERE/ledger.sh"
has "ledger.sh: totals the closed cost" "$OUT" 'spent $1.00'
reset allowed running
printf 'run,type,price_per_hour,launch_epoch,cap_minutes,end_epoch,minutes,cost_usd\nr1,m7i.4xlarge,1.0,%s,60,,,\n' "$(($(date +%s) - 600))" >"$EC2_STATE_DIR/ledger.csv"
printf 'RUN_ID=r1\nLAUNCH_EPOCH=%s\n' "$(($(date +%s) - 600))" >"$EC2_STATE_DIR/r1.env"
run bash "$HERE/kill.sh" --run r1
eq "kill: the sweep is clean" "$RC" 0
IFS=, read -r _ _ _ _ _ l_end _ <<<"$(/usr/bin/grep '^r1,' "$EC2_STATE_DIR/ledger.csv")"
eq "kill: closes the ledger row once the instance is gone" "$([ -n "$l_end" ] && echo closed || echo open)" closed
reset allowed none
printf 'run,type,price_per_hour,launch_epoch,cap_minutes,end_epoch,minutes,cost_usd\nr1,m7i.4xlarge,1.0,%s,60,,,\n' "$(($(date +%s) - 600))" >"$EC2_STATE_DIR/ledger.csv"
printf 'RUN_ID=r1\nREGION=us-east-2\nLAUNCH_EPOCH=%s\n' "$(($(date +%s) - 600))" >"$EC2_STATE_DIR/r1.env"
run env EC2_REGION=us-west-2 bash "$HERE/kill.sh" --run r1
has "kill: another region does not close the row" "$OUT" "stays open: the run was launched in us-east-2"
eq "kill: and the row is still open" "$(/usr/bin/grep -c '^r1,m7i.4xlarge,1.0,[0-9]*,60,,,$' "$EC2_STATE_DIR/ledger.csv")" 1
reset stuck running
printf 'run,type,price_per_hour,launch_epoch,cap_minutes,end_epoch,minutes,cost_usd\nr1,m7i.4xlarge,1.0,%s,60,,,\n' "$(($(date +%s) - 600))" >"$EC2_STATE_DIR/ledger.csv"
run bash "$HERE/kill.sh" --run r1
eq "kill: an instance that did not terminate leaves the row open" "$(/usr/bin/grep -c '^r1,m7i.4xlarge,1.0,[0-9]*,60,,,$' "$EC2_STATE_DIR/ledger.csv")" 1

ledger_rows() { # price, cap, closed cost; writes a ledger with one closed row and nothing open
    printf 'run,type,price_per_hour,launch_epoch,cap_minutes,end_epoch,minutes,cost_usd\nold,m7i.4xlarge,1.0,1,60,2,60.0,%s\n' "$1" >"$EC2_STATE_DIR/ledger.csv"
}
reset allowed none
ledger_rows 4.50
run env EC2_PRICE_PER_HOUR=1 bash "$HERE/launch.sh" --sha "$SHA" --max-minutes 60 --budget-usd 5
eq "budget: spent 4.50 plus a 1.00 worst case is over a 5 budget" "$RC" 1
has "budget: says the numbers" "$OUT" 'budget $5'
ledger_rows 3.50
run env EC2_PRICE_PER_HOUR=1 bash "$HERE/launch.sh" --sha "$SHA" --max-minutes 60 --budget-usd 5
eq "budget: control, 3.50 plus 1.00 fits in 5" "$RC" 0
ledger_rows 0
printf 'open1,m7i.4xlarge,1.0,%s,120,,,\n' "$(date +%s)" >>"$EC2_STATE_DIR/ledger.csv"
run env EC2_PRICE_PER_HOUR=1 bash "$HERE/launch.sh" --sha "$SHA" --max-minutes 60 --budget-usd 2.5
eq "budget: an open run counts at its worst case" "$RC" 1
printf 'FAIL\n' >"$STUB_DIR/price.json"
run bash "$HERE/launch.sh" --sha "$SHA" --type m7a.4xlarge --budget-usd 500
eq "budget: no known price refuses, it never passes" "$RC" 1
has "budget: and says it cannot check without a price" "$OUT" "cannot check the budget without a price"
printf 'run,type,price_per_hour,launch_epoch,cap_minutes,end_epoch,minutes,cost_usd\nold,x,,1,60,2,60.0,\n' >"$EC2_STATE_DIR/ledger.csv"
run env EC2_PRICE_PER_HOUR=1 bash "$HERE/launch.sh" --sha "$SHA" --budget-usd 500
eq "budget: a past run with no price refuses too" "$RC" 1
has "budget: and says the ledger holds a run with no price" "$OUT" "with no price"
for bad in 0 0.0 . .. 0,8 abc; do
    run env EC2_PRICE_PER_HOUR="$bad" bash "$HERE/launch.sh" --sha "$SHA"
    eq "price: EC2_PRICE_PER_HOUR [$bad] is refused" "$RC" 1
done
eq "locale: common.sh reads and writes numbers in C" "$(LC_ALL=es_AR.UTF-8 LC_NUMERIC=de_DE.UTF-8 bash -c '. "$1"; echo "$LC_ALL"' _ "$HERE/common.sh")" C
rm -f "$EC2_STATE_DIR/ledger.csv"
run env EC2_PRICE_PER_HOUR=1 bash "$HERE/launch.sh" --sha "$SHA" --budget-usd 500
eq "budget: no ledger yet is spent 0, and goes on" "$RC" 0
run bash "$HERE/launch.sh" --sha "$SHA" --budget-usd abc
eq "budget: a non-numeric budget is refused" "$RC" 1

printf 'run,type,price_per_hour,launch_epoch,cap_minutes,end_epoch,minutes,cost_usd\nfirst,m7i.4xlarge,1.0,%s,60,%s,60.0,1.00\n' "$(($(date +%s) - 80 * 3600))" "$(($(date +%s) - 79 * 3600))" >"$EC2_STATE_DIR/ledger.csv"
run env EC2_PRICE_PER_HOUR=1 bash "$HERE/launch.sh" --sha "$SHA" --window-hours 72
eq "window: 80 hours after the first launch is outside a 72 hour window" "$RC" 1
has "window: says so" "$OUT" "72 hour window"
printf 'run,type,price_per_hour,launch_epoch,cap_minutes,end_epoch,minutes,cost_usd\nfirst,m7i.4xlarge,1.0,%s,60,%s,60.0,1.00\n' "$(($(date +%s) - 10 * 3600))" "$(($(date +%s) - 9 * 3600))" >"$EC2_STATE_DIR/ledger.csv"
run env EC2_PRICE_PER_HOUR=1 bash "$HERE/launch.sh" --sha "$SHA" --window-hours 72
eq "window: control, 10 hours in leaves room for a 4 hour cap" "$RC" 0
printf 'run,type,price_per_hour,launch_epoch,cap_minutes,end_epoch,minutes,cost_usd\nfirst,m7i.4xlarge,1.0,%s,60,%s,60.0,1.00\n' "$(($(date +%s) - 70 * 3600))" "$(($(date +%s) - 69 * 3600))" >"$EC2_STATE_DIR/ledger.csv"
run env EC2_PRICE_PER_HOUR=1 bash "$HERE/launch.sh" --sha "$SHA" --window-hours 72
eq "window: 70 hours in, a 4 hour cap would end past hour 72" "$RC" 1

# ---------------------------------------------------------------- 9. syntax and lint
for f in common.sh launch.sh kill.sh results.sh remote-run.sh session.sh selftest.sh stub-aws.sh harvest.sh rehearse.sh; do
    out="$(bash -n "$HERE/$f" 2>&1)"
    eq "bash -n $f" "$?:$out" "0:"
done
SC="$(cd "$HERE" && shellcheck -x --severity=warning common.sh launch.sh kill.sh results.sh remote-run.sh session.sh selftest.sh stub-aws.sh harvest.sh rehearse.sh 2>&1)"
eq "shellcheck: clean" "$?:$SC" "0:"
PYC="$(python3 -I -m py_compile "$HERE/parse-console.py" "$HERE/report.py" "$HERE/extract-evidence.py" 2>&1)"
eq "py_compile: parse-console.py, report.py and extract-evidence.py" "$?:$PYC" "0:"

TOTAL=$((PASS + FAIL))
echo "selftest: $PASS passed, $FAIL failed, $TOTAL ran"
[ "$FAIL" -eq 0 ] && [ "$TOTAL" -ge 130 ]
