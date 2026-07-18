#!/usr/bin/env bash
# fetch_combo.sh <torch> <cuda> <python> [dest]
#
# Download torch + torchvision + torchaudio (pinned <ver>+<cuda>) plus their
# exact dependency closure (nvidia-*, triton, pure-python deps) for ONE
# (torch x cuda x python) combo into the staging dir.
#
# Sources: download.pytorch.org (torch family, nvidia mirror) with tsinghua
# as the extra index. Cross-environment download: works for any target
# python/platform regardless of the host interpreter.
set -euo pipefail

# This host's miniconda python ships its own CA bundle which lacks the
# network's CA (curl works because it uses the system store). Point python's
# SSL at the system bundle, or every HTTPS fetch fails certificate checks.
if [[ -z "${SSL_CERT_FILE:-}" && -f /etc/ssl/certs/ca-certificates.crt ]]; then
    export SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt
fi

# Network policy: official pytorch/pyg repos via the lab proxy, tsinghua direct.
source "$(dirname "${BASH_SOURCE[0]}")/proxy.env"

TORCH="${1:?usage: fetch_combo.sh <torch> <cuda> <python> [dest]  e.g. 2.5.1 cu124 3.10}"
CUDA="${2:?cuda line required, e.g. cu124}"
PY="${3:?python version required, e.g. 3.10}"
DEST="${4:-staging}"
mkdir -p "$DEST"

# python -> abi tag: 3.8 -> cp38, 3.10 -> cp310
ABI="cp${PY//./}"

# torch -> torchvision, exact mapping (verified 2026-07-18 against
# download.pytorch.org and wheel METADATA pins). torchaudio == torch version.
vision_for() {
    case "$1" in
        2.0.1) echo 0.15.2 ;; 2.1.2) echo 0.16.2 ;; 2.2.2) echo 0.17.2 ;;
        2.3.1) echo 0.18.1 ;; 2.4.1) echo 0.19.1 ;; 2.5.1) echo 0.20.1 ;;
        2.6.0) echo 0.21.0 ;; 2.7.0) echo 0.22.0 ;; 2.7.1) echo 0.22.1 ;;
        2.8.0) echo 0.23.0 ;;
        *) echo "ERROR: no torchvision mapping for torch $1 — extend vision_for() in $0" >&2; exit 2 ;;
    esac
}
VISION="$(vision_for "$TORCH")"

# torch -> triton (exact pins from wheel METADATA, verified 2026-07-18).
# Must be fetched EXPLICITLY: during cross-environment downloads pip evaluates
# `python_version` markers against the HOST interpreter, so torch's marker-
# gated `triton==X; python_version < "3.1Y"` dependency is silently dropped
# whenever the host python doesn't satisfy the marker.
triton_for() {
    case "$1" in
        2.0.1) echo 2.0.0 ;; 2.1.2) echo 2.1.0 ;; 2.2.2) echo 2.2.0 ;;
        2.3.1) echo 2.3.1 ;; 2.4.1) echo 3.0.0 ;; 2.5.1) echo 3.1.0 ;;
        2.6.0) echo 3.2.0 ;; 2.7.0) echo 3.3.0 ;; 2.7.1) echo 3.3.1 ;;
        2.8.0) echo 3.4.0 ;;
        *) echo "ERROR: no triton mapping for torch $1 — extend triton_for() in $0" >&2; exit 2 ;;
    esac
}
TRITON="$(triton_for "$TORCH")"

# Platform tags seen across all combos: torch<=2.6 era is linux_x86_64,
# nvidia cu11/cu12 pins are manylinux1/2014, triton<=3.2 is manylinux_2_17,
# cu126/cu128 era adds manylinux_2_27 (nvidia) and manylinux_2_28 (torch).
PLATFORMS=(
    linux_x86_64
    manylinux1_x86_64
    manylinux2010_x86_64
    manylinux2014_x86_64
    manylinux_2_17_x86_64
    manylinux_2_27_x86_64
    manylinux_2_28_x86_64
)
PARGS=()
for p in "${PLATFORMS[@]}"; do PARGS+=(--platform "$p"); done

echo ">> torch==${TORCH}+${CUDA} torchvision==${VISION}+${CUDA} torchaudio==${TORCH}+${CUDA} triton==${TRITON}  [${ABI}] -> ${DEST}"
exec python3 -m pip download \
    --dest "$DEST" \
    --index-url "https://download.pytorch.org/whl/${CUDA}" \
    --extra-index-url "https://pypi.tuna.tsinghua.edu.cn/simple" \
    --python-version "$PY" --implementation cp --abi "$ABI" \
    "${PARGS[@]}" \
    --only-binary=:all: \
    "torch==${TORCH}+${CUDA}" \
    "torchvision==${VISION}+${CUDA}" \
    "torchaudio==${TORCH}+${CUDA}" \
    "triton==${TRITON}"
