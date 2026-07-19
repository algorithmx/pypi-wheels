#!/usr/bin/env bash
# fetch_combo.sh <torch> <cuda> <python> [dest]
#
# Download torch + torchvision + torchaudio (pinned <ver>+<cuda>) plus their
# exact dependency closure (nvidia-*, triton, pure-python deps) for ONE
# (torch x cuda x python) combo into the staging dir.
#
# Sources: download.pytorch.org (torch family, nvidia mirror) with the
# official PyPI simple index as the extra index. Cross-environment download:
# works for any target python/platform regardless of the host interpreter.
set -euo pipefail

# This host's miniconda python ships its own CA bundle which lacks the
# network's CA (curl works because it uses the system store). Point python's
# SSL at the system bundle, or every HTTPS fetch fails certificate checks.
if [[ -z "${SSL_CERT_FILE:-}" && -f /etc/ssl/certs/ca-certificates.crt ]]; then
    export SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt
fi

# Bitter-lesson guard: never let pip pick up a Chinese mirror from the
# environment or config. Command-line index flags override config files, but
# pip still merges extra-index-urls from env vars. Purge them.
for var in PIP_INDEX_URL PIP_EXTRA_INDEX_URL PIP_TRUSTED_HOST; do
    if [[ "${!var:-}" == *"tsinghua"* || "${!var:-}" == *"aliyun"* || "${!var:-}" == *"douban"* || "${!var:-}" == *"ustc"* || "${!var:-}" == *"tuna"* ]]; then
        echo "ERROR: ${var} points to a Chinese mirror (${!var}). Cache builds require official sources." >&2
        exit 2
    fi
    unset "${var}" 2>/dev/null || true
done

# Network policy: a project-local override (tools/proxy.env, next to the
# manifest) wins; otherwise the skill's default proxy.env. Both are plain
# shell and honor pre-set HTTPS_PROXY/NO_PROXY env vars.
PRJ_PROXY="tools/proxy.env"
SKILL_PROXY="$(dirname "${BASH_SOURCE[0]}")/proxy.env"
if [[ -f "$PRJ_PROXY" ]]; then source "$PRJ_PROXY"; else source "$SKILL_PROXY"; fi

# After sourcing proxy.env, double-check that HTTPS_PROXY is set and that no
# Chinese mirror ended up in NO_PROXY.
if [[ -z "${HTTPS_PROXY:-}" && -z "${https_proxy:-}" ]]; then
    echo "ERROR: HTTPS_PROXY is not set. Cache builds must go through the lab proxy." >&2
    exit 2
fi
if [[ "${NO_PROXY:-}" == *"tsinghua"* || "${NO_PROXY:-}" == *"aliyun"* || "${NO_PROXY:-}" == *"douban"* || "${NO_PROXY:-}" == *"ustc"* || "${NO_PROXY:-}" == *"tuna"* ]]; then
    echo "ERROR: NO_PROXY contains a Chinese mirror entry (${NO_PROXY}). Remove it." >&2
    exit 2
fi

TORCH="${1:?usage: fetch_combo.sh <torch> <cuda> <python> [dest]  e.g. 2.5.1 cu124 3.10}"
CUDA="${2:?cuda line required, e.g. cu124}"
PY="${3:?python version required, e.g. 3.10}"
DEST="${4:-staging}"
mkdir -p "$DEST"

# python -> abi tag: 3.8 -> cp38, 3.10 -> cp310
ABI="cp${PY//./}"

# torch -> (torchvision, triton) from versions.tsv (skill data — add rows there
# to support new torch releases; torchaudio always == torch version).
# triton must be requested EXPLICITLY: during cross-environment downloads pip
# evaluates `python_version` markers against the HOST interpreter, so torch's
# marker-gated `triton==X; python_version < "3.1Y"` dependency is silently
# dropped whenever the host python doesn't satisfy the marker.
VERSIONS_TSV="$(dirname "${BASH_SOURCE[0]}")/versions.tsv"
PAIR="$(awk -F'\t' -v t="$TORCH" '$1 == t {print $2 "\t" $3; found=1} END {exit !found}' "$VERSIONS_TSV")" || {
    echo "ERROR: torch ${TORCH} not found in ${VERSIONS_TSV}." >&2
    echo "Add a row (torch<TAB>torchvision<TAB>triton) — how to verify the" >&2
    echo "values is documented in that file's header." >&2
    exit 2
}
IFS=$'\t' read -r VISION TRITON <<< "$PAIR"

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
    --extra-index-url "https://pypi.org/simple" \
    --python-version "$PY" --implementation cp --abi "$ABI" \
    "${PARGS[@]}" \
    --only-binary=:all: \
    "torch==${TORCH}+${CUDA}" \
    "torchvision==${VISION}+${CUDA}" \
    "torchaudio==${TORCH}+${CUDA}" \
    "triton==${TRITON}"
