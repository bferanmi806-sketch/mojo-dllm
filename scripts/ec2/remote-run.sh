#!/usr/bin/env bash
# remote-run.sh: runs ON the instance, as root, from the cloud-init user-data that launch.sh builds. Not for your machine.
# Build mojo-dllm and the llama.cpp reference at pinned commits, write the reference canvas logits for every
# DG_PROMPTS case, run mojo-dllm's four variants per case through bench/dg_candidate.py (the receipts the compare phase
# requires), run `parity.py --phase compare`, print the metrics and the evidence file on the serial console, power off.
# The console is the only way out: the instance has no inbound access and no credentials.
# Environment (set by the user-data header): DG_RUN_ID DG_SHA DG_THREADS DG_GRACE_MIN DG_MAX_MIN DG_REPO_URL DG_INSTANCE_TYPE
# Time: the instance's own timer powers it off DG_MAX_MIN minutes after boot. Every step and pass is cut off before that,
# leaving DG_GRACE_MIN minutes to print the result (budget_left), so a hung step costs a partial result, not the result.
# DG_DRY=1 replaces every heavy step with a line saying so; selftest.sh uses it to check the console contract.
# Rehearsal in a container: DG_STOP_AFTER_STEP=<step name> ends the run, with a partial result, after that step;
# DG_NO_POWEROFF=1 prints instead of shutting down; DG_CONSOLE and DG_WORK point at plain files.
set -uo pipefail
DG_RUN_ID="${DG_RUN_ID:?DG_RUN_ID not set}"
DG_SHA="${DG_SHA:?DG_SHA not set}"
DG_THREADS="${DG_THREADS:-$(nproc)}"
DG_GRACE_MIN="${DG_GRACE_MIN:-30}"
DG_MAX_MIN="${DG_MAX_MIN:-240}"
DG_PASS_TIMEOUT="${DG_PASS_TIMEOUT:-1200}"
DG_BUDGET_MARGIN="${DG_BUDGET_MARGIN:-120}"
DG_REPO_URL="${DG_REPO_URL:-https://github.com/dllm-labs/mojo-dllm.git}"
DG_INSTANCE_TYPE="${DG_INSTANCE_TYPE:-unknown}"
DG_WORK="${DG_WORK:-/opt/dg}"
DG_LOG="${DG_LOG:-/var/log/dg-run.log}"
DG_CONSOLE="${DG_CONSOLE:-/dev/ttyS0}"
DG_DRY="${DG_DRY:-0}"
DG_NAP="${DG_NAP:-120}"
DG_STOP_AFTER_STEP="${DG_STOP_AFTER_STEP:-}"
DG_NO_POWEROFF="${DG_NO_POWEROFF:-0}"
DG_REHEARSE="${DG_REHEARSE:-0}" # with DG_DRY=1: really power off, and ship a console-sized evidence payload (launch.sh --rehearse)
DONE=0
STEM=diffusiongemma-26B-A4B-it-Q4_K_M
# The measured bound (bench/checks/2026-11-05-dg-sensitivity.json) pins the model by this repository, revision and LFS oid.
MODEL_REPO=unsloth/diffusiongemma-26B-A4B-it-GGUF
MODEL_REVISION=f4183a2c7a354128d02545752303c4354d165bf0
MODEL_URL="https://huggingface.co/$MODEL_REPO/resolve/$MODEL_REVISION/$STEM.gguf"
MODEL_BYTES=16806810208
MODEL_SHA256=24523b6c833c9ce9f5f34f9b333ab1517d73d6f1e76a103645353114c8028bc5
REPO="$DG_WORK/repo"
LLAMA="$DG_WORK/llama.cpp-dg"
MODEL="$DG_WORK/models/$STEM.gguf"
PROVENANCE="$DG_WORK/models/$STEM.provenance.json"
OUT="$REPO/build/dg-parity/$STEM"
UV="${DG_UV:-/opt/uvenv/bin/uv}"
DL_STATE=none # none, running or finished: the model download that starts beside the toolchain steps
DL_PID=""
REV=""
EVIDENCE_MAX=30000
RES="$DG_WORK/result.lines"
FAILED=0
mkdir -p "$DG_WORK" "$(dirname "$DG_LOG")" || exit 1
: >"$RES"
export PATH="/opt/uvenv/bin:$PATH" SUPPRESS_BOLTDB_WARNING=1 HOME="${HOME:-/root}"

