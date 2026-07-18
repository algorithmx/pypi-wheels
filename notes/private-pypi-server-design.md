# Private PyPI Mirror — Design Document

> Companion to [`pip-index-resolution.md`](pip-index-resolution.md), which covers
> *why* pip cannot do what we want on its own.

## 1. Goal

Run a private, minimal PyPI mirror whose job is to be the **authoritative
source for a curated set of packages** — PyTorch, torchvision, torchaudio, the
`nvidia-*` CUDA wheels they depend on, and torch-geometric (`torch-geometric`,
`torch-scatter`, `torch-sparse`, `torch-cluster`, `torch-spline-conv`) — across
multiple CUDA / Python version combinations on Ubuntu 22+.

Everything *else* should still come from the network, but from the regional
Tsinghua mirror (faster, more reliable in China) rather than PyPI directly.

The motivation: public mirrors — Tsinghua included — frequently serve the
wrong `torch+cuda` build, or mix CUDA toolkit versions within a single
install. The private mirror exists so that the CUDA-specific builds are
deterministic and under our control.

## 2. Constraint that drives the whole architecture

From the pip source investigation:

> **Pip pools every index together and installs the single highest version it
> can find, ignoring which index each version came from.** There is no
> per-package "use only this index" selector. Adding the private mirror as
> `--index-url` and Tsinghua as `--extra-index-url` would *not* keep Tsinghua
> away from torch — Tsinghua is also a torch source, and pip would install
> whichever higher torch version it finds across both, re-introducing exactly
> the wrong-CUDA failure we're avoiding.

So the division of labor — "private serves torch, Tsinghua serves the rest" —
**cannot be expressed in pip flags**. It has to be enforced on the *server*
side. That single fact dictates the architecture below.

## 3. Architecture

```
  client pip
      │  --index-url https://private:8080/simple    (the ONLY index)
      ▼
 ┌─────────────────────────────────────────────────────────────┐
 │  private pypiserver                                         │
 │   serves from /data/packages                                │
 │                                                             │
 │   torch / torchvision / torchaudio / nvidia-* / pyg  ──► 200  │   served locally
 │   everything else                                  ──► 302  │   redirect to fallback
 └──────────────────────────────────────────────────────┬──────┘
                                                        │
                                   --fallback-url ───────┘
                                                        ▼
                                              pypi.tuna.tsinghua.edu.cn
```

**pypiserver's fallback rule** (the inverse of pip's dangerous rule) is what
makes this work:

- A package that **exists** in `/data/packages` is served directly, and the
  fallback is **never consulted** for it.
- A package that does **not** exist locally returns HTTP 302 to
  `<fallback-url>/<package>/`, which pip transparently follows.

Result: torch families and friends are always served by the mirror (Tsinghua
never even sees those requests); everything else is fetched from Tsinghua as if
the client had pointed at it. The client configures exactly **one** index, so
there is no cross-index version race.

## 4. What the image is built of

```
pypiserver/pypiserver:latest          base image (Simple-API server + entrypoint)
        │
        ├─ gunicorn.conf.py            enables file-based access + error logs
        ├─ docker-entrypoint.sh        wrapper: chowns logs, owns the command,
        │                              injects --fallback-url
        └─ Dockerfile                  assembles the above; seeds FALLBACK_URL
                                       (tsinghua default); CMD []
```

Run via `docker-compose.yaml`, which bind-mounts a host `packages/` dir (the
wheels) and a `logs/` dir, and forwards `FALLBACK_URL` as an env override.

## 5. Three invariants, and why each lives where it does

The server has three pieces of configuration that must be correct or the whole
thing silently breaks. Each one is placed to resist being accidentally dropped.

### 5.1 Package root: `/data/packages`

**Requirement.** Serve the curated wheels from `/data/packages`.

**The trap.** pypiserver's *default* package directory is `~/packages`
(`pypiserver/config.py`, `PACKAGE_DIRECTORIES = [Path("~/packages")]`, →
`/root/packages`, which is empty). If you run `pypi-server run --server gunicorn`
without specifying a root, it serves from that empty directory and **every**
package — even ones you stocked — falls through to the fallback. This is the
most common misconfiguration and the first one hit during development.

**Decision.** The root is hard-coded into the *entrypoint wrapper*,
`cmd=(run --server gunicorn /data/packages)`, not into `CMD` or the compose
`command:`. A `command:` override can only append flags after it, never remove
it. The compose `command:` is intentionally `[]`.

*Rejected alternative:* set the root in the Dockerfile `CMD`. Reason: compose's
`command:` replaces `CMD` wholesale, so an override could silently drop the
root. (The same failure mode that killed the logging config in the first
version of this repo — §5.3.)

### 5.2 Upstream fallback → Tsinghua

**Requirement.** Locally-absent packages must resolve from Tsinghua, never from
`pypi.org` (our stated motivation is to avoid public-mirror unreliability, and
PyPI directly is worse on both counts).

