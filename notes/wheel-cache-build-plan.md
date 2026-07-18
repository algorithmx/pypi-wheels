# Wheel Cache Build Plan

> Companion to [`private-pypi-server-design.md`](private-pypi-server-design.md)
> (server architecture) and the pip/uv resolution notes. This document plans
> how to populate `/data/packages` — the wheel cache — with torch,
> torchvision, torchaudio, the nvidia CUDA closure, triton, and the compiled
> torch-geometric extensions across (OS × Python × CUDA × torch) combos.
>
> Facts below were **verified against live index pages on 2026-07-18**
> (download.pytorch.org, mirrors.aliyun.com, data.pyg.org,
> pypi.tuna.tsinghua.edu.cn, PyPI JSON, and symbol-scans of 9 downloaded
> wheels). Where a claim was not verified it is marked as such.

---

## 1. Demand recap

Users inside the private network create virtual environments (pip or uv) with
**very specific** torch / torch-geometric versions on two OS families:

| OS | glibc | Consequence |
|---|---|---|
| Ubuntu 22.04 | 2.35 | accepts every torch build |
| CentOS 7.8 | 2.17 | accepts only wheels built against glibc ≤ 2.17 |

Client machines point at **exactly one index** — the private pypiserver — and
tsinghua sits behind it as `--fallback-url`. Therefore:

- Whatever pypiserver **has** by package name is served locally and *only*
  locally (upstream is never consulted for that name).
- Whatever it **lacks** 302s to tsinghua.

This has one sharp edge that drives the whole plan:

> **The partial-stocking trap.** If we stock a package name at all, we must
> stock it for *every* (python tag × combo) we intend to support. A cp311 user
> asking for `torch-scatter` when only the cp310 wheel is stocked gets a hard
> "no matching distribution" — pip does **not** fall back to tsinghua for a
> name pypiserver knows. Completeness per stocked name is mandatory.

---

## 2. Verified facts

### 2.1 torch × CUDA × Python availability (download.pytorch.org)

| CUDA dir | torch versions | Python tags | wheel platform tag |
|---|---|---|---|
| `cu118` | 2.0.0–2.6.0 | cp38–cp311 (2.0–2.1); cp38–cp312 (2.2–2.4); cp39–cp313 (2.5–2.6) | `linux_x86_64` |
| `cu118` | 2.7.0–2.7.1 (last) | cp39–cp313 (+cp313t) | `manylinux_2_28` |
| `cu121` | 2.1.0–2.5.1 (last) | same per version | `linux_x86_64` |
| `cu124` | 2.4.0–2.6.0 (last) | cp38–cp312 (2.4); cp39–cp313 (2.5–2.6) | `linux_x86_64` |
| `cu126` | 2.6.0–2.13.0 | cp39–cp313 (2.6–2.8); cp310–cp314 (2.9+) | `manylinux_2_28` **from 2.6.0** |
| `cu128` | 2.7.0–2.11.0 | cp39–cp313 (2.7–2.8); cp310–cp314 (2.9+) | `manylinux_2_28` |

Python-tag boundaries: cp38 only ≤ 2.4.1; cp312 from 2.2.0; cp313 from 2.5.0;
cp39 dropped at 2.9.0; cp314 from 2.9.0; free-threaded (`cp313t`/`cp314t`)
from 2.7.0 (out of scope unless requested).

### 2.2 The CentOS 7.8 boundary (verified by GLIBC symbol scans)

- Every `linux_x86_64`-tagged torch 2.x wheel (all cu118 ≤ 2.6.0, all cu121,
  all cu124) references **max GLIBC_2.17** → installs and runs on CentOS 7.8.
- Every cu126/cu128 wheel and every torch ≥ 2.7.0 needs **glibc ≥ 2.27/2.28**
  → Ubuntu 22.04 only. This holds for torch itself, its nvidia deps
  (e.g. cudnn 9.5.1.17 is `manylinux_2_28`; cu128-era cudnn/cublas/curand/
  cusolver are `manylinux_2_27`), and triton (≤ 3.2.0 is `manylinux_2_17`;
  ≥ 3.3.0 is `manylinux_2_28`).

> **Last fully CentOS-7.8-safe combos: torch 2.6.0+cu118 and torch 2.6.0+cu124.**