power_off() {
    if [ "$DG_NO_POWEROFF" = 1 ] || { [ "$DG_DRY" = 1 ] && [ "$DG_REHEARSE" != 1 ]; }; then echo "would power off now" >>"$DG_LOG"; else shutdown -h now; fi
}
con() { printf '%s\n' "$1" >>"$DG_CONSOLE"; }
say() {
    local m
    m="$(date '+%T') $*"
    printf '%s\n' "$m" >>"$DG_LOG"
    con "DGLOG ${m:0:200}"
}
res() { printf '%s\n' "$1" >>"$RES"; }

# isa_line: the vector flags that decide which kernel a CPU runs (mojo-dllm's VNNI or pmaddubsw path, llama.cpp's repack
# variant), in a fixed order, so results from different chips read the same way. DG_CPUINFO replaces /proc/cpuinfo (tests).
isa_line() {
    local f present="" flags
    flags=" $(sed -n 's/^flags[[:space:]]*:[[:space:]]*//p' "${DG_CPUINFO:-/proc/cpuinfo}" | head -n 1) "
    for f in avx2 avx512f avx512_vnni avx_vnni avx512_bf16 amx_tile amx_int8 amx_bf16; do
        [[ $flags == *" $f "* ]] && present+="$f "
    done
    if [ -n "$present" ]; then printf 'isa: %s\n' "${present% }"; else printf 'isa: none of the tracked flags\n'; fi
}

# topology_line: sockets, cores, threads per core and NUMA nodes, which is what a thread count means on this machine.
# DG_LSCPU_CMD replaces lscpu (tests).
topology_line() {
    local out s c t n
    out="$("${DG_LSCPU_CMD:-lscpu}" 2>/dev/null)" || { echo "topology: unknown"; return 0; }
    s="$(sed -n 's/^Socket(s): *//p' <<<"$out" | head -n 1)"
    c="$(sed -n 's/^Core(s) per socket: *//p' <<<"$out" | head -n 1)"
    t="$(sed -n 's/^Thread(s) per core: *//p' <<<"$out" | head -n 1)"
    n="$(sed -n 's/^NUMA node(s): *//p' <<<"$out" | head -n 1)"
    if [ -n "$s" ] && [ -n "$c" ] && [ -n "$t" ] && [ -n "$n" ]; then
        printf 'topology: sockets=%s cores_per_socket=%s threads_per_core=%s numa_nodes=%s\n' "$s" "$c" "$t" "$n"
    else
        echo "topology: unknown"
    fi
}

# Everything below reaches shell arithmetic or a command line, and arithmetic runs text such as a[$(cmd)]. Refuse
# anything but plain numbers, a plain run id and a 40-hex sha before the first use.
validate_env() {
    local v
    for v in DG_THREADS DG_GRACE_MIN DG_MAX_MIN DG_NAP DG_PASS_TIMEOUT DG_BUDGET_MARGIN; do
        [[ ${!v} =~ ^[0-9]+$ ]] || { con "DGERR $v is not a number: ${!v:0:40}"; return 1; }
    done
    [ "$DG_THREADS" -ge 1 ] || { con "DGERR DG_THREADS must be at least 1"; return 1; }
    local cpus
    cpus="$(nproc)"
    [ "$DG_THREADS" -le "$cpus" ] || DG_THREADS="$cpus" # more threads than CPUs only adds contention
    [[ $DG_RUN_ID =~ ^[A-Za-z0-9._-]+$ ]] || { con "DGERR odd DG_RUN_ID: ${DG_RUN_ID:0:40}"; return 1; }
    [[ $DG_SHA =~ ^[0-9a-f]{40}$ ]] || { con "DGERR odd DG_SHA: ${DG_SHA:0:50}"; return 1; }
    return 0
}

# Seconds until the last moment work may still run: the cap, minus the grace period for printing, minus a margin for
# boot time before this script started. Zero or less means no new work.
budget_left() { echo $((DG_MAX_MIN * 60 - DG_GRACE_MIN * 60 - DG_BUDGET_MARGIN - SECONDS)); }