**The trap.** pypiserver's *own* built-in default fallback is `pypi.org`. So an
"unset" or empty fallback value does **not** mean "no upstream" — it means
"fall back to pypi.org", leaking every non-stocked package to the one mirror
we're trying to avoid.

**Decision.** `FALLBACK_URL` (env var, tsinghua default in the Dockerfile) is
consumed by the wrapper:

| `FALLBACK_URL` | wrapper emits | effect |
|---|---|---|
| non-empty | `--fallback-url <value>` | absent pkg → 302 to that mirror |
| empty `""` | `--disable-fallback` | absent pkg → 404, no leak anywhere |

*Rejected alternative:* relying on pypiserver's default. Reason: the default is
pypi.org, which we explicitly don't want. The explicit `--disable-fallback`
branch is what makes "disable" mean disable.

### 5.3 Live access logging

**Requirement.** Record every client request immediately to a host-visible log
file (for audit and for knowing what is actually being served vs. falling
through).

**Trap 1.** The base image ships gunicorn with `accesslog` *disabled* and
`errorlog` sent to stdout only — so nothing is written to a file.

**Trap 2.** The original Dockerfile tried to enable logging with
`pypi-server run ... --access-logfile /data/logs/access.log`. That does not
work: `pypi-server run` does not forward arbitrary flags to gunicorn — its own
`argparse` treats `--access-logfile /data/logs/access.log` as a
`package_directory` path and aborts. (Verified from the error at startup.)

**Trap 3.** Compose's `command:` would replace the Dockerfile `CMD` and discard
any logging flags — the first bug fixed in this repo.

**Decision.** A standalone **gunicorn config file** (`gunicorn.conf.py`),
copied into the image at `/data/gunicorn.conf.py` where the base image's startup
auto-loads it. It sets `accesslog` and `errorlog` to files under
`/data/logs`. Because it is a *file* loaded implicitly, no command flag is
involved and nothing can be dropped by a `command:` override. Files (not `"-"`,
which means stdout) so logs survive container restarts.

**Trap 4 (solved alongside).** Logging writes to `/data/logs`, which is a
host-owned bind mount. The app runs as uid `9898` (`pypiserver`); the host dir
is owned by the host user, so the app gets only "other" r-x access and fails
with `PermissionError: '/data/logs/error.log' isn't writable`. The wrapper
`chown`s `/data/logs` to `pypiserver` while still root, *before* exec'ing the
real entrypoint (which drops privileges via `gosu`).

### 5.4 Why the wrapper owns the command at all

The entrypoint wrapper is the central design decision. Three things — package
root, fallback, logging — each had a different way to be misconfigured or
silently dropped, and the common failure mode was the same: **compose's
`command:` (or `CMD`) override discarding required config.**

The wrapper makes one structural rule hold for all of them:

> *The invariant core of the command is generated inside the image; anything
> coming from `CMD` / compose `command:` is **appended after it** as extra
> flags.*

So an override can *extend* the server (--port, --verbose, --authenticate,
…) but can never *redefine* the package root, drop the fallback, or disable
logging. This turned three latent breakage modes into one enforced rule.

## 6. File-by-file

### `Dockerfile`
- `FROM pypiserver/pypiserver:latest`.
- Copies `gunicorn.conf.py` (auto-loaded) and `docker-entrypoint.sh`
  (made executable).
- Seeds `ENV FALLBACK_URL=https://pypi.tuna.tsinghua.edu.cn/simple`.
- Pre-creates `/data/packages` ... actually creates `/data/logs` owned by
  `pypiserver` so the image runs even without a host bind mount.
- `ENTRYPOINT ["/docker-entrypoint.sh"]`, `CMD []`.

### `docker-entrypoint.sh`
Runs as root before the base entrypoint `gosu`s down to the `pypiserver`
user:
1. `chown -R pypiserver:pypiserver /data/logs` — makes the host-owned log
   dir writable.
2. Builds `cmd=(run --server gunicorn /data/packages)` — the invariant root +
   the base-image's default gunicorn backend.
3. Appends `--fallback-url "$FALLBACK_URL"` (non-empty) or
   `--disable-fallback` (empty).
4. `exec /entrypoint.sh "${cmd[@]}" "$@"` — hands off to the real entrypoint,
   which does its own package-dir checks and execs the server, passing any
   caller-supplied extra args last.

### `docker-compose.yaml`
- Builds the image; bind-mounts host `packages/` → `/data/packages` and
  `logs/` → `/data/logs`.
