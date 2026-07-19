---
name: add-wheels
description: Add wheels to the private pypiserver cache (packages/) from official sources only. Use when adding a new torch/torchvision/torchaudio + torch-geometric combo (torch x CUDA x python), restocking after upstream changes, or dropping in any other PyPI package. Covers the project manifest (tools/combos.tsv), the official-source fetch/audit/verify/publish workflow (scripts in this skill's scripts/ dir), and the hard compatibility constraints (glibc, NVIDIA driver, python tags, pyg coverage).
---

# add-wheels — extend the private PyPI wheel cache

The private pypiserver (`docker-compose.yaml`) serves `packages/` flat and
302-falls-back to tsinghua at runtime for anything absent. **Tsinghua is the
runtime source by choice, but it is NOT a build source.** This server's whole
reason for being is to pre-stock the wheels that tsinghua cannot serve
correctly — the `+cuXXX` torch family builds, the matching nvidia CUDA
runtimes, triton, and the compiled torch-geometric extensions — so that client
installs succeed without trusting tsinghua for those packages.

## Bitter lesson: never build the cache from tsinghua

We learned the hard way that the tsinghua PyPI mirror is **heavily contaminated**
for the wheels behind this cache: torch `+cuXXX` builds are missing or wrong,
nvidia wheels are unreliable, and sdists slip in. A single contaminated wheel
in `packages/` poisons every client because pypiserver will never fall back for
a package name that exists locally.

Therefore:

- **All cache builds use official sources only**: `download.pytorch.org`,
  `pypi.org`, and `data.pyg.org`.
- **All fetches go through the lab proxy** (`192.168.1.22:10078`) so the
  official sources are reachable.
- **Every wheel is hash-verified** against the official source before publish.
- **Chinese mirrors are forbidden in fetch scripts.** They remain available only
  as the runtime fallback for packages we deliberately do not stock.

Background: `notes/wheel-cache-build-plan.md`, `notes/private-pypi-server-design.md`.

## Invariants — read before touching anything

1. **Partial-stocking trap**: once a package NAME exists in `packages/`,
   pypiserver never falls back for it. Stock a name only completely (every
   python tag in the manifest), or users get hard "no matching distribution"
   instead of a fallback.
2. **Official sources only**: cache builds fetch exclusively from
   `download.pytorch.org`, `pypi.org`, and `data.pyg.org` through the lab proxy.
   Chinese mirrors are never used as download sources.
3. **Never fetch sdists**: every fetch uses `--only-binary=:all:`. A
   `*.tar.gz` in the cache means a client will attempt a 20-min CUDA source
   build. The audit script (`scripts/audit.py`) fails on any sdist.
4. **Publish via staging**: fetch into `staging/`, audit and verify, then copy
   into `packages/`. Never half-populate the served dir.
5. After changing `packages/`, restart the container (`docker compose
   restart`) — pypiserver scans the dir at startup.
6. **Cross-download marker trap**: `pip download --python-version X` evaluates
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
torch	cuda	python	os_scope	pyg
2.2.2	cu118	3.8	centos78
2.5.1	cu124	3.10	ubuntu22	torch_scatter,torch_sparse
2.9.1	cu128	3.12	ubuntu22	none
```

- `torchvision`/`torchaudio`/`triton` versions are derived from
  `scripts/versions.tsv` (torchaudio always == torch).
- `os_scope`: any value containing `centos78` or `glibc2.17` triggers the
  glibc-2.17 platform audit; anything else is documentation only.
- `pyg` (optional): `full` (default) | `none` | comma list of package names.
  Use an explicit list for torch ≥ 2.9 (official pages drop
  `torch_cluster`/`torch_spline_conv` at 2.12) or when a project needs only
  some extensions.

## Translating a user demand into a manifest row

Demand arrives as e.g. "torch 2.4.x, CUDA 11.8, python 3.8, torch-geometric,
on the centos box". Map it like this:

1. **CUDA line** must run on the target's NVIDIA driver (table in
   *Hard constraints*): pick the highest line the driver supports (cu118 for
   drivers 450–524). GPU arch: V100/sm_70 is covered by all ≤ cu128 builds.
2. **torch build exists**: check the availability table — e.g. cu118 tops out
   at torch 2.7.1, cu121 at 2.5.1, cu124 at 2.6.0.
3. **python tag exists** for that torch (cp38 ≤ 2.4.1, cp39 dropped ≥ 2.9, …).
4. **OS glibc**: for glibc 2.17 hosts (centos78), torch ≤ 2.6.0 and CUDA ∈
   {cu118,cu121,cu124} — and the scope column must contain `centos78`.
5. **pyg page exists** for the (torch × cuda) pair (coverage table); choose
   the `pyg` column accordingly (cp313 needs torch ≥ 2.8 for all extensions).
6. If the torch version is not yet in `scripts/versions.tsv`, add it there
   first (how-to in that file's header — pip double-checks the
   torch↔torchvision pair at fetch time and fails loudly on a mismatch).

Then: add the row → fetch → audit → publish (below).

## Workflow for a torch combo

Network rules (enforced by `scripts/proxy.env` and hard-coded index URLs in the
fetch scripts): all cache fetches use official sources (`download.pytorch.org`,
`pypi.org`, `data.pyg.org`) **through the lab HTTP proxy**
`http://192.168.1.22:10078`. Chinese mirrors are not configured as indices and
are not reachable during fetch. The scripts also set `SSL_CERT_FILE` to the
system CA bundle (miniconda's own bundle lacks this network's CA).

All commands run from the **repo root**; the machinery lives in this skill:

```bash
SK=.agents/skills/add-wheels/scripts

# 1. edit tools/combos.tsv — add/adjust rows

# 2. fetch everything into staging/ from official sources only
#    (torch family + nvidia/triton closure from download.pytorch.org + pypi.org,
#     pyg wheels from data.pyg.org)
$SK/fetch_all.sh                      # all rows
$SK/fetch_combo.sh 2.5.1 cu124 3.10   # one row, torch family only
$SK/fetch_pyg.sh    2.5.1 cu124 3.10  # one row, pyg extensions only

# 3. validate
$SK/audit.py                          # staging/ vs tools/combos.tsv
$SK/verify_official.py staging        # verify every wheel against official sources

# 4. publish (snapshot + copy into packages/ + restart) + smoke test
$SK/publish.sh                        # handles the uid-9898 ownership via docker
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

## Cleanup after a successful publish

`publish.sh` creates a hardlink snapshot `packages.YYYYMMDDhhmm/` before
copying new wheels. These directories are owned by the pypiserver uid (9898),
so use the same docker path for removal.

- **Keep the most recent snapshot** as a rollback target until you are confident
  the new wheels work in production.
- **Remove older snapshots** to reclaim space:
  ```bash
  docker run --rm -v "$(pwd):/w" alpine rm -rf /w/packages.202607182310
  ```
- **`staging/`** can be removed if you are tight on disk, but keeping it makes
  future `fetch_all.sh` runs idempotent and fast. It is the canonical fetch
  workspace.

## Portability — running the pipeline on another (build) server

The skill is self-contained; the only per-server knobs are:

- **Proxy**: copy `scripts/proxy.env` to `tools/proxy.env` in the checkout and
  edit it there — the project-local file wins over the skill default. Setting
  `HTTPS_PROXY`/`NO_PROXY` in the environment wins over both. On a network
  with direct access to all sources, `tools/proxy.env` can be an empty file.
- **The server itself is not needed for building**: any machine that can
  reach the official sources (download.pytorch.org, pypi.org, data.pyg.org)
  through the lab proxy can fetch and audit. Transfer + publish over ssh:

```bash
SK=.agents/skills/add-wheels/scripts
# on the build machine, from the repo root:
$SK/fetch_all.sh  tools/combos.tsv staging     # + $SK/audit.py
$SK/publish.sh staging --remote user@pypi-host:/srv/pypi-wheels
```

  Remote mode rsyncs into the remote checkout's `staging/` and runs
  `publish.sh` there (the remote snapshots, copies into `packages/`, and
  restarts its own container). Needs ssh key auth and this project checked
  out on the server.
- **versions.tsv is shared skill data**: extend it on whichever machine you
  work; it travels with the skill.

## Adding a plain PyPI package (non-torch)

Only stock plain PyPI packages when the runtime tsinghua fallback cannot serve
them correctly. Fetch from the official PyPI index, then audit **and**
verify_official before publishing.

```bash
python3 -m pip download --dest staging/ \
  --index-url https://pypi.org/simple \
  --python-version 3.10 --implementation cp --abi cp310 \
  --platform manylinux2014_x86_64 --platform manylinux_2_17_x86_64 \
  --only-binary=:all: <pkg>==<ver>
.agents/skills/add-wheels/scripts/audit.py
.agents/skills/add-wheels/scripts/verify_official.py staging
# then publish as above
```

## Client pinning rules (remind users)

- Local versions: `torch==2.5.1` matches every stocked `2.5.1+cuXXX` and pip
  picks the highest — always pin fully: `torch==2.5.1+cu124`,
  `torchvision==0.20.1+cu124`, `torchaudio==2.5.1+cu124`.
- pyg: pin the matching build, e.g. `torch-scatter==2.1.2+pt25cu124`
  (`pt<torch-major><minor><cuda>`).
- `torch_geometric` ≥ 2.4 needs no stocking — tsinghua fallback serves it.
