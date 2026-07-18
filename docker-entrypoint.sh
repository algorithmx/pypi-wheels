#!/usr/bin/env bash
set -euo pipefail

# 1) --- Logging ------------------------------------------------------------
# The base image's entrypoint only ensures /data/packages is writable by the
# pypiserver user. It never touches /data/logs, so a host-owned bind mount
# there makes gunicorn fail with:
#   PermissionError: '/data/logs/error.log' isn't writable
# Fix ownership of the logs dir while we are still root.
if [[ -d /data/logs ]]; then
    chown -R pypiserver:pypiserver /data/logs
fi

# 2) --- Invariant server command ------------------------------------------
# Own the core command here so it can't be lost to a CMD / `command:` override
# (the same reason logging and fallback live in the image, not in compose):
#   - package root is fixed at /data/packages (the image package VOLUME);
#     the pypiserver DEFAULT is ~/packages, which is empty, so serving from it
#     would make every package fall through to the fallback.
#   - gunicorn backend (matches the base image default).
cmd=(run --server gunicorn /data/packages)

# 3) --- Upstream fallback --------------------------------------------------
# Packages that exist in /data/packages are served directly. Anything else
# yields a 302 to <fallback-url>/<package>/, which pip follows to the upstream
# mirror. Controlled by FALLBACK_URL (the Dockerfile seeds a tsinghua default):
#   - non-empty -> --fallback-url <value>  (use that mirror)
#   - empty     -> --disable-fallback     (no upstream at all)
# Note: pypiserver's OWN built-in default fallback is pypi.org, so an empty
# value must explicitly pass --disable-fallback — otherwise absent packages
# would leak to pypi.org, which is exactly what we don't want.
if [[ -n "${FALLBACK_URL:-}" ]]; then
    cmd+=(--fallback-url "$FALLBACK_URL")
else
    cmd+=(--disable-fallback)
fi

# Any extra args (from CMD / compose `command:`) are appended as additional
# flags, so they can only extend, never replace, the invariant core above.
exec /entrypoint.sh "${cmd[@]}" "$@"