**Runtime (driver) layer — added 2026-07-18.** The wheel tags decide what pip
*installs*; the NVIDIA driver decides what *runs*. The reference CentOS host
(cube165: CentOS 7, 2× Tesla V100/sm_70, **driver 515.43.04**, python 3.8)
makes this decisive:

- Per [NVIDIA's CUDA compatibility doc](https://docs.nvidia.com/deploy/cuda-compatibility/minor-version-compatibility.html),
  CUDA **11.x**-built apps run on drivers **450–524** (minor version
  compatibility; the pip wheels bundle their own runtime via `nvidia-*-cu11`),
  while CUDA **12.x**-built apps need driver **≥ 525**. Driver 515.43.04
  therefore runs **cu118 wheels only** — cu121/cu124/cu126/cu128 cannot run on
  that host no matter what pip installs.
- Caveats of minor version compatibility: toolkit features introduced after
  the driver's CUDA version error out (`cudaErrorCallRequiresNewerDriver`),
  and **PTX JIT is unavailable** — fine for torch (wheels ship sm_70 SASS),
  but it means an *actual GPU compute test* on the real host is the only
  trustworthy validation (§6.3).
- python 3.8 on that host caps torch at **≤ 2.4.1** (cp38 wheels stop there;
  triton 3.0.0 still ships cp38/manylinux_2_17 — verified).

Minimum-driver reference (Linux x86_64): cu118 → ≥ 520 officially
(≥ 450 via minor compat), cu121 → ≥ 530, cu124 → ≥ 550, cu126 → ≥ 560,
cu128 → ≥ 570.

### 2.3 torchvision / torchaudio mapping (exact `==` pins in wheel METADATA)

| torch | torchvision | torchaudio |
|---|---|---|
| 2.0.x | 0.15.x | 2.0.x |
| 2.1.x | 0.16.x | 2.1.x |
| 2.2.x | 0.17.x | 2.2.x |
| 2.3.x | 0.18.x | 2.3.x |
| 2.4.x | 0.19.x | 2.4.x |
| 2.5.x | 0.20.x | 2.5.x |
| 2.6.0 | 0.21.0 | 2.6.0 |
| 2.7.x | 0.22.x | 2.7.x |
| 2.8.0 | 0.23.0 | 2.8.0 |
| 2.9.x–2.13 | 0.24.x–0.28.x | same as torch |

The cache must hold exact triplets; torchvision/torchaudio refuse any other
torch version.

### 2.4 Dependency closure shape (verified from wheel METADATA)

- **torch 2.0.x/2.1.x +cu118**: self-contained (~2.2 GB wheel, CUDA libs
  bundled); only `triton==2.0.0/2.1.0` + pure-python deps.
- **torch ≥ 2.2**: unbundled; declares exact `==` pins on 11–14 `nvidia-*`
  packages per CUDA line (`nvidia-cudnn-cu11*` for cu118; `nvidia-*-cu12` for
  cu121+), plus `triton==<exact>`, plus `filelock, typing-extensions, sympy,
  networkx, jinja2, fsspec` (+ `setuptools` for py ≥ 3.12 on torch ≥ 2.6).
- nvidia wheels are **python-agnostic** (`py3-none-manylinux*`) → the ~2 GB
  nvidia closure is stocked **once per (torch × CUDA)** and shared across all
  python tags (filename dedup, §5.3).
- triton wheels are python-tagged (cpXX) → one per python tag (~60–240 MB).

### 2.5 torch-geometric ecosystem (data.pyg.org)

- `torch_geometric` ≥ 2.4.0 is a **pure-python `py3-none-any` wheel on PyPI**
  with **no hard dependency** on the compiled extensions → tsinghua fallback
  covers it; no need to stock (§3).
- The compiled extensions — `torch_scatter`, `torch_sparse`, `torch_cluster`,
  `torch_spline_conv`, `pyg_lib` — exist **only on data.pyg.org**
  (`https://data.pyg.org/whl/torch-<TORCH>+<CU>.html`); tsinghua has sdists
  only (→ 20-min source builds) and `pyg_lib` is absent from PyPI entirely.
  **These must be stocked.**
- Coverage (verified): pages for torch 1.4 → 2.12.1. Recent: 2.1–2.3
  {cpu,cu118,cu121}; 2.4–2.5 {+cu124}; 2.6 {+cu126}; 2.7 {cu118,cu126,cu128 —
  **no cu121/cu124**}; 2.8 {cu126,cu128,cu129}; 2.9+ {cu126,cu128,cu130}.
- Wheel tags: scatter/sparse/cluster/spline_conv are **`linux_x86_64`**
  (install on both OSes at resolver level). `pyg_lib` ≥ 0.6.0 is
  `manylinux_2_28` — irrelevant for CentOS (torch ≥ 2.8 needs glibc 2.28
  anyway); on torch ≤ 2.7 pages `pyg_lib` 0.4.0/0.5.0 `linux_x86_64` exists.
- Python tags per page: torch 2.1 → cp38–cp311; torch 2.5 → cp39–**cp312**
  (no cp313); cp313 for all packages from torch 2.8 (pyg_lib only at 2.6/2.7).
- Local-version scheme: `torch_scatter-2.1.2+pt25cu124-...whl` — base versions
  are static (scatter 2.1.2, sparse 0.6.18, cluster 1.6.3, spline_conv 1.2.2);
  the `+ptXXcuYYY` tag binds them to a torch×CUDA combo.
- `torch_cluster` / `torch_spline_conv` are dropped from torch ≥ 2.12 pages;
  the official install command drops them from torch ≥ 2.9.

### 2.6 Sources

| Content | Source | Notes |
|---|---|---|
| torch / torchvision / torchaudio `+cuXXX` | `https://download.pytorch.org/whl/<cuXXX>` (PEP 503) | reachable from this host (verified) |
| same, China-mirror alternative | `https://mirrors.aliyun.com/pytorch-wheels/<cuXXX>/` | full mirror, in sync (torch ≤ 2.13 verified); **plain file listing, not PEP 503** → use as `-f` find-links or scrape URLs |
| pyg compiled wheels | `https://data.pyg.org/whl/` | CloudFront/S3; reachable; **no Chinese mirror exists** |
| nvidia-*, triton | tsinghua has them all (verified: cudnn-cu11/cu12, cublas, nccl, runtime, triton ≤ 3.7.1; 700 MB files serve fine) | fallback covers them if not stocked; we stock anyway (§3) |
| everything else (pure-python deps, torch_geometric core) | tsinghua fallback | never stocked |
| ~~SJTU pytorch-wheels~~ | pull-through cache only (cache-miss → 302 to download.pytorch.org) | not usable as primary |
| ~~TUNA/USTC/NJU pytorch-wheels~~ | do not exist (404) | — |

**Correction to the design doc:** §8 of `private-pypi-server-design.md` claims
the nvidia wheels "live only on download.pytorch.org — Tsinghua does not have
them." Verified false: tsinghua carries all pinned nvidia/triton versions.
Stocking them locally is a determinism/bandwidth decision (§3), not a
hard requirement — torch pins every nvidia/triton dep with `==`, so tsinghua
fallback would resolve identically. The design doc's core claim stands for
**torch itself**: tsinghua has zero `+cuXXX` builds (checked the full
`/simple/torch/` page).

### 2.7 Local-version resolution semantics (verified with `packaging`)

```
sorted: 2.5.1 < 2.5.1+cu118 < 2.5.1+cu121 < 2.5.1+cu124
==2.5.1        matches 2.5.1, +cu118, +cu121, +cu124   → pip picks +cu124
==2.5.1+cu121  matches only +cu121                      → deterministic
```

Consequences:

- Stocking several CUDA builds of one torch version is safe **only because**
  users pin the full local version (`torch==2.5.1+cu121`). A short pin
  (`torch==2.5.1`) or no pin resolves to the **highest-sorting** stocked build
  (+cu124 > +cu121 > +cu118). Client documentation must mandate full pins.
- Same mechanism for pyg wheels: `torch-scatter==2.1.2` matches any
  `2.1.2+ptXXcuYYY` stocked and picks the highest → users must pin
  `torch-scatter==2.1.2+pt25cu124` (or the cache must stock only one
  `+ptXXcuYYY` variant per python tag — see §4 strategy A vs B).

---

## 3. What to stock vs. what to let fall back

| Package | Stock locally? | Why |
|---|---|---|
| `torch`, `torchvision`, `torchaudio` (`+cuXXX`) | **yes** | the whole point; tsinghua cannot serve these builds |
| `torch_scatter`, `torch_sparse`, `torch_cluster`, `torch_spline_conv` | **yes** | tsinghua has sdists only → source builds; pyg_lib absent from PyPI |
| `pyg_lib` | **yes** (where pages provide it) | absent from PyPI entirely |
| `nvidia-*-cu11/cu12` | **yes (recommended)** | LAN determinism + install speed (cudnn ~700 MB/host); tsinghua fallback would work (exact `==` pins) but costs WAN bandwidth per user and adds a runtime dependency on tsinghua availability |
| `triton` | **yes (recommended)** | same reasoning; small (~60–240 MB per python tag) |
| `torch_geometric` core | no | pure-python wheel on tsinghua; fallback serves every version |
| `sympy`, `networkx`, `jinja2`, `filelock`, `fsspec`, `typing-extensions`, `numpy`, `pillow`, … | no | pure-python, tsinghua fallback |
| everything else on earth | no | fallback |

If disk becomes critical, the first things to drop are nvidia + triton
(≈ 40 % of the cache) — tsinghua fallback resolves them deterministically
because torch's pins are exact.

---

## 4. Combo selection & disk budget

### 4.1 Constraints applied to the matrix

1. **CentOS 7.8**: only torch ≤ 2.6.0 × {cu118, cu121, cu124} (§2.2).
2. **pyg coverage**: combo must have a data.pyg.org page (e.g. torch 2.7 has
   *no* cu121/cu124 pyg wheels; torch 2.5/2.6 pages lack cp313 for the four
   compiled packages).
3. **python tags**: intersect torch wheel tags with pyg page tags.

### 4.2 Size model (verified per-combo numbers)

```
size(combo) = nvidia-closure(torch, cuda)          # once, ~0 (2.0/2.1 bundled) – 2.5 GB
            + Σ over python tags [ torch-wheel     # 0.7–1.0 GB (2.2 GB bundled for 2.0/2.1+cu118)
                                 + triton-wheel    # 0.06–0.24 GB
                                 + vision+audio    # ~0.01 GB
                                 + pyg wheels ]    # ~0.05 GB
```

Measured anchors (one python tag): 2.1.2+cu118 ≈ **2.3 GB**;
2.2.2+cu121 ≈ 2.65 GB; 2.5.1+cu124 ≈ 2.9 GB; 2.6.0+cu126 ≈ 2.9 GB;
2.7.1+cu128 ≈ 3.7 GB.

**The full matrix (2.0–2.8 × 5 CUDA lines × 4–6 pythons) is 150–200 GB — it
does not fit (134 GB free) and most of it would never be requested. The combo
list must be demand-driven.** The pipeline (§5–6) is manifest-driven so the
combo set is data, not code.

### 4.3 Two stocking strategies for pyg wheels

- **A. Full matrix (recommended):** stock every needed `+ptXXcuYYY` variant;
  clients pin exactly (`torch-scatter==2.1.2+pt25cu124`). Matches how torch
  itself is handled; unambiguous in the access log.
- **B. One variant per python tag:** stock only the single pyg variant
  matching the torch combo a project uses; clients can then use bare
  `torch-scatter==2.1.2`. Simpler for users, but silently wrong if two
  projects need different torch combos — prefer A.

### 4.4 Example baseline manifest (replace with the lab's real requirements)

| torch | CUDA | pythons | OS scope | approx size |
|---|---|---|---|---|
| 2.1.2 | cu118 | 3.8–3.11 | centos7.8 + ubuntu22 | ~9.5 GB (bundled CUDA) |
| 2.2.2 | cu121 | 3.8–3.12 | centos7.8 + ubuntu22 | ~6.2 GB |
| 2.5.1 | cu124 | 3.9–3.12 | centos7.8 + ubuntu22 | ~7.2 GB |
| 2.6.0 | cu124 | 3.9–3.13 | centos7.8 + ubuntu22 | ~6.8 GB |
| 2.7.1 | cu128 | 3.9–3.13 | ubuntu22 only | ~8.2 GB |
| 2.8.0 | cu128 | 3.9–3.13 | ubuntu22 only | ~8.0 GB |

Total ≈ 46 GB — comfortable. (cp313 rows note: for torch 2.5/2.6 the four
compiled pyg wheels stop at cp312; cp313 gets `pyg_lib` only, or drop cp313
from those rows.)

---

## 5. Cache layout, manifest, pipeline

### 5.1 Layout

```
/AI/pypi-wheels/
├── packages/            # the served dir (bind-mounted → /data/packages)
├── staging/             # build area; validated, then copied into packages/
├── tools/
│   └── combos.tsv       # the manifest (project DATA): torch, cuda, python, os_scope
└── .agents/skills/add-wheels/
    ├── SKILL.md         # the workflow knowledge (skill)
    └── scripts/         # the machinery (moved here from tools/)
        ├── fetch_combo.sh   # per-combo downloader (pip download)
        ├── fetch_pyg.sh     # per-combo pyg downloader
        ├── fetch_all.sh     # loops the manifest through the two fetchers
        ├── audit.py         # manifest ↔ directory consistency check
        ├── publish.sh       # snapshot + copy into packages/ + restart
        │                    #   (local or --remote over ssh)
        ├── proxy.env        # network policy default (tools/proxy.env overrides)
        └── versions.tsv     # torch → torchvision/triton mapping (skill data)
```

`staging/` keeps half-built combos invisible to clients; publishing is an
`rsync` (§7). Everything is filename-deduped: the nvidia closure shared by
python tags, and nvidia files shared between torch versions on the same CUDA
line, land in the same flat dir once.

### 5.2 Manifest (`combos.tsv`)

One row per (torch × cuda × python), with an optional fifth column:

```
torch	cuda	python	os_scope	pyg
2.5.1	cu124	3.10	ubuntu22
2.7.1	cu128	3.10	ubuntu22	torch_scatter,torch_sparse
```

- `os_scope`: documentation + audit input (a row containing `centos78` /
  `glibc2.17` asserts every wheel in its closure is
  `linux_x86_64`/`manylinux1`/`manylinux2014`/`manylinux_2_17` — see §6.2).
- `pyg` (optional): `full` (default) | `none` | comma list of pyg package
  names — handles torch-only rows and the reduced package set on torch ≥ 2.9
  pages.
- The torch → torchvision/triton mapping is skill **data**
  (`.agents/skills/add-wheels/scripts/versions.tsv`), extended without
  touching code; torchaudio always equals the torch version.

### 5.3 Download mechanism

Primary: **`pip download` with cross-environment flags** from this host (no
docker dependency; pip evaluates environment markers against
`--python-version`). Per manifest row:

```bash
pip download \
  --dest staging/ \
  --index-url https://download.pytorch.org/whl/cu124 \
  --extra-index-url https://pypi.tuna.tsinghua.edu.cn/simple \
  --python-version 3.10 --implementation cp --abi cp310 \
  --platform linux_x86_64 \
  --platform manylinux1_x86_64 \
  --platform manylinux2010_x86_64 \
  --platform manylinux2014_x86_64 \
  --platform manylinux_2_17_x86_64 \
  --platform manylinux_2_28_x86_64 \
  --only-binary=:all: \
  torch==2.5.1+cu124 torchvision==0.20.1+cu124 torchaudio==2.5.1+cu124
```

Notes:

- The platform set must cover every tag in the combo's closure: torch ≤ 2.6
  era wheels are `linux_x86_64`; nvidia cu11/cu12 pins are
  `manylinux1`/`manylinux2014`; triton ≤ 3.2 is `manylinux_2_17`; cu126/cu128
  era adds `manylinux_2_28`/`manylinux_2_27` (add
  `--platform manylinux_2_27_x86_64` for cu128 rows).
- pip resolves the exact nvidia/triton pins from torch's METADATA
  automatically — never hand-maintain the nvidia list.
- Idempotent: existing files in `staging/` are kept, so re-runs are cheap.
- If download.pytorch.org ever becomes unreachable, swap `--index-url` for
  `-f https://mirrors.aliyun.com/pytorch-wheels/cu124/` + tsinghua index
  (aliyun is a plain listing → find-links mode).

pyg wheels, per row (note `--no-deps` and the page URL encoding):

```bash
pip download \
  --dest staging/ \
  --no-deps --only-binary=:all: \
  --python-version 3.10 --implementation cp --abi cp310 \
  --platform linux_x86_64 \
  -f "https://data.pyg.org/whl/torch-2.5.0+cu124.html" \
  torch_scatter torch_sparse torch_cluster torch_spline_conv pyg_lib
```

(`+` in the page name may need `%2B`; data.pyg.org serves wheel hrefs as
`%2B`-encoded relative paths — verified downloadable.)

Alternative to cross-flags: run plain `pip download` inside `python:3.X`
docker images (interpreter matches → no `--python-version/--abi` needed).
Only if docker-hub pulls are available; the cross-flag route has no external
dependency beyond the three verified sources.

### 5.4 What NOT to do

- Do not run `pip download` without `--only-binary=:all:` — a missing wheel
  (e.g. cp313 pyg on torch 2.5) would otherwise fetch the sdist and the
  audit would silently pass a source tarball into the cache.
- Do not point `--index-url` at tsinghua for the torch family — tsinghua's
  torch is the default-CUDA PyPI build and would shadow nothing but pollute
  the cache with the wrong builds.
- Do not stock `torch_geometric` ≤ 2.3.x (sdist-only upstream) under an
  `--only-binary` policy; require torch_geometric ≥ 2.4 in client docs.

---

## 6. Validation

### 6.1 Static audit (`.agents/skills/add-wheels/scripts/audit.py`, run after every fetch)

For every manifest row assert:

1. `torch-<ver>+<cu>-cp<tag>-*.whl`, `torchvision-…`, `torchaudio-…` present
   for the row's python tag;
2. every `Requires-Dist` nvidia/triton pin of that torch wheel has a matching
   file in `staging/` (parse the wheel METADATA — no hardcoded lists);
3. pyg: `torch_scatter/sparse/cluster/spline_conv (+pyg_lib)` with the right
   `+ptXYcuZZZ` tag and python tag present;
4. **platform-tag audit**: no wheel in a `centos78` row's closure is tagged
   `manylinux_2_27`/`manylinux_2_28` (catches the glibc boundary
   mechanically);
5. no sdists (`*.tar.gz`) anywhere in `staging/`;
6. reverse check: every file in `staging/` belongs to some manifest row or to
   a row's computed closure (keeps the dir explainable).

### 6.2 Server-level smoke test

After publishing (§7), against the running container:

```bash
curl -s localhost:8080/simple/torch/           # all +cu versions listed, %2B-encoded hrefs
curl -s localhost:8080/simple/torch-scatter/   # local wheels, no redirect
curl -s -o /dev/null -w '%{http_code}\n' localhost:8080/simple/numpy/   # 301/302/303 → tsinghua
```

Watch `logs/access.log` during §6.3: every torch/nvidia/pyg request must be a
local 200; a 302 for any of them means the cache is incomplete (partial-
stocking trap made visible).

### 6.3 End-to-end install tests (the decisive gate)

Per OS class, in disposable containers against the running server:

- **Ubuntu 22 class**: `python:3.X` images (bookworm glibc 2.36 ≈ covers
  ubuntu22's 2.35), or `ubuntu:22.04` + `uv python install 3.X` for exactness.
- **CentOS 7.8**: `centos:7` + `uv python install 3.X`
  (python-build-standalone targets glibc 2.17; `ldd --version` confirms
  2.17). This empirically re-proves the §2.2 boundary for every `centos78`
  manifest row — the install must succeed **and** pick only
  `linux_x86_64`/`manylinux_2_17` wheels. **Driver-level validation can only
  happen on the real host** (cube165, driver 515.43.04): after installing the
  `centos78` row there, run an actual GPU op —
  `python -c "import torch; x=torch.randn(1024,1024,device='cuda'); print((x@x).sum().item(), torch.version.cuda)"` —
  because minor-version-compatibility caveats (PTX JIT, post-11.7 driver
  features) only surface at kernel-launch time, not at import.

Test per representative row:

```bash
pip install --index-url http://<server>:8080/simple --trusted-host <server> \
  torch==2.5.1+cu124 torchvision==0.20.1+cu124 torchaudio==2.5.1+cu124 \
  torch-scatter==2.1.2+pt25cu124 torch-sparse==0.6.18+pt25cu124 \
  torch-cluster==1.6.3+pt25cu124 torch-spline-conv==1.2.2+pt25cu124
python -c "import torch, torch_scatter; print(torch.__version__, torch.version.cuda)"
```

(No GPU needed: import + `torch.version.cuda` string validates the build;
`torch.cuda.is_available()` is False on GPU-less hosts and that is fine.)
Repeat the equivalent with `uv pip install` for one row to confirm uv's
redirect-following against the fallback (uv follows 303s like pip —
verified in the uv source note).

Open item: docker-hub reachability for `centos:7` / `python:*` pulls from
this network is untested — check before relying on 6.3; if blocked, import
the images through the same controlled channel used for other artifacts.

---

## 7. Publish

```bash
rsync -a --info=stats1 staging/ packages/
docker compose restart   # pypiserver rescans the dir at startup
```

Then §6.2 + §6.3. Rollback is `rsync --delete` from a dated snapshot of
`packages/` (take one before each publish: `cp -al packages packages.YYYYMMDD`
— hardlinks, near-free).

---

## 8. Client-side rules (to document for users)

pip (`/etc/pip.conf` or env) and uv both point at the single private index;
nothing else changes versus the design doc. The cache adds two pinning rules:

1. **Always pin the full local version** for the torch family:
   `torch==2.5.1+cu124 torchvision==0.20.1+cu124 torchaudio==2.5.1+cu124`.
   A bare `torch==2.5.1` resolves to the highest-sorting stocked CUDA build
   (§2.7) — deterministic but likely not what you want.
2. **Pin pyg extensions to the matching `+ptXYcuZZZ` build** (strategy A),
   e.g. `torch-scatter==2.1.2+pt25cu124`. The pair must match the torch pin's
   (torch × CUDA).
3. `torch_geometric` itself needs no special handling — any ≥ 2.4 version
   from the fallback works; pick per project convention.
4. For uv over plain http: `UV_INSECURE_HOST=<server>` (pip:
   `trusted-host`).

---

## 9. Operations & maintenance

- **Adding a combo** = add rows to `combos.tsv` → run fetch → audit →
  publish. No code changes. Re-runs are idempotent and dedup by filename.
- **Rebuild triggers**: a new torch patch release may bump nvidia pins (e.g.
  2.6.0 added `nvidia-cusparselt-cu12`); a new torch minor adds/retires CUDA
  lines and python tags; data.pyg.org pages trail torch releases (today:
  torch ≤ 2.12.1). Re-derive the manifest from the live indexes when
  extending, don't copy this document's tables blindly — they are a 2026-07
  snapshot.
- **Monitoring**: `logs/access.log` — local hits are 200, fall-throughs are
  302. Any 302 for `torch*`, `nvidia-*`, `triton`, `torch_*` indicates a
  cache gap; alert on it.
- **Disk watch**: publish snapshots are hardlinked, but `packages/` itself
  grows monotonically; budget per §4.2 before adding rows (134 GB free at
  planning time).

## 10. Risks & open questions

| Risk | Mitigation |
|---|---|
| Combo list guessed, not demand-driven → wasted disk or missing combos | collect the lab's actual requirement pins *before* the first big fetch; manifest makes changes cheap |
| docker-hub unreachable → §6.3 blocked | test pulls early; fallback: import images via controlled channel, or run e2e on a real CentOS 7.8 host |
| pyg page lag for a brand-new torch release | pin torch to the newest pyg-covered version; check data.pyg.org before promising a combo |
| cp313 pyg gap on torch 2.5/2.6 (only `pyg_lib`) | drop cp313 from those rows or accept pyg_lib-only |
| `manylinux_2_27` cu128 nvidia wheels and `pip download --platform` | include `manylinux_2_27_x86_64` in the platform set for cu128 rows |
| pypiserver filename parsing of `+`/local versions | covered by §6.2/§6.3 (pypiserver already serves local versions correctly in practice; verify once, then trust) |
| users installing unpinned torch get highest-CUDA build | client docs (§8); optionally stock only one CUDA line per torch version to make even unpinned installs safe |
