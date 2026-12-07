#!/usr/bin/env python3
"""Mutation proof for the EC2 scripts: break one guard in a throwaway copy, run selftest.sh there, and require
that a named test goes red. The tree under test is never edited, so there is nothing to restore; its hash is
checked before and after anyway. A run that hits the timeout is its own outcome, never a catch.

usage: python3 mutate.py            (about 1-2 minutes per mutant)
"""

from __future__ import annotations

import hashlib
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile

HERE = pathlib.Path(__file__).resolve().parent
FILES = [
    "common.sh", "launch.sh", "kill.sh", "results.sh", "remote-run.sh",
    "selftest.sh", "stub-aws.sh", "session.sh", "parse-console.py", "report.py", "iam-policy.json",
    "extract-evidence.py", "harvest.sh", "rehearse.sh", "ledger.sh",
]

# (name, file, old, new, substring that must appear in a FAIL line)
M = [
    ("launch: dry run is no longer the default", "launch.sh",
     'if [ "$GO" != 1 ]; then\n        say "dry run only', 'if [ "$GO" = 99 ]; then\n        say "dry run only',
     "launch dry: no real run-instances"),
    ("launch: drop terminate-on-shutdown", "launch.sh",
     "        --instance-initiated-shutdown-behavior terminate \\\n", "", "shutdown behavior is terminate"),
    ("launch: IMDSv2 no longer required", "launch.sh", "HttpTokens=required", "HttpTokens=optional", "IMDSv2 required"),
    ("launch: root volume survives the instance", "launch.sh", "DeleteOnTermination=true", "DeleteOnTermination=false",
     "root volume deleted on termination"),
    ("launch: no cleanup of an unconfirmed launch", "launch.sh",
     'if [ "$LAUNCHED" = 1 ] && [ "$CONFIRMED" != 1 ]; then', 'if [ "$LAUNCHED" = 99 ]; then',
     "terminates the unconfirmed instance"),
    ("launch: a live instance no longer blocks a second", "launch.sh",
     'if [ "$GO" = 1 ]; then die "an instance of this project is already live ($LIVE); run kill.sh --all first"; fi',
     'if [ "$GO" = 1 ]; then say "(ignored) $LIVE"; fi', "refuses while a tagged instance is live"),
    ("launch: user-data loses the shutdown timer", "launch.sh", "shutdown -h +@MAX@ >/dev/null 2>&1 || poweroff -f\n", "",
     "has the shutdown timer"),
    ("launch: a failed shutdown timer no longer powers off", "launch.sh", "shutdown -h +@MAX@ >/dev/null 2>&1 || poweroff -f\n",
     "shutdown -h +@MAX@ >/dev/null 2>&1\n", "a failed shutdown timer powers off at once"),
    ("launch: sshd stays on", "launch.sh", "systemctl disable --now ssh.socket ssh.service >/dev/null 2>&1\n", "", "stops sshd"),
    ("launch: the START marker comes before the timer", "launch.sh",
     "shutdown -h +@MAX@ >/dev/null 2>&1 || poweroff -f\n( sleep @BACKSTOP@; poweroff -f ) >/dev/null 2>&1 &\nsystemctl disable --now ssh.socket ssh.service >/dev/null 2>&1\nprintf 'DGRUN START @RUN@\\n' >>/dev/ttyS0\n",
     "printf 'DGRUN START @RUN@\\n' >>/dev/ttyS0\nshutdown -h +@MAX@ >/dev/null 2>&1 || poweroff -f\n( sleep @BACKSTOP@; poweroff -f ) >/dev/null 2>&1 &\nsystemctl disable --now ssh.socket ssh.service >/dev/null 2>&1\n",
     "printing it exits 0"),
    ("launch: user-data loses the forced poweroff", "launch.sh", "( sleep @BACKSTOP@; poweroff -f ) >/dev/null 2>&1 &\n", "",
     "forced poweroff backstop at the cap"),
    ("launch: a failed run-instances leaves the group", "launch.sh",
     '"$HERE/kill.sh"', '"$HERE/nonexistent.sh"', "the group made for a failed launch is deleted"),
    ("launch: the dry-run verdict is not enforced", "launch.sh",
     'if [ "$VERDICT" != ALLOWED ] || [ "$SG_VERDICT" != ALLOWED ]; then', 'if [ "$VERDICT" = 99 ]; then',
     "exits 1 when RunInstances is denied"),
    ("launch: a short sha is accepted", "launch.sh", '[[ $SHA =~ ^[0-9a-f]{40}$ ]]', '[[ $SHA =~ ^[0-9a-f]+$ ]]',
     "a short sha is refused"),
    ("kill: no target means everything", "kill.sh", '    echo "kill.sh: give exactly one of --run <id> or --all" >&2\n    exit 2',
     '    ALL=1', "no target is a usage error"),
    ("kill: residue reports success", "kill.sh", 'They bill until they are gone." >&2\nexit 1', 'They bill until they are gone." >&2\nexit 0',
     "refuses to report success"),
    ("kill: the security group is never deleted", "kill.sh", 'G_OUT="$(ec2 delete-security-group --group-id "$g" 2>&1)"',
     'G_OUT="$(true)"', "deletes the tagged security group"),
    ("kill: sweep-only terminates", "kill.sh", 'if [ "$SWEEP_ONLY" = 0 ]; then', 'if [ "$SWEEP_ONLY" = 0 ] || [ "$SWEEP_ONLY" = 1 ]; then',
     "sweep-only terminates nothing"),
    ("kill: leftover volumes are ignored by the sweep", "kill.sh", 'FINAL_V="$(tagged_volumes "$KEY" "$VAL")" ||', 'FINAL_V="" ||',
     "a leftover tagged volume is residue"),
    ("common: Unauthorized read as allowed", "common.sh", "*UnauthorizedOperation*) echo DENIED", "*UnauthorizedOperation*) echo ALLOWED",
     "UnauthorizedOperation is DENIED"),
    ("common: anything else read as allowed", "common.sh", "*) echo INCONCLUSIVE", "*) echo ALLOWED", "AuthFailure is INCONCLUSIVE"),
    ("common: a failed listing reads as nothing there", "common.sh",
     "        say \"!! describe-instances failed: ${raw:0:300}\" >&2\n        return 1\n", "        return 0\n",
     "exits 1 when AWS cannot list instances"),
    ("results: a partial block exits 0", "results.sh", "    exit 4\nfi\n[ \"$AWS_OK\"", "    exit 0\nfi\n[ \"$AWS_OK\"", "exit 4 for a verified partial block"),
    ("parse: sha is not checked", "parse-console.py",
     'if hashlib.sha256(("\\n".join(body) + "\\n").encode()).hexdigest() == want:', "if True:", "no copy verifies"),
    ("parse: n is not checked", "parse-console.py", "if len(chunk) != n or any(", "if any(", "n disagrees with the body"),
    ("parse: any run id is accepted", "parse-console.py",
     ['end = re.compile(r"^DGR ==== END " + re.escape(run_id) + r" n=', "while j >= 0 and lines[j] != begin:"],
     ['end = re.compile(r"^DGR ==== END \\S+ n=', 'while j >= 0 and not lines[j].startswith("DGR ==== BEGIN "):'], "different run id"),
    ("parse: the first copy wins, not the newest", "parse-console.py", "for i in range(len(lines) - 1, -1, -1):",
     "for i in range(len(lines)):", "the newest verified copy wins"),
    ("remote: the body printed is not the body hashed", "remote-run.sh", "sed 's/^/DGR /' \"$tmp\"", "sed 's/^/DGR /' \"$RES\"",
     "exit 0 for a verified complete block"),
    ("policy: TerminateInstances dropped", "iam-policy.json", '"ec2:TerminateInstances", ', "", "covers every ec2 call"),
    ("session: the file is world readable", "session.sh",
     ["umask 077\n", 'TMP="$(mktemp "$EC2_STATE_DIR/.session.XXXXXX")" || exit 1', 'chmod 600 "$TMP" && mv'],
     ["umask 022\n", 'TMP="$EC2_STATE_DIR/.session.tmp"; : >"$TMP"', 'mv'], "the file is mode 600"),
    ("session: expiry is not enforced", "common.sh", 'if [[ $exp =~ ^[0-9]+$ ]] && [ "$(date +%s)" -lt "$exp" ]; then', 'if true; then',
     "an expired session is not used"),
    ("session: the code is not validated", "session.sh", '[[ $CODE =~ ^[0-9]{6}$ ]] ||', 'true ||', "a bad MFA code is a usage error"),
    ("session: the secret reaches the screen", "session.sh", 'say "session stored for $ARN"', 'say "session stored for $ARN $AWS_SECRET_ACCESS_KEY"',
     "the screen never shows the secret"),
    ("launch: --sg no longer skips the dry runs", "launch.sh", 'if [ "$GO" = 1 ] && [ -n "$SG" ]; then\n    say "no dry run',
     'if [ "$GO" = 99 ]; then\n    say "no dry run', "minimal launch: no dry run at all"),
    ("launch: --ami is ignored", "launch.sh", 'if [ -n "$AMI" ]; then\n    ROOT_DEV=', 'if [ -z "$AMI" ] && false; then\n    ROOT_DEV=',
     "minimal launch: no ssm lookup"),
    ("launch: --go without --account is accepted", "launch.sh", '[ -n "$ACCOUNT" ] || die "--go needs', 'true || die "--go needs',
     "account: says what is needed"),
    ("launch: another account is accepted", "launch.sh", '[ "$ACCOUNT" = "$CALLER_ACCOUNT" ] || die', 'true || die',
     "a different account is refused"),
    ("launch: the account is not recorded", "launch.sh", 'printf \'%s\\n\' "$CALLER_ACCOUNT" >"$EC2_STATE_DIR/account"', ':',
     "the launch records the account"),
    ("launch: a short session is accepted", "launch.sh", '[ "$EC2_SESSION_EXPIRES" -ge "$NEED" ] ||', 'true ||',
     "a session that ends before the cleanup window is refused"),
    ("launch: an open group is accepted", "launch.sh", '[ "$SG_OPEN" -eq 0 ] || die', 'true || die', "an IPv4 open group is refused"),
    ("launch: an IPv6 open rule is not counted", "launch.sh", 'x.get("CidrIpv6") == "::/0"', 'x.get("CidrIpv6") == "::/9"',
     "an IPv6 open group is refused"),
    ("launch: a group that cannot be read is accepted", "launch.sh",
     'die "cannot read the inbound rules of $SG (${SG_JSON:0:200}); pass --skip-sg-check to go without the check"',
     "SG_JSON='[]'", "a group that cannot be read is refused"),
    ("launch: --skip-sg-check is ignored", "launch.sh", 'if [ -n "$SG" ] && [ "$SKIP_SG" != 1 ]; then', 'if [ -n "$SG" ]; then',
     "--skip-sg-check accepts an open group"),
    ("launch: the repo url is not validated", "launch.sh", '[[ $EC2_REPO_URL =~ ^https://[A-Za-z0-9._/-]+$ ]] ||', 'true ||',
     "EC2_REPO_URL=https://x.invalid/y"),
    ("launch: the grace period is not validated", "launch.sh", '[[ $EC2_GRACE_MINUTES =~ ^[0-9]+$ ]] && [ "$EC2_GRACE_MINUTES" -ge 1 ] && [ "$EC2_GRACE_MINUTES" -le 240 ] ||',
     'true ||', "a grace period over 240 is refused"),
    ("launch: a grace period as long as the cap is accepted", "launch.sh",
     '[ "$EC2_GRACE_MINUTES" -lt "$EC2_MAX_MINUTES" ] || die', 'true || die', "a grace period as long as the cap is refused"),
    ("launch: the disk size is not validated", "launch.sh", '[[ $EC2_DISK_GB =~ ^[0-9]+$ ]] && [ "$EC2_DISK_GB" -ge 60 ] && [ "$EC2_DISK_GB" -le 2000 ] ||',
     'true ||', "EC2_DISK_GB=abc"),
    ("launch: the group dry run drops the tags", "launch.sh",
     ' \\\n            --tag-specifications "ResourceType=security-group,Tags=[{$TAGS}]" 2>&1)"\n        SG_VERDICT', ' 2>&1)"\n        SG_VERDICT',
     "the group dry run carries the tags"),
    ("launch: no terminate by id", "launch.sh", 'T_OUT="$(ec2 terminate-instances --instance-ids "$IID" 2>&1)" ||', 'T_OUT="$(true)" ||',
     "terminated by id without kill.sh"),
    ("kill: another account is accepted", "kill.sh", "banner\ncheck_account\nsay", "banner\nsay",
     "kill.sh refuses credentials of another account"),
    ("results: another account is accepted", "results.sh", "    banner\n    check_account\n", "    banner\n",
     "account: results.sh read no console"),
    ("launch: the run gets no time cap", "launch.sh", " DG_MAX_MIN=@MAX@ DG_REPO_URL=", " DG_REPO_URL=", "hands the run its time cap"),
    ("remote: the environment is not validated", "remote-run.sh", 'validate_env || { [ "$DG_DRY" = 1 ] || power_off; DONE=1; exit 1; }', 'true',
     "remote validate: says which variable"),
    ("remote: no exit trap", "remote-run.sh", "trap on_exit EXIT\n", "", "an early exit prints a partial block"),
    ("remote: a finished run prints twice", "remote-run.sh", '    emit_block "$1"\n    DONE=1\n', '    emit_block "$1"\n',
     "a finished run prints one block"),
    ("remote: a step is not bounded by the budget", "remote-run.sh", 'timeout --kill-after=30 "$left" "$@" >>"$DG_LOG"', '"$@" >>"$DG_LOG"',
     "a hung step is cut off"),
    ("remote: an exhausted budget still runs steps", "remote-run.sh", '[ "$left" -gt 0 ] || fail "time budget exhausted before step $name"', 'true',
     "remote budget: says why"),
    ("remote: the grace period is not reserved", "remote-run.sh", "DG_MAX_MIN * 60 - DG_GRACE_MIN * 60 - DG_BUDGET_MARGIN - SECONDS",
     "DG_MAX_MIN * 60 - DG_BUDGET_MARGIN - SECONDS", "the grace period is reserved"),
    ("remote: a pass runs with no time left", "remote-run.sh", 'if [ "$left" -lt 120 ]; then', 'if false; then', "a pass is skipped when no time is left"),
    ("remote: a pass with no receipt is accepted", "remote-run.sh",
     'if [ ! -s "$d/$v.mojo.receipt.json" ] || [ ! -s "$d/$v.mojo.f32" ]; then', 'if false; then',
     "exit 0 without a receipt is a failure"),
    ("remote: a failing pass keeps its output", "remote-run.sh",
     'rm -f "$d/$v.mojo.f32" "$d/$v.mojo.receipt.json"\n        res "FAIL: $c $v rc=$rc"', 'res "FAIL: $c $v rc=$rc"',
     "a failing pass leaves no output behind"),
    ("remote: a pass does not go through dg_candidate", "remote-run.sh", 'python bench/dg_candidate.py "$d" \\', 'python bench/dg_cand.py "$d" \\',
     "goes through dg_candidate"),
    ("remote: a self-conditioned pass loses its previous logits", "remote-run.sh", "case \"$v\" in *-sc) args+=(--prev", "case \"$v\" in *-scx) args+=(--prev",
     "a self-conditioned variant passes the previous logits"),
    ("remote: a pass is not given its thread count", "remote-run.sh", '--threads "$DG_THREADS" "${args[@]}"', '"${args[@]}"',
     "hands the binary its thread count"),
    ("remote: the comparison runs after a failed pass", "remote-run.sh",
     'if [ "$FAILED" != 0 ]; then\n        res "compare: not run', 'if false; then\n        res "compare: not run', "not run after a failed pass"),
    ("remote: a refused comparison is not reported", "remote-run.sh", 'res "compare: refused (rc=$rc)"', ':', "a refusal is reported with its exit code"),
    ("remote: exit 0 without an evidence file passes", "remote-run.sh",
     'res "compare: exit 0 but no evidence file was written ([${wrote:0:120}])"\n        FAILED=1', 'res "compare: exit 0 but no evidence file was written ([${wrote:0:120}])"',
     "and marks the run"),
    ("remote: an oversize evidence file is shipped anyway", "remote-run.sh", 'if [ "$n" -gt "$EVIDENCE_MAX" ]; then', 'if false; then',
     "announced, not shipped"),
    ("remote: the evidence sha256 is not the file's", "remote-run.sh", 'sum="$(sha256sum "$f" | cut -d\' \' -f1)"',
     'sum="$(printf x | sha256sum | cut -d\' \' -f1)"', "evidence: restores the file"),
    ("remote: a wrongly stamped binary is accepted", "remote-run.sh", '[ "$REV" = "${DG_SHA:0:12}" ] || fail', '[ -n "$REV" ] || fail',
     "ends the run"),
    ("remote: a failed background download goes unnoticed", "remote-run.sh",
     '    DL_STATE=finished\n    [ "$rc" -eq 0 ] || fail "model download failed', '    DL_STATE=finished\n    [ "$rc" -eq 0 ] || say "model download failed',
     "a failed download ends the run at the next step"),
    ("remote: dl_start starts a second download when called again", "remote-run.sh", '    [ "$DL_STATE" = none ] || return 0\n', '',
     "starts one download, not two"),
    ("remote: the protocol order changes", "remote-run.sh", "    phase_mojo\n    phase_compare\n", "    phase_compare\n    phase_mojo\n",
     "the phases run in protocol order"),
    ("launch: the script pack is not verified before it runs", "launch.sh",
     '[ -s /opt/dg/remote-run.sh ] && [ -s /opt/dg/report.py ] || {', 'true || {', "a pack that did not unpack powers off"),
    ("launch: the pack drops report.py", "launch.sh", "-C \"$HERE\" remote-run.sh report.py |", "-C \"$HERE\" remote-run.sh |",
     "the pack restores report.py exactly"),
    ("launch: a returning guest script leaves the instance up", "launch.sh", "printf 'sleep 120\\npoweroff -f\\n'", "printf ''",
     "a stray return still powers off"),
    ("remote: a mid-run block claims partial", "remote-run.sh", "        emit_block running", "        emit_block partial", "a block after each case says running"),
    ("results: a final partial block does not end the wait", "results.sh",
     'if [ "$GOT" = 1 ] && [[ $BODY != "STATUS: running"* ]]; then break; fi', 'if [ "$GOT" = 1 ] && [[ $BODY == "STATUS: complete"* ]]; then break; fi',
     "a final partial block ends the wait at once"),
    ("results: a running block ends the wait", "results.sh",
     'if [ "$GOT" = 1 ] && [[ $BODY != "STATUS: running"* ]]; then break; fi', 'if [ "$GOT" = 1 ]; then break; fi',
     "a running block does not end the wait"),
    ("harvest: a run that is still going is terminated", "harvest.sh", 'if [ "$OVER" = 0 ]; then', 'if false; then', "and is NOT terminated"),
    ("harvest: no terminate after a partial result", "harvest.sh", 'bash "$HERE/kill.sh" --run "$RUN"\nKRC=$?', 'KRC=0',
     "but still terminates the instance"),
    ("harvest: the evidence is not restored", "harvest.sh",
     'python3 -I "$HERE/extract-evidence.py" "$EC2_STATE_DIR/$RUN.result.txt" "$EC2_STATE_DIR/$RUN.evidence"', 'true',
     "restored the evidence byte for byte"),
    ("harvest: a run past its cap is left up", "harvest.sh",
     'if [[ $DEADLINE =~ ^[0-9]+$ ]] && [ "$(date +%s)" -gt "$DEADLINE" ]; then OVER=1; fi', ':', "and the instance is terminated anyway"),
    ("results: a failing --latest read has no fallback", "results.sh",
     '--latest --query Output --output text 2>&1)" && return 0\n    fi', '--latest --query Output --output text 2>&1)" && return 0\n        return 1\n    fi',
     "a failing --latest read falls back to the plain read"),
    ("results: the last read of an ended instance asks --latest first", "results.sh", "fetch plain && verify && GOT=1", "fetch && verify && GOT=1",
     "the last read asks for the buffered output"),
    ("results: a zero poll interval is accepted", "results.sh", '[[ $POLL =~ ^[1-9][0-9]*$ ]]', '[[ $POLL =~ ^[0-9]+$ ]]',
     "a zero poll interval is a usage error"),
    ("common: zero START polls are accepted", "common.sh", '[ "$EC2_START_POLLS" -ge 1 ] && [ "$EC2_TERM_POLLS" -ge 1 ]',
     '[ "$EC2_START_POLLS" -ge 0 ] && [ "$EC2_TERM_POLLS" -ge 1 ]', "zero START polls is refused"),
    ("kill: one look after the terminate", "kill.sh", 'for ((i = 1; i <= EC2_TERM_POLLS; i++)); do\n        LIVE_NOW=',
     'for ((i = 1; i <= 1; i++)); do\n        LIVE_NOW=', "an instance that lingers after the terminate is waited for"),
    ("launch: the quota is not checked", "launch.sh", "}\nquota_check\n", "}\n", "too little headroom refuses the launch"),
    ("launch: the quota headroom ignores what runs", "launch.sh", "exit (q - h >= n) ? 0 : 1", "exit (q >= n) ? 0 : 1", "too little headroom refuses the launch"),
    ("launch: a rehearsal keeps the real instance type", "launch.sh", "    EC2_TYPE=t3.micro\n", "    EC2_TYPE=\"$EC2_TYPE\"\n", "rehearse: on the cheapest type"),
    ("launch: a rehearsal is not dry", "launch.sh", 'header="${header//@REHEARSE_ENV@/DG_DRY=1 DG_REHEARSE=1}"', 'header="${header//@REHEARSE_ENV@/}"',
     "runs the guest script in dry mode"),
    ("launch: a repeated tag key is accepted", "launch.sh",
     'case "$TAG_KEYS" in *",${BASH_REMATCH[1]},"*) die "--tag key [${BASH_REMATCH[1]}] given twice" ;; esac', ':', "a repeated key is refused"),
    ("launch: the pack is not verified before launch", "launch.sh",
     'verify_pack || die "the script pack in the user-data does not restore remote-run.sh and report.py"', 'true',
     "a pack that does not restore the scripts is refused"),
    ("remote: a step has no ceiling of its own", "remote-run.sh", '[ "$cap" -ge "$left" ] || left="$cap"', ':', "a short step has its own ceiling"),
    ("remote: a failed run waits the full grace", "remote-run.sh", 'finish partial "$((DG_GRACE_MIN < 5 ? DG_GRACE_MIN : 5))"', 'finish partial',
     "a failed run re-prints for at most 5 minutes"),
    ("remote: a rehearsal never powers off", "remote-run.sh", '{ [ "$DG_DRY" = 1 ] && [ "$DG_REHEARSE" != 1 ]; }', '{ [ "$DG_DRY" = 1 ]; }',
     "remote power_off [DG_DRY=1 DG_REHEARSE=1]"),
    ("remote: a dry run ships no payload", "remote-run.sh", 'if [ "$DG_REHEARSE" = 1 ]; then', 'if false; then', "the dry compare ships a console-sized payload"),
    ("remote: curl loses its stall detection", "remote-run.sh", "--speed-limit 1000000 --speed-time 120 --retry 8 --retry-delay 10 --retry-connrefused -C - -o \"$MODEL.part\" \"$MODEL_URL\" >>",
     "--retry 8 --retry-delay 10 --retry-connrefused -C - -o \"$MODEL.part\" \"$MODEL_URL\" >>", "both curl commands carry stall detection"),
    ("results: no warning past the time cap", "results.sh", 'if [[ $DL =~ ^[0-9]+$ ]] && [ "$(date +%s)" -gt "$DL" ]; then', 'if false; then',
     "warns once the time cap has passed"),
    ("policy: the group is created without the project tag", "iam-policy.json",
     '"Condition": { "StringEquals": { "aws:RequestTag/Project": "mojo-dllm-cpu-parity", "aws:RequestedRegion": "us-east-2" } }\n    },\n    {\n      "Sid": "EndOnly',
     '"Condition": { "StringEquals": { "aws:RequestedRegion": "us-east-2" } }\n    },\n    {\n      "Sid": "EndOnly', "policy: the group creation is tag-scoped"),
    ("launch: Name tag is not validated", "launch.sh", '[[ $NAME =~ ^[A-Za-z0-9._:/@-]+$ ]] || die', 'true || die',
     "a Name tag with a space is refused"),
    # ---- the matrix additions: threads, ISA and topology lines, price lookup, quota families, ledger, budget, window
    ("matrix launch: threads 0 accepted", "launch.sh", '[ "$EC2_THREADS" -ge 1 ]', '[ "$EC2_THREADS" -ge 0 ]', "threads: [0] is refused"),
    ("matrix launch: threads above 512 accepted", "launch.sh", '[ "$EC2_THREADS" -le 512 ]', '[ "$EC2_THREADS" -le 5120 ]', "threads: [513] is refused"),
    ("matrix launch: threads never reach the user-data", "launch.sh", '    header="${header//@THREADS@/$EC2_THREADS}"\n', "",
     "threads: --threads reaches the user-data"),
    ("matrix launch: an arm64 type is only a message", "launch.sh", '*) die "$EC2_TYPE is $ITYPE_ARCH;', '*) say "$EC2_TYPE is $ITYPE_ARCH;',
     "arch: an arm64 type is refused"),
    ("matrix launch: a GPU type is only a message", "launch.sh", '*) die "$EC2_TYPE has a GPU', '*) say "$EC2_TYPE has a GPU', "gpu: a GPU type is refused"),
    ("matrix launch: the budget is never checked", "launch.sh", 'budget_check "$(effective_price)" "$EC2_MAX_MINUTES"', 'true',
     "budget: spent 4.50 plus a 1.00 worst case is over a 5 budget"),
    ("matrix launch: a launch opens no ledger row", "launch.sh", 'ledger_open "$RUN_ID" "$EC2_TYPE" "$(effective_price)" "$LAUNCH_AT" "$EC2_MAX_MINUTES"', 'true',
     "ledger: a launch writes one open row"),
    ("matrix launch: the looked-up price beats EC2_PRICE_PER_HOUR", "launch.sh",
     'if [ -z "$EC2_PRICE_PER_HOUR" ]; then\n    if PRICE_FOUND=', 'if true; then\n    if PRICE_FOUND=', "price: EC2_PRICE_PER_HOUR wins and nothing is looked up"),
    ("matrix price: the zero-price capacity block counts", "common.sh", "            if v > 0:\n", "            if True:\n", "price lookup: only a price of 0 must refuse"),
    ("matrix price: the operation filter is gone", "common.sh",
     '    if doc.get("product", {}).get("attributes", {}).get("operation") != "RunInstances":\n        continue\n', "",
     "price lookup: a non-RunInstances product is skipped"),
    ("matrix price: two prices pick one", "common.sh", "if len(seen) != 1:", "if len(seen) < 1:", "price lookup: two different prices must refuse"),
    ("matrix price: the default type has no built-in price", "common.sh", 'elif [ "$EC2_TYPE" = "$EC2_DEFAULT_TYPE" ]; then', "elif false; then",
     "price: the default type falls back to its built-in price"),
    ("matrix price: harvest prices the default type", "harvest.sh", 'load_run_env "$RUN"\n', "", "harvest: the cost line uses the run's own type and price"),
    ("matrix quota: G and VT counted as Standard", "common.sh", "printf 'L-DB2E81BA\\tG and VT\\n'", "printf 'L-1216C47A\\tstandard\\n'", "quota family: g5 is G and VT"),
    ("matrix quota: an unknown family is Standard", "common.sh", "        *) return 1 ;;\n    esac", "        *) printf 'L-1216C47A\\tstandard\\n' ;;\n    esac",
     "quota family: x2idn.16xlarge must be unknown"),
    ("matrix quota: every running instance counts", "launch.sh", '        [ "$(quota_for_type "$t" 2>/dev/null | cut -f1)" = "$code" ] || continue\n', "",
     "quota: the vCPU count comes from the type, and only the same family is counted"),
    ("matrix quota: the new run needs a fixed 16 vCPUs", "launch.sh", 'need="$ITYPE_VCPUS"', "need=16",
     "quota: the vCPU count comes from the type, and only the same family is counted"),
    ("matrix ledger: closing twice recomputes", "common.sh", '$1 == run && $6 == "" && $4 ~ /^[0-9]+$/ {', '$1 == run && $4 ~ /^[0-9]+$/ {',
     "ledger: a row closed long ago is not recomputed"),
    ("matrix ledger: an open run counts nothing", "common.sh", "open += $3 * $5 / 60", "open += 0", "budget: an open run counts at its worst case"),
    ("matrix ledger: a closed run with no cost is ignored", "common.sh", "spent += $8; else unknown++; next }", "spent += $8; next }",
     "budget: a past run with no price refuses too"),
    ("matrix ledger: kill never closes the row", "kill.sh",
     '                ledger_close "$r"\n', "                :\n",
     "kill: closes the ledger row once the instance is gone"),
    ("matrix ledger: the report shows no worst case", "ledger.sh", 'printf "%.2f", p * m / 60', 'printf "%.2f", p * m',
     "ledger.sh: counts the worst case of an open run"),
    ("matrix ledger: the report swaps spent and open", "ledger.sh", '"$spent" "$open" "$committed"', '"$open" "$spent" "$committed"',
     "ledger.sh: totals the closed cost"),
    ("matrix budget: no price passes", "common.sh", '[[ $price =~ ^[0-9]+(\\.[0-9]+)?$ ]] || die "cannot check the budget', 'true || die "cannot check the budget',
     "budget: no known price refuses"),
    ("matrix budget: a run with no price in the ledger passes", "common.sh", '[ "$unk" = 0 ] || die', 'true || die',
     "budget: a past run with no price refuses too"),
    ("matrix budget: always fits", "common.sh", "'BEGIN { exit (s + o + w <= b) ? 0 : 1 }'", "'BEGIN { exit 0 }'",
     "budget: spent 4.50 plus a 1.00 worst case is over a 5 budget"),
    ("matrix budget: a non-numeric budget passes", "common.sh", '[[ $EC2_BUDGET_USD =~ ^[0-9]+(\\.[0-9]+)?$ ]] || die', 'true || die',
     "budget: a non-numeric budget is refused"),
    ("matrix budget: the window is ignored", "common.sh", '[ "$end" -le $((first + 10#$EC2_WINDOW_HOURS * 3600)) ] ||', "true ||",
     "window: 80 hours after the first launch is outside a 72 hour window"),
    ("matrix budget: the window ignores the cap", "common.sh", 'end=$(($(date +%s) + cap * 60))', "end=$(date +%s)",
     "window: 70 hours in, a 4 hour cap would end past hour 72"),
    ("matrix remote: threads are not cut to the CPUs", "remote-run.sh", '[ "$DG_THREADS" -le "$cpus" ] || DG_THREADS="$cpus"', ":",
     "remote threads: more threads than CPUs is cut to the CPU count"),
    ("matrix remote: zero threads accepted", "remote-run.sh", '[ "$DG_THREADS" -ge 1 ] || { con "DGERR DG_THREADS must be at least 1"; return 1; }', ":",
     "remote threads: zero is refused"),
    ("matrix remote: main drops the isa line", "remote-run.sh", '    res "$(isa_line)"\n', "", "remote main: the console block carries the isa line"),
    ("matrix remote: main drops the topology line", "remote-run.sh", '    res "$(topology_line)"\n', "", "remote main: and the topology line"),
    ("matrix remote: vnni is not tracked", "remote-run.sh", "for f in avx2 avx512f avx512_vnni avx_vnni", "for f in avx2 avx512f avx_vnni",
     "isa: x86 lists the vector flags that matter"),
    ("matrix remote: an empty isa prints an empty list", "remote-run.sh", "else printf 'isa: none of the tracked flags\\n'; fi", "else printf 'isa: \\n'; fi",
     "isa: a CPU with none of them says none"),
    ("matrix remote: topology reads the wrong socket key", "remote-run.sh", "s/^Socket(s): *//p", "s/^Sockets: *//p", "topology: sockets, cores, threads per core, NUMA nodes"),
    ("matrix remote: a missing lscpu prints empty numbers", "remote-run.sh",
     ['|| { echo "topology: unknown"; return 0; }', 'if [ -n "$s" ] && [ -n "$c" ] && [ -n "$t" ] && [ -n "$n" ]; then'],
     ["|| true", "if true; then"], "topology: no lscpu says unknown"),
    ("matrix kill: another region closes the row", "kill.sh", 'if [ -n "$reg" ] && [ "$reg" != "$EC2_REGION" ]; then', "if false; then",
     "kill: another region does not close the row"),
    ("matrix launch: an accelerator type is only a message", "launch.sh", "inf* | trn* | dl* | f1*) die", "inf* | trn* | dl* | f1*) say",
     "accelerator: an Inferentia type is refused"),
    ("matrix launch: an unreadable type goes on with --go", "launch.sh", 'elif [ "$GO" = 1 ]; then\n    die "cannot read', 'elif false; then\n    die "cannot read',
     "type info: and says the checks cannot run"),
    ("matrix launch: a price of 0 passes", "launch.sh", "'BEGIN { exit (p > 0) ? 0 : 1 }'", "'BEGIN { exit 0 }'",
     "price: EC2_PRICE_PER_HOUR [0] is refused"),
    ("matrix price: the locale is the caller's", "common.sh", "export LC_ALL=C\n", "", "locale: common.sh reads and writes numbers in C"),
    ("matrix remote: the model comes from a moving branch", "remote-run.sh", 'resolve/$MODEL_REVISION/', "resolve/main/", "provenance: the model comes from the pinned revision"),
    ("matrix remote: the reference gets no provenance file", "remote-run.sh", ' --model-provenance "$PROVENANCE"', "", "provenance: the reference phase is given the provenance file"),
    ("matrix remote: the provenance file is never written", "remote-run.sh", '    [ "$DG_DRY" = 1 ] || write_provenance\n', "", "provenance: and the reference phase writes it first"),
    ("matrix remote: the provenance names another revision", "remote-run.sh", '"revision": "%s"', '"revision": "main"', "provenance: the file carries what parity.py reads"),
    ("matrix policy: the price list is not allowed", "iam-policy.json", '"Action": "pricing:GetProducts",', '"Action": "ssm:GetParameter",',
     "policy: covers every ec2 and pricing call in the scripts"),
    ("matrix policy: instance types cannot be described", "iam-policy.json", '        "ec2:DescribeInstanceTypes",\n', "",
     "policy: covers every ec2 and pricing call in the scripts"),
]