# Any exit before the result was printed (a crash, a signal, an unset variable) prints what exists and powers off,
# instead of leaving a paid instance idle until the timer.
on_exit() {
    local rc=$?
    [ "$DONE" = 1 ] && return 0
    DONE=1
    res "FAIL: remote-run exited early (rc=$rc)"
    emit_block partial
    power_off
}

# One block per call (STATUS running while work goes on, complete or partial in the last one): BEGIN, the body with a DGR prefix, END with the body's line count and sha256.
# results.sh re-derives both, so a copy damaged on the serial line is skipped, never believed.
emit_block() {
    local tmp="$DG_WORK/block.txt" n sum
    { printf 'STATUS: %s\n' "$1"; tr '\t' ' ' <"$RES"; } | LC_ALL=C tr -cd '\n\40-\176' | sed -e 's/ *$//' -e '/^$/d' >"$tmp"
    n="$(wc -l <"$tmp")"
    sum="$(sha256sum <"$tmp" | cut -d' ' -f1)"
    {
        printf 'DGR ==== BEGIN %s ====\n' "$DG_RUN_ID"
        sed 's/^/DGR /' "$tmp"
        printf 'DGR ==== END %s n=%s sha256=%s ====\n' "$DG_RUN_ID" "$n" "$sum"
    } >>"$DG_CONSOLE"
}

# Print the result again every DG_NAP seconds for DG_GRACE_MIN minutes, so a reader that comes late (or reads a
# damaged copy) still finds an intact one in the last 64 KB of the console, then power off.
finish() { # <status> [grace minutes]
    local grace="${2:-$DG_GRACE_MIN}" end
    end=$((SECONDS + grace * 60))
    emit_block "$1"
    DONE=1
    say "DONE status=$1; powering off after up to $grace min of re-printing"
    while [ "$SECONDS" -lt "$end" ]; do
        sleep "$DG_NAP"
        emit_block "$1"
    done
    power_off
}

fail() {
    FAILED=1
    say "!! $*"
    res "FAIL: $*"
    local l
    while IFS= read -r l; do con "DGERR ${l:0:200}"; done < <(tail -n 25 "$DG_LOG")
    finish partial "$((DG_GRACE_MIN < 5 ? DG_GRACE_MIN : 5))" # a failed run has nothing to wait for: the reader sees the final block at once
    exit 1
}

# The model download needs the network and the build needs the CPU, so they run together. A failed download ends the run at
# the next step instead of after the build.
dl_start() {
    local left
    [ "$DG_DRY" = 1 ] && return 0
    [ "$DL_STATE" = none ] || return 0
    command -v curl >/dev/null 2>&1 || return 0 # an image without curl: phase_pkgs calls this again once apt has installed it
    left="$(budget_left)"
    [ "$left" -gt 0 ] || return 0
    [ "$left" -le 2400 ] || left=2400
    mkdir -p "$(dirname "$MODEL")"
    timeout --kill-after=30 "$left" curl -fsSL --connect-timeout 30 --speed-limit 1000000 --speed-time 120 --retry 8 --retry-delay 10 --retry-connrefused -C - -o "$MODEL.part" "$MODEL_URL" >>"$DG_LOG" 2>&1 &
    DL_PID=$!
    DL_STATE=running
    say "model download started in the background"
}

dl_poll() {
    local rc=0
    [ "$DL_STATE" = running ] || return 0
    kill -0 "$DL_PID" 2>/dev/null && return 0
    wait "$DL_PID" || rc=$?
    DL_STATE=finished
    [ "$rc" -eq 0 ] || fail "model download failed (rc=$rc; 124 means it ran out of time)"
    say "model download finished"
}

# Seconds a step may take at most, on top of the run's own budget: a step that hangs costs its cap, not the whole run.
step_cap() {
    case "$1" in
        apt-update) echo 300 ;;
        apt-install) echo 600 ;;
        uv-sync) echo 900 ;;
        uv-venv | uv-install) echo 300 ;;
        clone | checkout) echo 600 ;;
        build-*) echo 1200 ;;
        reference-outputs) echo 4200 ;;
        model-download) echo 1800 ;;
        *) echo 99999 ;;
    esac
}

