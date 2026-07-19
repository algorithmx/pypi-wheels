#!/usr/bin/env bash
# fetch_pyg.sh <torch> <cuda> <python> [dest]
#
# Download the compiled torch-geometric extensions (torch_scatter,
# torch_sparse, torch_cluster, torch_spline_conv, pyg_lib) matching ONE
# (torch x cuda x python) combo from data.pyg.org into the staging dir.
# These exist ONLY on data.pyg.org (pyg_lib is not on PyPI).
#
# Page naming: https://data.pyg.org/whl/torch-<TORCH>+<CUDA>.html
# Wheel naming: <pkg>-<base>+pt<maj><min><cuda>-cpXX-... e.g.
#               torch_scatter-2.1.2+pt25cu124-cp310-cp310-linux_x86_64.whl
set -euo pipefail

# See fetch_combo.sh: use the system CA bundle for python's HTTPS calls.
if [[ -z "${SSL_CERT_FILE:-}" && -f /etc/ssl/certs/ca-certificates.crt ]]; then
    export SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt
fi

# Bitter-lesson guard: pyg wheels exist only on data.pyg.org. Do not let pip
# silently fall back to any index (especially a contaminated mirror) if the
# find-links page is unreachable.
for var in PIP_INDEX_URL PIP_EXTRA_INDEX_URL PIP_TRUSTED_HOST; do
    if [[ "${!var:-}" == *"tsinghua"* || "${!var:-}" == *"aliyun"* || "${!var:-}" == *"douban"* || "${!var:-}" == *"ustc"* || "${!var:-}" == *"tuna"* ]]; then
        echo "ERROR: ${var} points to a Chinese mirror (${!var}). Cache builds require official sources." >&2
        exit 2
    fi
    unset "${var}" 2>/dev/null || true
done

# Network policy: project-local override (tools/proxy.env) wins; otherwise the
# skill's default proxy.env (see fetch_combo.sh).
PRJ_PROXY="tools/proxy.env"
SKILL_PROXY="$(dirname "${BASH_SOURCE[0]}")/proxy.env"
if [[ -f "$PRJ_PROXY" ]]; then source "$PRJ_PROXY"; else source "$SKILL_PROXY"; fi

if [[ -z "${HTTPS_PROXY:-}" && -z "${https_proxy:-}" ]]; then
    echo "ERROR: HTTPS_PROXY is not set. Cache builds must go through the lab proxy." >&2
    exit 2
fi
if [[ "${NO_PROXY:-}" == *"tsinghua"* || "${NO_PROXY:-}" == *"aliyun"* || "${NO_PROXY:-}" == *"douban"* || "${NO_PROXY:-}" == *"ustc"* || "${NO_PROXY:-}" == *"tuna"* ]]; then
    echo "ERROR: NO_PROXY contains a Chinese mirror entry (${NO_PROXY}). Remove it." >&2
    exit 2
fi

TORCH="${1:?usage: fetch_pyg.sh <torch> <cuda> <python> [dest] [pkg1,pkg2,...]  e.g. 2.5.1 cu124 3.10}"
CUDA="${2:?cuda line required, e.g. cu124}"
PY="${3:?python version required, e.g. 3.10}"
DEST="${4:-staging}"
mkdir -p "$DEST"

ABI="cp${PY//./}"

# Package selection priority: $5 (comma list) > PYG_PACKAGES env > full set.
# torch >= 2.12 pages dropped torch_cluster/torch_spline_conv — pass a shorter
# list for those combos.
DEFAULT_PKGS="torch_scatter,torch_sparse,torch_cluster,torch_spline_conv,pyg_lib"
IFS=',' read -r -a PKGS <<< "${5:-${PYG_PACKAGES:-$DEFAULT_PKGS}}"

PAGE="https://data.pyg.org/whl/torch-${TORCH}+${CUDA}.html"
echo ">> ${PKGS[*]}  [${ABI}] from ${PAGE} -> ${DEST}"
exec python3 -m pip download \
    --dest "$DEST" \
    --no-index --no-deps --only-binary=:all: \
    --python-version "$PY" --implementation cp --abi "$ABI" \
    --platform linux_x86_64 \
    --platform manylinux2014_x86_64 \
    --platform manylinux_2_28_x86_64 \
    -f "$PAGE" \
    "${PKGS[@]}"