def sha(path: pathlib.Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def run_selftest(tree: pathlib.Path) -> tuple[str, list[str]]:
    try:
        env = dict(os.environ, DG_REAL_REPO=str(HERE.parent.parent))  # the copy sits in /tmp: tell it where the repo is
        r = subprocess.run(["bash", str(tree / "selftest.sh")], capture_output=True, text=True, timeout=300, env=env)
    except subprocess.TimeoutExpired:
        return "TIMEOUT", []
    fails = [ln[6:].strip() for ln in r.stdout.splitlines() if ln.startswith("FAIL")]
    ran = [ln for ln in r.stdout.splitlines() if ln.startswith("selftest:")]
    return ("PASS" if r.returncode == 0 else "RED") + (" " + ran[-1] if ran else " (no summary line)"), fails


def main() -> int:
    before = {f: sha(HERE / f) for f in FILES}
    bad = 0
    with tempfile.TemporaryDirectory() as tmp:
        base = pathlib.Path(tmp)
        pristine = base / "pristine"
        pristine.mkdir()
        for f in FILES:
            shutil.copy2(HERE / f, pristine / f)
        status, fails = run_selftest(pristine)
        print(f"control (pristine copy): {status}")
        if not status.startswith("PASS"):
            print("!! the pristine copy is not green; stopping", fails[:5])
            return 1
        for i, (name, fname, old, new, want) in enumerate(M):
            if sys.argv[1:] and not any(a in name for a in sys.argv[1:]):
                continue
            tree = base / f"m{i}"
            tree.mkdir()
            for f in FILES:
                shutil.copy2(pristine / f, tree / f)
            target = tree / fname
            text = target.read_text()
            pairs = list(zip(old, new)) if isinstance(old, list) else [(old, new)]
            counts = [text.count(o) for o, _ in pairs]
            if any(c != 1 for c in counts):
                print(f"!! {name}: anchor occurs {counts} times in {fname}, not once; mutant not applied")
                bad += 1
                continue
            for o, n in pairs:
                text = text.replace(o, n)
            target.write_text(text)
            if target.read_text() == (pristine / fname).read_text():
                print(f"!! {name}: the mutation did not change the file")
                bad += 1
                continue
            status, fails = run_selftest(tree)
            hit = [f for f in fails if want in f]
            verdict = "KILLED" if hit else ("SURVIVED" if status.startswith("PASS") else "RED-BUT-NOT-BY-THE-NAMED-TEST")
            if verdict != "KILLED":
                bad += 1
            print(f"{verdict:8s} {name}  [{len(fails)} red; named test: {'yes' if hit else 'no'}; {status}]")
            if verdict != "KILLED" and fails:
                print("         red:", "; ".join(fails[:4]))
            shutil.rmtree(tree)
    after = {f: sha(HERE / f) for f in FILES}
    print("tree under test unchanged:", before == after)
    print(f"mutants: {len(M)}, not killed by the named test: {bad}")
    return 0 if bad == 0 and before == after else 1


if __name__ == "__main__":
    sys.exit(main())
