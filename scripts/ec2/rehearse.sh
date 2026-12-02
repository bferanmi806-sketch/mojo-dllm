#!/usr/bin/env bash
# rehearse.sh: run remote-run.sh in an Ubuntu 24.04 container, as root, with the real network, up to a named step.
# It is the closest local copy of what the instance does: the same apt packages, the same uv, the same Mojo and llama.cpp
# builds at the same sha. The model download starts in the background like on the instance; this script stops it at the end.
#
#   bash rehearse.sh [STEP] [SHA]      STEP default build-llama.cpp (the last step before the model is needed)
#
# Touches: a podman container (removed at the end), $REHEARSAL_DIR (default ~/rehearsal-dg; delete it afterwards, it
# holds a clone, two builds and part of a 16.8 GB model). No AWS, no credentials, nothing outside that directory.
# The container gets 10 CPUs (a quota; nproc still says 12) and 16 GB of RAM at most: a runaway build is killed there, not on the desktop.
# Log: $REHEARSAL_DIR/rehearse.log, marker: $REHEARSAL_DIR/rehearse.status (done rc=N).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 2
STEP="${1:-build-llama.cpp}"
SHA="${2:-}"
DIR="${REHEARSAL_DIR:-$HOME/rehearsal-dg}"
export SUPPRESS_BOLTDB_WARNING=1
[[ $STEP =~ ^[a-z0-9.-]+$ ]] || { echo "odd step name" >&2; exit 2; }
if [ -z "$SHA" ]; then
    REMOTE_MAIN="$(git ls-remote https://github.com/dllm-labs/mojo-dllm.git refs/heads/main)" || { echo "git ls-remote failed" >&2; exit 1; }
    SHA="${REMOTE_MAIN%%[[:space:]]*}"
fi
[[ $SHA =~ ^[0-9a-f]{40}$ ]] || { echo "odd sha [$SHA]" >&2; exit 2; }
mkdir -p "$DIR/dg" || exit 1
cp "$HERE/remote-run.sh" "$HERE/report.py" "$DIR/" || exit 1
cp "$HERE/report.py" "$DIR/dg/report.py" || exit 1
: >"$DIR/console.txt"
rm -f "$DIR/rehearse.status"
echo "rehearsal: sha $SHA, stopping after step $STEP, work dir $DIR"
podman run --rm --name dg-rehearsal --cpus 10 --memory 16g --memory-swap 16g \
    -v "$DIR:/work" \
    -e DG_RUN_ID=rehearsal -e DG_SHA="$SHA" -e DG_GRACE_MIN=0 -e DG_MAX_MIN=240 -e DG_NO_POWEROFF=1 \
    -e DG_WORK=/work/dg -e DG_CONSOLE=/work/console.txt -e DG_LOG=/work/dg-run.log -e DG_STOP_AFTER_STEP="$STEP" \
    -e DG_INSTANCE_TYPE=rehearsal-container \
    docker.io/library/ubuntu:24.04 bash /work/remote-run.sh >"$DIR/rehearse.log" 2>&1
rc=$?
echo "done rc=$rc" >"$DIR/rehearse.status"
echo "container exited rc=$rc; model bytes so far: $(stat -c %s "$DIR/dg/models/"*.part 2>/dev/null || echo none)"
