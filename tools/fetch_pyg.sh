#!/usr/bin/env bash
# fetch_pyg.sh <torch> <cuda> <python> [dest]
#
# Download the compiled torch-geometric extensions (torch_scatter,
# torch_sparse, torch_cluster, torch_spline_conv, pyg_lib) matching ONE
# (torch x cuda x python) combo from data.pyg.org into the staging dir.
# These exist ONLY there (tsinghua has sdists only; pyg_lib not on PyPI).
#
# Page naming: https://data.pyg.org/whl/torch-<TORCH>+<CUDA>.html
# Wheel naming: <pkg>-<base>+pt<maj><min><cuda>-cpXX-... e.g.
#               torch_scatter-2.1.2+pt25cu124-cp310-cp310-linux_x86_64.whl
set -euo pipefail

# See fetch_combo.sh: use the system CA bundle for python's HTTPS calls.
if [[ -z "${SSL_CERT_FILE:-}" && -f /etc/ssl/certs/ca-certificates.crt ]]; then
    export SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt
fi

# Network policy: data.pyg.org via the lab proxy (see proxy.env).
source "$(dirname "${BASH_SOURCE[0]}")/proxy.env"

TORCH="${1:?usage: fetch_pyg.sh <torch> <cuda> <python> [dest]  e.g. 2.5.1 cu124 3.10}"
CUDA="${2:?cuda line required, e.g. cu124}"
PY="${3:?python version required, e.g. 3.10}"
DEST="${4:-staging}"
mkdir -p "$DEST"

ABI="cp${PY//./}"

# torch >= 2.12 pages dropped cluster/spline_conv; override the package list
# via PYG_PACKAGES if a page lacks one of these.
read -r -a PKGS <<< "${PYG_PACKAGES:-torch_scatter torch_sparse torch_cluster torch_spline_conv pyg_lib}"

PAGE="https://data.pyg.org/whl/torch-${TORCH}+${CUDA}.html"
echo ">> ${PKGS[*]}  [${ABI}] from ${PAGE} -> ${DEST}"
exec python3 -m pip download \
    --dest "$DEST" \
    --no-deps --only-binary=:all: \
    --python-version "$PY" --implementation cp --abi "$ABI" \
    --platform linux_x86_64 \
    --platform manylinux2014_x86_64 \
    --platform manylinux_2_28_x86_64 \
    -f "$PAGE" \
    "${PKGS[@]}"