# step <name> <command...>: output goes to the log; a failing step ends the run with a partial result.
step() {
    local name="$1" t0=$SECONDS cap
    shift
    dl_poll
    if [ "$DG_DRY" = 1 ]; then
        say "DRY $name"
        return 0
    fi
    local left
    left="$(budget_left)"
    [ "$left" -gt 0 ] || fail "time budget exhausted before step $name"
    cap="$(step_cap "$name")"
    [ "$cap" -ge "$left" ] || left="$cap"
    say "step $name (at most $left s)"
    timeout --kill-after=30 "$left" "$@" >>"$DG_LOG" 2>&1 || fail "step $name failed (rc=$?; 124 means it ran out of time)"
    say "step $name ok in $((SECONDS - t0)) s"
    if [ "$name" = "$DG_STOP_AFTER_STEP" ]; then
        res "rehearsal: stopped after step $name"
        finish partial
        exit 0
    fi
}

phase_pkgs() {
    export DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1
    step apt-update bash -c 'for i in 1 2 3 4 5; do apt-get -o DPkg::Lock::Timeout=600 update -q && exit 0; sleep 15; done; exit 1'
    step apt-install apt-get -o DPkg::Lock::Timeout=600 install -y -q --no-install-recommends \
        build-essential cmake git curl ca-certificates python3 python3-venv time xz-utils
    dl_start
    step uv-venv python3 -m venv /opt/uvenv
    step uv-install /opt/uvenv/bin/pip install --quiet "uv==0.9.7"
}

phase_clone() {
    step clone git clone -q "$DG_REPO_URL" "$REPO"
    step checkout git -C "$REPO" checkout -q --detach "$DG_SHA"
    [ "$DG_DRY" = 1 ] && return 0
    local head
    head="$(git -C "$REPO" rev-parse HEAD)" || fail "git rev-parse failed"
    [ "$head" = "$DG_SHA" ] || fail "HEAD is $head, expected $DG_SHA"
}

phase_model() {
    mkdir -p "$(dirname "$MODEL")"
    local size got rc=0
    if [ "$DL_STATE" = running ]; then
        say "waiting for the model download"
        wait "$DL_PID" || rc=$?
        DL_STATE=finished
        [ "$rc" -eq 0 ] || fail "model download failed (rc=$rc; 124 means it ran out of time)"
        say "model download finished"
    elif [ "$DL_STATE" = none ]; then
        step model-download curl -fsSL --connect-timeout 30 --speed-limit 1000000 --speed-time 120 --retry 8 --retry-delay 10 --retry-connrefused -C - -o "$MODEL.part" "$MODEL_URL"
    fi
    [ "$DG_DRY" = 1 ] && return 0
    size="$(stat -c %s "$MODEL.part")" || fail "cannot stat the model"
    [ "$size" = "$MODEL_BYTES" ] || fail "model is $size bytes, expected $MODEL_BYTES"
    got="$(sha256sum "$MODEL.part" | cut -d' ' -f1)"
    [ "$got" = "$MODEL_SHA256" ] || fail "model sha256 is $got, expected $MODEL_SHA256"
    mv "$MODEL.part" "$MODEL" || fail "cannot move the model into place"
    res "model sha256: $got"
}

# The identity parity.py records for the model. With this file it records the repository, revision and LFS oid, which is what
# the measured bound holds; without it it records a sha256 and the compare refuses ("model_identity differs"). Size and sha256
# were checked by phase_model, which a failure there ends before this phase runs.
write_provenance() {
    mkdir -p "$(dirname "$PROVENANCE")" || fail "cannot create the model folder"
    printf '{"repository": "%s", "revision": "%s", "filename": "%s.gguf", "declared_hf_lfs_oid": "%s", "verified_bytes": %s}\n' \
        "$MODEL_REPO" "$MODEL_REVISION" "$STEM" "$MODEL_SHA256" "$MODEL_BYTES" >"$PROVENANCE" || fail "cannot write $PROVENANCE"
}

# The binary has to come from the sha this run was asked to test: its stamp is the first 12 characters of it.
check_stamp() {
    local ver
    ver="$(build/mojo-dllm --version 2>&1)" || fail "build/mojo-dllm --version failed"
    REV="$(sed -n 's/^commit: //p' <<<"$ver")"
    [ "$REV" = "${DG_SHA:0:12}" ] || fail "build/mojo-dllm is stamped [$REV], expected ${DG_SHA:0:12}"
    res "mojo-dllm stamp: $REV"
}

