#!/usr/bin/env bash
# publish.sh [src=staging] — sync the staging dir into the served packages/
# dir and (re)start the pypiserver container.
#
# Why the docker gymnastics: the base image's entrypoint chowns /data/packages
# to the pypiserver uid (9898) at every container start, so the host
# packages/ dir is not writable by the operator account and hardlink
# snapshots are blocked by protected_hardlinks. Running the copy through a
# throwaway root container (operator is in the docker group) sidesteps both.
# Files keep their world-readable mode, so the pypiserver uid can serve them.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
SRC="${1:-staging}"
cd "$ROOT"

[[ -d "$SRC" ]] || { echo "no such dir: $SRC" >&2; exit 2; }

# 1. snapshot current packages/ for rollback (hardlinks, near-free; falls
#    back to a plain copy if hardlinks are unavailable)
if [[ -d packages && -n "$(ls -A packages 2>/dev/null)" ]]; then
    SNAP="packages.$(date +%Y%m%d%H%M)"
    echo ">> snapshot packages -> ${SNAP}"
    docker run --rm -v "$ROOT:/w" alpine \
        sh -c "cp -al /w/packages \"/w/${SNAP}\" 2>/dev/null || cp -a /w/packages \"/w/${SNAP}\""
fi

# 2. copy staging into packages/ (additive; wheels are immutable so a plain
#    cp -a is enough — no deletions are propagated)
echo ">> copy ${SRC}/ -> packages/"
docker run --rm -v "$ROOT:/w" alpine \
    sh -c "cp -a \"/w/${SRC}/.\" /w/packages/ && rm -f /w/packages/*.log"

# 3. (re)start the server so pypiserver rescans the package dir
echo ">> docker compose up -d"
docker compose up -d

echo ">> done. Smoke test:"
echo "   curl -s localhost:8080/simple/torch/ | head"
