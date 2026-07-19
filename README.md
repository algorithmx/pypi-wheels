Pypi Private Server Dockerized 
===

This file provides guidance for working with code in this repository.

## What this project is

A **private PyPI mirror** built on [pypiserver](https://github.com/pypiserver/pypiserver). Its sole job: be the deterministic, authoritative source for a curated set of PyTorch ecosystem wheels (torch, torchvision, torchaudio, the `nvidia-*` CUDA closure, triton, and torch-geometric's compiled extensions). Everything else is 302-redirected to the Tsinghua mirror (`pypi.tuna.tsinghua.edu.cn`), which sits behind the private server as `--fallback-url`.

The client configures **exactly one index** (the private server) and installs normally — torch families come from the mirror, everything else transparently from Tsinghua.

This exists because public mirrors frequently serve the wrong `torch+cuda` build or mix CUDA toolkit versions within one install.

## What is a Python wheel?

A **wheel** is Python’s standard **built (binary) distribution** format: a ZIP archive with the `.whl` extension that already contains the package as it would be installed (pure Python and/or pre-compiled extensions). Installers such as pip only need to unpack and place files — no build step, no compiler, no running `setup.py` on the client.

Wheels are defined by [PEP 427](https://peps.python.org/pep-0427/) (historical) and the live [Binary distribution format](https://packaging.python.org/en/latest/specifications/binary-distribution-format/) spec. The other common format on PyPI is an **sdist** (source distribution, typically `*.tar.gz`), which must be built at install time. This mirror stocks **wheels only** (`--only-binary=:all:`) so clients never attempt a CUDA source build.

### Wheel filename convention

Every wheel pip downloads (or a mirror serves) follows:

```text
{distribution}-{version}(-{build tag})?-{python tag}-{abi tag}-{platform tag}.whl
```

Components are separated by `-`. None of the components may contain a bare `-` after normalization (names use `_` instead). The last three segments before `.whl` are the **compatibility tags** ([PEP 425](https://peps.python.org/pep-0425/) / [platform compatibility tags](https://packaging.python.org/en/latest/specifications/platform-compatibility-tags/)).

| Component | Meaning | Examples |
|---|---|---|
| **distribution** | Normalized package name (`-_.` runs → `_`, lowercased) | `torch`, `torch_scatter`, `nvidia_cublas_cu12` |
| **version** | Normalized [PEP 440](https://packaging.python.org/en/latest/specifications/version-specifiers/) version; may include a **local version** after `+` | `2.5.1`, `2.5.1+cu124`, `2.1.2+pt25cu124` |
| **build tag** *(optional)* | Tie-breaker when name/version/tags match; must start with a digit | `1`, `2` → `…-1-py3-none-any.whl` |
| **python tag** | Interpreter / language version the wheel targets | `py3` (any Python 3), `cp310` (CPython 3.10), `py2.py3` (compressed multi-tag) |
| **abi tag** | Application Binary Interface requirement | `none` (pure Python), `cp310` / `cp310m` (CPython ABI), `abi3` (stable ABI) |
| **platform tag** | OS / CPU / glibc baseline | `any`, `linux_x86_64`, `manylinux_2_17_x86_64`, `manylinux2014_x86_64`, `win_amd64`, `macosx_11_0_arm64` |

### Examples (how to read a filename)

| Filename | Reading |
|---|---|
| `requests-2.31.0-py3-none-any.whl` | Pure Python; any Python 3; any OS/CPU |
| `numpy-1.26.0-cp312-cp312-manylinux_2_17_x86_64.whl` | CPython 3.12 only; compiled; Linux x86_64 with glibc ≥ 2.17 |
| `torch-2.5.1+cu124-cp310-cp310-linux_x86_64.whl` | Local version `+cu124` (CUDA 12.4 build); CPython 3.10; Linux x86_64 |
| `torch_scatter-2.1.2+pt25cu124-cp310-cp310-linux_x86_64.whl` | PyG extension pinned to torch 2.5 + cu124 via local version |

**pip selection:** the installer matches the three compatibility tags against the *current* interpreter, ABI, and platform. A pure wheel (`py3-none-any`) installs everywhere; a `cp310-cp310-manylinux_2_17_x86_64` wheel only installs on CPython 3.10 on a matching Linux glibc baseline. Local versions (`+cu124`, `+pt25cu124`) sort *after* the bare version and are how this mirror distinguishes CUDA (and pyg) builds of the same release — see [Local-version resolution semantics](#local-version-resolution-semantics-relevant-when-advising-users) below.

**Inside the archive** (not the filename): `{name}-{version}.dist-info/` holds `METADATA`, `WHEEL`, and `RECORD` (file list + hashes). That metadata is what `audit.py` validates after fetch.

## Critical architectural invariants (read before changing anything)

These are load-bearing. Breaking them causes silent failures.

1. **The partial-stocking trap.** Once a package *name* exists in `packages/`, pypiserver never falls back for it. If you stock a name, you must stock it for *every* python tag in the manifest, or users get a hard "no matching distribution" instead of a fallback. Completeness per stocked name is mandatory.

2. **The entrypoint wrapper owns the invariant command.** `docker-entrypoint.sh` builds `cmd=(run --server gunicorn /data/packages)` plus the fallback. A `CMD` or compose `command:` override is *appended after* it as extra flags — it can extend but never redefine the package root or drop the fallback/logging. This is the central design decision (see `notes/private-pypi-server-design.md` §5.4).

3. **Empty fallback means `--disable-fallback`, not pypi.org.** pypiserver's *own* default fallback is `pypi.org`. An empty `FALLBACK_URL` must explicitly pass `--disable-fallback`, or absent packages leak to pypi.org — the one mirror we're avoiding.

4. **Publish via `staging/`, never directly into `packages/`.** Fetch into `staging/`, audit, then rsync into `packages/` via `publish.sh`. A half-populated served dir triggers invariant #1.

5. **Never fetch sdists.** Every fetch uses `--only-binary=:all:`. A `*.tar.gz` in the cache means a client attempts a 20-minute CUDA source build. `audit.py` fails on any sdist.

## Commands

All commands run from the repo root. The host interpreter is miniconda's python at `/AI/miniconda/bin/python3`.

```bash
# --- server (docker) ---
docker compose up -d          # build + start the mirror on :8080
docker compose ps
docker compose logs -f
docker compose restart        # rescan packages/ after publishing

# --- wheel cache pipeline (the day-to-day work) ---
SK=.agents/skills/add-wheels/scripts

# 1. edit the manifest
$EDITOR tools/combos.tsv

# 2. fetch into staging/ (idempotent — re-runs only fetch what's missing)
$SK/fetch_all.sh                                   # every manifest row
$SK/fetch_combo.sh 2.5.1 cu124 3.10                 # one row, torch family only
$SK/fetch_pyg.sh    2.5.1 cu124 3.10                # one row, pyg extensions only

# 3. validate staging/ against the manifest
$SK/audit.py                                       # [dir=staging] [tsv=tools/combos.tsv]

# 4. publish: snapshot packages/ + rsync staging/ in + restart
$SK/publish.sh                                     # local mode
$SK/publish.sh staging --remote user@host:/path    # build-machine → server over ssh

# --- smoke test against the running mirror ---
curl -s localhost:8080/simple/torch/ | head          # %2B-encoded local wheels
curl -s -o /dev/null -w '%{http_code}\n' localhost:8080/simple/numpy/   # expect 301/302/303 → tsinghua
tail -f logs/access.log                              # local hits = 200, fall-through = 302
```

`audit.py` requires the `packaging` Python package (present in the miniconda env, v25.0). It evaluates wheel METADATA and glibc platform tags against the manifest, so run it after every fetch.

**Network policy** is enforced by the fetch scripts sourcing `proxy.env` (project-local `tools/proxy.env` wins over the skill default): official pytorch/pyg repos must traverse the lab proxy `http://192.168.1.22:10078`; Tsinghua goes direct via `NO_PROXY`. Both honor pre-set `HTTPS_PROXY`/`NO_PROXY`. The scripts also set `SSL_CERT_FILE` to the system CA bundle because miniconda's own bundle lacks this network's CA.

## Data vs. code — what's safe to edit

The pipeline is **manifest-driven**: the combo set is data, not code.

| Artifact | Role | How to change |
|---|---|---|
| `tools/combos.tsv` | the manifest (project DATA): one row per (torch × cuda × python) | add/adjust rows freely |
| `.agents/skills/add-wheels/scripts/versions.tsv` | torch → (torchvision, triton) mapping (skill DATA); torchaudio always == torch | add a row to support a new torch release |
| `.agents/skills/add-wheels/scripts/*.sh`, `audit.py` | the machinery / workflow logic | edit with care — this is the code |
| `notes/*.mp4`... `notes/*.md` | verified-facts references | read-only memory, don't edit casually |

The four `notes/` documents are the project's verified-facts memory (verified against live 2026-07-18 indexes) and resolution research. Key ones:
- `private-pypi-server-design.md` — server architecture + the three invariants.
- `wheel-cache-build-plan.md` — the full stocking plan: what to stock, combo sizing, the partial-stocking trap, validation, client pinning rules.
- `pip-index-resolution.md`, `uv-index-resolution.md` — why pip/uv can't split "private=torch, tsinghua=rest" on the client, so it's enforced server-side.

## Compatibility constraints (verified 2026-07-18)

These bound every manifest row. See `notes/wheel-cache-build-plan.md` for sources.

- **glibc / OS:** CentOS 7.8 (glibc 2.17) → torch ≤ 2.6.0 and CUDA ∈ {cu118, cu121, cu124} only. cu126/cu128 and torch ≥ 2.7 need glibc ≥ 2.27/2.28 → ubuntu22 only.
- **NVIDIA driver** (runtime, not install): cu118 → driver ≥ 520 (≥ 450 via CUDA-11 minor-version compat); cu121 → ≥ 530; cu124 → ≥ 550; cu126 → ≥ 560; cu128 → ≥ 570. CUDA-12 wheels cannot run on drivers < 525. The reference CentOS host (cube165: driver 515.43.04, 2× Tesla V100/sm_70, python 3.8) therefore runs **cu118 only**, torch **≤ 2.4.1**.
- **python tags:** cp38 only ≤ 2.4.1; cp312 from 2.2.0; cp313 from 2.5.0; cp39 dropped from 2.9.0.
- **pyg page coverage** (data.pyg.org): torch 2.7 has *no* cu121/cu124 wheels; torch 2.5/2.6 pages lack cp313 for the four compiled packages; cp313 for all from torch 2.8.

A manifest row's `os_scope` column containing `centos78` or `glibc2.17` triggers `audit.py`'s glibc-2.17 platform audit (every wheel must be `linux_x86_64`/`manylinux1`/`2010`/`2014`/`2_17`).

## Local-version resolution semantics (relevant when advising users)

`2.5.1 < 2.5.1+cu118 < 2.5.1+cu121 < 2.5.1+cu124`. A bare `torch==2.5.1` resolves to the highest-sorting stocked CUDA build. Client docs must therefore mandate full pins (`torch==2.5.1+cu124`), and pyg extensions must pin the matching `+ptXYcuZZZ` build (`torch-scatter==2.1.2+pt25cu124`). Same mechanism the other way: stocking several CUDA builds of one torch version is safe *only* because users pin the full local version.

## Notes on the directory layout

- `packages/` — the **served** dir (bind-mounted → `/data/packages`). Only touched by `publish.sh`. This is what pypiserver actually serves.
- `staging/` — build area; validated, then copied into `packages/`. Where `fetch_*` write.
- `packages.20260718*` — dated hardlink snapshots of `packages/` taken by `publish.sh` for rollback.
- `logs/` — gunicorn access.log + error.log (must survive restarts).
- `.src/` — gitignored checkout of `uv-0.10.8` source (used as reference for uv's resolution behavior; not part of the build).
- `.agents/skills/add-wheels/` — the skill: `SKILL.md` (workflow knowledge + the invariants restated for context) and `scripts/` (the machinery).

## Changes that break the mirror silently — avoid

- Adding a torch row to `combos.tsv` without verifying the CUDA line runs on the target's *driver* (runtime), not just that pip can install it.
- Editing `packages/` directly instead of going through `staging/` → `publish.sh`.
- Running `fetch_combo.sh` without the proxy — downloads.pytorch.org / data.pyg.org are unreachable without it on this network.
- Forgetting `docker compose restart` after publishing — pypiserver scans `packages/` only at startup.
- Pointing `--index-url` at Tsinghua for the torch family — Tsinghua's torch is the default-CUDA PyPI build (no `+cuXXX`); it would pollute the cache with wrong builds.