- `command: []` (append-only; relies on the image's invariant command).
- Forwards `FALLBACK_URL` from an env override (default shown in comment).
- `restart: unless-stopped`.

### `gunicorn.conf.py`
`accesslog`/`errorlog` → files under `/data/logs`; `loglevel info`; keeps the
base image's `preload_app=True, workers=1, worker_class=gevent`.

## 7. Runtime behavior (verified)

A container started with a locally-stocked `requests` wheel and an empty
`numpy`:

| Request | Status | Meaning |
|---|---|---|
| `GET /simple/requests/` | **200** + links to local wheels | served locally |
| `GET /packages/requests-2.31.0-py3-none-any.whl` | **200**, 62574 bytes | real file served |
| `GET /simple/numpy/` (fallback on) | **303** → Tsinghua | absent → upstream |
| `GET /simple/numpy/` (fallback off) | **404**, no redirect | absent, no upstream |

The running command line is:

```
pypi-server run --server gunicorn /data/packages \
    --fallback-url https://pypi.tuna.tsinghua.edu.cn/simple
```

A `command:` override (e.g. `--port 8080`) is appended; the root and fallback
stay. All hits appear immediately in `access.log`.

## 8. Populating the mirror (operational)

The mirror only knows what's in `/data/packages`. Stock it per
(**torch version** × **CUDA** × **Python**) triple, because PyTorch's Simple
index and the pyg/nvidia wheels are indexed exactly that way:

```bash
pip download \
  torch==<VER>+<CU> torchvision==<VER>+<CU> torchaudio==<VER>+<CU> \
  torch-geometric \
  --index-url https://download.pytorch.org/whl/<CU> \
  --extra-index-url https://pypi.tuna.tsinghua.edu.cn/simple \
  --find-links https://data.pyg.org/torch-<VER>+<CU>.html \
  --python-version <PY> --platform manylinux_2_17_x86_64 \
  --only-binary=:all: --dest /data/packages
```

Critical points on the server/operator side:

- **The `nvidia-*` wheel closure must be complete.** `torch` (from PyPI /
  `download.pytorch.org`) declares install requirements on
  `nvidia-cuda-runtime-cu12`, `nvidia-cudnn-cu12`, `nvidia-cublas-cu12`,
  `nvidia-cufft-cu12`, `nvidia-curand-cu12`, `nvidia-cusolver-cu12`,
  `nvidia-cusparse-cu12`, `nvidia-nccl-cu12`, `nvidia-nvtx-cu12`,
  `nvidia-nvjitlink-cu12` (the exact set depends on the torch/CUDA combo). These
  wheels live **only** on `download.pytorch.org` — Tsinghua does not have them.
  If one is missing from `/data/packages`, the client's install breaks because
  the fallback can't supply it either. So every triple must be downloaded as a
  full closure.
- **Version the wheels by Python tag.** `--python-version <PY>` ensures only
  the wheels matching that interpreter are stocked; pip picks the right
  `cp310`/`cp311`/`cp312` file from what's present.
- **Recheck when torch bumps a `nvidia-*` pin.** A new torch patch can require a
  newer `nvidia-*` build that Tsinghua won't have; re-run the download to keep
  the closure complete.

## 9. Client-side (each user machine)

Because Tsinghua lives *behind* the private server, the client configures a
**single** index and nothing else:

```ini
# /etc/pip.conf  (or ~/.config/pip/pip.conf)
[global]
index-url = https://<private>:8080/simple
trusted-host = <private>          # if using http / a self-signed cert
```

Then install exactly as normal — torch comes from the mirror, everything else
transparently from Tsinghua:

```bash
pip install torch torchvision torchaudio torch-geometric
```

To lock the CUDA build down to a known-good one (recommended), pin:

```bash
pip install torch==<VER>+<CU> torchvision==<VER>+<CU> torchaudio==<VER>+<CU> \
            torch-geometric==<VER>
```

Pinning removes the resolver's freedom entirely; the exact CUDA-tagged build
exists only on the private mirror, so the version resolves deterministically.

## 10. Design decisions & rejected alternatives (summary)

| Decision | Choice made | Rejected alternative | Why |
|---|---|---|---|
| How to split "private = torch, Tsinghua = rest" | Tsinghua as pypiserver `--fallback-url`; client uses one index | `--index-url` private + `--extra-index-url` Tsinghua on the client | pip indexes are peers; the extra index would shadow torch with wrong-CUDA builds (§2) |
| Where the package root lives | Generated in the wrapper, override appends only | Dockerfile `CMD` | `command:` replaces `CMD` → root silently dropped |
| How to enable logging | `gunicorn.conf.py` file, auto-loaded | `--access-logfile` flag on `run` | `run` doesn't forward flags to gunicorn; argparse rejects it |
| Empty fallback means… | `--disable-fallback` (true "off") | leave unset → pypypi.org | pypiserver default fallback is pypi.org; empty must explicitly disable to avoid leaking absent packages |
| Extra flags from compose | Appended after the invariant core | (n/a — this is the rule) | Keeps the image authoritative; compose only extends |

## 11. Out of scope / future

- **No authentication yet.** The mirror is assumed to be on a trusted network.
  pypiserver supports `--passwords` / `-a` if that changes.
- **No build isolation.** The server only serves pre-built wheels; it never
  builds from sdist.
- **Single point of failure / no replication.** For a cache-like mirror this is
  acceptable — Tsinghua is the fallback — but production hardening would add a
  second replica or a reverse proxy with health checks.
- **No automatic re-indexing of new torch triples.** Adding support for a new
  torch/CUDA/Python combination is an operator action today (re-run the
  download). A CI job that watches upstream and repopulates `/data/packages`
  would close that gap.