phase_build() {
    cd "$REPO" 2>/dev/null || [ "$DG_DRY" = 1 ] || fail "cannot enter $REPO"
    step uv-sync "$UV" sync --frozen --group fixtures
    step build-mojo-dllm bash scripts/build.sh
    step build-llama.cpp env DG_LLAMA_SRC="$LLAMA" DG_JOBS="$(nproc)" bash scripts/build_dg_ref.sh
    [ "$DG_DRY" = 1 ] && return 0
    check_stamp
}

# The reference side: every case of DG_PROMPTS, five outputs each (parity.py --phase ref).
phase_reference() {
    cd "$REPO" 2>/dev/null || [ "$DG_DRY" = 1 ] || fail "cannot enter $REPO"
    local t0=$SECONDS
    [ "$DG_DRY" = 1 ] || write_provenance
    step reference-outputs "$UV" run --frozen --only-group fixtures python bench/parity.py \
        --arch diffusion-gemma --phase ref --model "$MODEL" --model-provenance "$PROVENANCE" --llama-src "$LLAMA" --threads "$DG_THREADS"
    res "reference phase: $((SECONDS - t0)) s"
    [ "$DG_DRY" = 1 ] && return 0
    res "mojo-dllm binary sha256: $(sha256sum build/mojo-dllm | cut -c1-16)"
    res "llama.cpp commit: $(git -C "$LLAMA" rev-parse HEAD)"
}

# One logits pass of mojo-dllm, run through bench/dg_candidate.py: it fills in the case's token lists, runs the binary and
# writes the execution receipt that `parity.py --phase compare` requires (docs/correctness.md, DiffusionGemma).
mojo_pass() { # <case dir> <variant>
    local d="$1" v="$2" rc t0=$SECONDS tf rss left tmo c
    local -a args=()
    c="$(basename "$d")"
    tf="$DG_WORK/time-$c-$v.txt"
    case "$v" in *-sc) args+=(--prev '{prev}' --prev-temp-inv '{prev_temp_inv}') ;; esac
    left="$(budget_left)"
    if [ "$left" -lt 120 ]; then
        res "SKIP: $c $v (time budget exhausted, ${left}s left)"
        FAILED=1
        return 0
    fi
    tmo=$((left < DG_PASS_TIMEOUT ? left : DG_PASS_TIMEOUT))
    /usr/bin/time -v -o "$tf" timeout --kill-after=30 "$tmo" "$UV" run --frozen --only-group fixtures python bench/dg_candidate.py "$d" \
        --model "$MODEL" --variant "$v" --candidate-revision "$REV" -- build/mojo-dllm logits --model '{model}' --path '{path}' \
        --tokens '{prompt_csv},{canvas_csv}' --rows '{rows_csv}' --out '{out}' --threads "$DG_THREADS" "${args[@]}" >>"$DG_LOG" 2>&1
    rc=$?
    rss="$(awk '/Maximum resident/{printf "%.2f", $6/1048576}' "$tf" 2>/dev/null)"
    res "$c $v: rc=$rc wall=$((SECONDS - t0))s peak_rss_gib=${rss:-?}"
    if [ "$rc" -ne 0 ]; then
        rm -f "$d/$v.mojo.f32" "$d/$v.mojo.receipt.json"
        res "FAIL: $c $v rc=$rc"
        FAILED=1
        return 0
    fi
    # dg_candidate writes the receipt last and only after it checked the output size: no receipt means no usable pass
    if [ ! -s "$d/$v.mojo.receipt.json" ] || [ ! -s "$d/$v.mojo.f32" ]; then
        rm -f "$d/$v.mojo.f32" "$d/$v.mojo.receipt.json"
        res "FAIL: $c $v wrote no receipt"
        FAILED=1
    fi
}

phase_mojo() {
    if [ "$DG_DRY" = 1 ]; then
        res "case0 unified: dry run, nothing executed"
        return 0
    fi
    cd "$REPO" 2>/dev/null || fail "cannot enter $REPO"
    local d c v lines l
    for d in "$OUT"/case*; do
        [ -f "$d/case.json" ] || fail "$d has no case.json"
        c="$(basename "$d")"
        for v in unified cached unified-sc cached-sc; do
            say "$c $v"
            mojo_pass "$d" "$v"
        done
        lines="$("$UV" run --frozen --only-group fixtures python "$DG_WORK/report.py" "$OUT" "$REPO" "$c" 2>&1)" || FAILED=1
        while IFS= read -r l; do res "$l"; done <<<"$lines"
        emit_block running
    done
}

