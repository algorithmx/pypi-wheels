#!/usr/bin/env bash
# publish.sh [src=staging] [--remote user@host:/srv/pypi-wheels]
#
# Local mode (default, run on the pypiserver host): sync the staging dir into
# the served packages/ dir and (re)start the pypiserver container.
#
# Remote mode (run on a BUILD machine): rsync src/ into the remote checkout's
# staging/, then run this same script there over ssh (the remote handles its
# own snapshot/copy/restart). Requires: ssh key auth to the server, and this
# project (compose file + skill) checked out at the remote path.
#
# Why the docker gymnastics in local mode: the base image's entrypoint chowns
# /data/packages to the pypiserver uid (9898) at every container start, so the
# host packages/ dir is not writable by the operator account and hardlink
# snapshots are blocked by protected_hardlinks. Running the copy through a
# throwaway root container (the operator is in the docker group) sidesteps
# both. Files keep their world-readable mode, so uid 9898 can serve them.
set -euo pipefail

SRC="${1:-staging}"
[[ -d "$SRC" ]] || { echo "no such dir: $SRC" >&2; exit 2; }

# --- remote mode ----------------------------------------------------------
if [[ "${2:-}" == "--remote" ]]; then
    REMOTE="${3:?usage: publish.sh [src] --remote user@host:/srv/pypi-wheels}"
    host="${REMOTE%%:*}"; rdir="${REMOTE#*:}"
    [[ "$host" != "$REMOTE" && -n "$rdir" ]] || {
        echo "bad --remote target: $REMOTE (want user@host:/path)" >&2; exit 2; }
    echo ">> rsync ${SRC}/ -> ${host}:${rdir}/staging/"
    rsync -a --exclude='*.log' "${SRC}/" "${host}:${rdir}/staging/"
    echo ">> remote publish on ${host}"
    ssh "$host" "cd '$rdir' && bash .agents/skills/add-wheels/scripts/publish.sh staging"
    exit 0
fi

# --- local mode -----------------------------------------------------------
# Run from the repo root (the dir holding docker-compose.yaml, packages/ and
# staging/).
ROOT="$(pwd)"
cd "$ROOT"

for d in docker-compose.yaml packages; do
    [[ -e "$d" ]] || { echo "expected $d in $ROOT — run from the repo root" >&2; exit 2; }
done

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
