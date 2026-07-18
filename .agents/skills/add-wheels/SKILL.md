---
name: add-wheels
description: Add wheels to the private pypiserver cache (packages/). Use when adding a new torch/torchvision/torchaudio + torch-geometric combo (torch x CUDA x python), restocking after upstream changes, or dropping in any other PyPI package. Covers the manifest (tools/combos.tsv), the fetch/audit/publish workflow in tools/, and the hard compatibility constraints (glibc, NVIDIA driver, python tags, pyg coverage).
---

# add-wheels — extend the private PyPI wheel cache

The server (`docker-compose.yaml`, pypiserver) serves `packages/` flat and
302-falls-back to tsinghua for anything absent. Background:
`notes/wheel-cache-build-plan.md` (verified facts), `notes/private-pypi-server-design.md`.

## Invariants — read before touching anything

1. **Partial-stocking trap**: once a package NAME exists in `packages/`,
   pypiserver never falls back for it. Stock a name only completely (every
   python tag in the manifest), or users get hard "no matching distribution"
   instead of a fallback.
2. **Never fetch sdists**: every fetch uses `--only-binary=:all:`. A
   `*.tar.gz` in the cache means a client will attempt a 20-min CUDA source
   build. `tools/audit.py` fails on any sdist.
3. **Publish via staging**: fetch into `staging/`, audit, then rsync into
   `packages/`. Never half-populate the served dir.
4. After changing `packages/`, restart the container (`docker compose
   restart`) — pypiserver scans the dir at startup.
5. **Cross-download marker trap**: `pip download --python-version X` evaluates
   `python_version` dependency markers against the HOST python, so marker-
   gated deps (notably torch's `triton==X; python_version < "3.1Y"`) are
   silently dropped when the host doesn't match. `fetch_combo.sh` therefore
   pins triton explicitly (`triton_for` table); `audit.py` catches any other
   omission because it evaluates markers for the TARGET python.

## Hard constraints (verified 2026-07-18)

- **CentOS 7.8 (glibc 2.17)**: torch ≤ 2.6.0 and CUDA ∈ {cu118, cu121, cu124}
  only. cu126/cu128 and torch ≥ 2.7 need glibc ≥ 2.27/2.28 → ubuntu22 only.
- **NVIDIA driver** (runtime, not install): cu118 → driver ≥ 520 (≥ 450 via
  CUDA-11 minor-version compat, e.g. cube165's 515.43.04); cu121 → ≥ 530;
  cu124 → ≥ 550; cu126 → ≥ 560; cu128 → ≥ 570. CUDA-12 wheels cannot run on
  drivers < 525 regardless of what pip installs.
- **cp38** wheels exist only for torch ≤ 2.4.1; cp312 from 2.2.0; cp313 from
  2.5.0; cp39 dropped from 2.9.0.
- **pyg pages** (data.pyg.org): torch 2.1–2.3 {cu118,cu121}; 2.4–2.5
  {+cu124}; 2.6 {+cu126}; 2.7 {cu118,cu126,cu128 — no cu121/124}; 2.8
  {cu126,cu128,cu129}. Compiled pkgs: cp39–cp312 on torch 2.5/2.6 pages (no
  cp313); cp313 for all only from torch 2.8.
- pyg wheel versions are static (scatter 2.1.2, sparse 0.6.18, cluster 1.6.3,
  spline_conv 1.2.2) with `+pt<T><minor><cuda>` local tags, e.g.
  `torch_scatter-2.1.2+pt25cu124`.

## Manifest: `tools/combos.tsv`

Tab-separated, `#` comments. One row per (torch × cuda × python):

```
torch	cuda	python	os_scope
2.2.2	cu118	3.8	centos78
2.5.1	cu124	3.10	ubuntu22
```

`os_scope` drives the manylinux audit (centos78 rows reject 2_27/2_28 wheels).

## Workflow for a torch combo

Network rules (enforced by `tools/proxy.env`, sourced by the fetch scripts):
official pytorch/pyg repos (`download.pytorch.org`, `data.pyg.org`) **must** go
through the lab HTTP proxy `http://192.168.1.22:10078`; tsinghua goes direct
(`NO_PROXY`). The scripts also set `SSL_CERT_FILE` to the system CA bundle
(miniconda's own bundle lacks this network's CA).

```bash
# 1. edit tools/combos.tsv — add/adjust rows

# 2. fetch everything into staging/ (torch family + nvidia/triton closure
#    from download.pytorch.org (+tsinghua), pyg wheels from data.pyg.org)
tools/fetch_all.sh                      # all rows
tools/fetch_combo.sh 2.5.1 cu124 3.10   # one row, torch family only
tools/fetch_pyg.sh    2.5.1 cu124 3.10  # one row, pyg extensions only

# 3. validate
tools/audit.py                          # staging/ vs combos.tsv

# 4. publish (snapshot + copy into packages/ + restart) + smoke test
tools/publish.sh                        # handles the uid-9898 ownership via docker
curl -s localhost:8080/simple/torch/ | head
```

Smoke-test expectations: `/simple/<stocked-name>/` lists local wheels;
`/simple/<anything-else>/` → **303 to tsinghua**; fresh lines in
`logs/access.log`. If the fallback instead points at **pypi.org** and logs go
to stdout, the container is running the STOCK image (the compose image tag
`pypi-wheels-pypiserver:latest` was clobbered — it must be the custom build
with `/docker-entrypoint.sh`): fix with `docker compose build &&
docker compose up -d`, then re-check.

5. **E2E before declaring done**: install the row's pins in a clean venv on a
   target-OS host from `http://<server>:8080/simple`, then
   `python -c "import torch, torch_scatter"` — and for centos78 rows run a
   real GPU op on the target host (driver-level compat only surfaces at
   kernel launch). See plan §6.3 for exact commands.

## Adding a plain PyPI package (non-torch)

Only needed for things tsinghua cannot serve correctly — otherwise let the
fallback handle it.

```bash
python3 -m pip download --dest staging/ \
  --index-url https://pypi.tuna.tsinghua.edu.cn/simple \
  --python-version 3.10 --implementation cp --abi cp310 \
  --platform manylinux2014_x86_64 --platform manylinux_2_17_x86_64 \
  --only-binary=:all: <pkg>==<ver>
tools/audit.py   # then publish as above
```

## Client pinning rules (remind users)

- Local versions: `torch==2.5.1` matches every stocked `2.5.1+cuXXX` and pip
  picks the highest — always pin fully: `torch==2.5.1+cu124`,
  `torchvision==0.20.1+cu124`, `torchaudio==2.5.1+cu124`.
- pyg: pin the matching build, e.g. `torch-scatter==2.1.2+pt25cu124`
  (`pt<torch-major><minor><cuda>`).
- `torch_geometric` ≥ 2.4 needs no stocking — tsinghua fallback serves it.