# The evidence file the compare phase wrote, xz-compressed and base64 on the console (the only way out), after its size
# and sha256, so the machine that launched the run can restore it byte for byte and check it. A file too big for one console block is not shipped.
ship_evidence() { # <file>
    local f="$1" raw sum enc="$DG_WORK/evidence.b64" n l
    raw="$(stat -c %s "$f")" || { res "evidence: cannot stat $f"; return 0; }
    sum="$(sha256sum "$f" | cut -d' ' -f1)"
    xz -9e -c "$f" | base64 -w 76 >"$enc"
    n="$(stat -c %s "$enc")"
    if [ "$n" -gt "$EVIDENCE_MAX" ]; then
        res "evidence: $(basename "$f") is $raw bytes, $n encoded; over the $EVIDENCE_MAX the console block can hold, not shipped"
        return 0
    fi
    res "evidence: $(basename "$f") bytes=$raw sha256=$sum encoded=$n (xz, base64)"
    while IFS= read -r l; do res "EV $l"; done <"$enc"
}

phase_compare() {
    if [ "$DG_DRY" = 1 ]; then
        res "compare: dry run, nothing executed"
        if [ "$DG_REHEARSE" = 1 ]; then # a console-sized payload: proves a block of that size survives the serial line
            head -c 21000 /dev/urandom >"$DG_WORK/rehearsal-evidence.bin"
            ship_evidence "$DG_WORK/rehearsal-evidence.bin"
        fi
        return 0
    fi
    if [ "$FAILED" != 0 ]; then
        res "compare: not run, an earlier step failed or was skipped"
        return 0
    fi
    cd "$REPO" 2>/dev/null || fail "cannot enter $REPO"
    local left out rc wrote f l
    left="$(budget_left)"
    if [ "$left" -lt 60 ]; then
        res "SKIP: compare (time budget exhausted, ${left}s left)"
        FAILED=1
        return 0
    fi
    say "compare"
    out="$(timeout --kill-after=10 "$left" "$UV" run --frozen --only-group fixtures python bench/parity.py --arch diffusion-gemma --phase compare --model "$MODEL" 2>&1)"
    rc=$?
    printf '%s\n' "$out" >>"$DG_LOG"
    if [ "$rc" -ne 0 ]; then
        # A refusal is a result (the numbers are outside the bound), not a failure of the run: the lines above stay valid.
        res "compare: refused (rc=$rc)"
        while IFS= read -r l; do res "compare: ${l:0:200}"; done < <(tail -n 8 <<<"$out")
        return 0
    fi
    wrote="$(/usr/bin/grep -m1 '^wrote bench/parity/' <<<"$out")" || wrote=""
    f="$REPO/${wrote#wrote }"
    if [ -z "$wrote" ] || [ ! -s "$f" ]; then
        res "compare: exit 0 but no evidence file was written ([${wrote:0:120}])"
        FAILED=1
        return 0
    fi
    res "compare: ok, ${wrote}"
    ship_evidence "$f"
}

main() {
    validate_env || { [ "$DG_DRY" = 1 ] || power_off; DONE=1; exit 1; }
    if ! printf 'DGRUN BEGIN %s\n' "$DG_RUN_ID" >>"$DG_CONSOLE"; then
        [ "$DG_DRY" = 1 ] || power_off
        exit 1
    fi
    res "run: $DG_RUN_ID"
    res "sha: $DG_SHA"
    res "instance type: $DG_INSTANCE_TYPE, threads: $DG_THREADS"
    res "cpu: $(lscpu 2>/dev/null | sed -n 's/^Model name: *//p' | head -n 1)"
    res "$(isa_line)"
    res "$(topology_line)"
    dl_start
    phase_pkgs
    phase_clone
    phase_build
    phase_model
    phase_reference
    phase_mojo
    phase_compare
    if [ "$FAILED" = 0 ]; then finish complete; else finish partial; fi
}
trap on_exit EXIT
# DG_SOURCE_ONLY=1 loads the functions without running them (selftest.sh drives them one at a time).
[ "${DG_SOURCE_ONLY:-0}" = 1 ] || main
