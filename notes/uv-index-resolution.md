# How uv Resolves Package Versions Across Multiple Indexes

> Source-code investigation of **uv 0.10.8** (Rust), cloned to
> [`.src/uv-0.10.8`](../.src/uv-0.10.8) and matching the system binary
> (`uv 0.10.8` at `~/.local/bin/uv`).
>
> Companion to [`pip-index-resolution.md`](pip-index-resolution.md), which
> covers the same question for pip. uv is **not** Python — its resolver lives
> in the Rust crates under `crates/`.

This note answers one specific question:

**When more than one package index is configured, how does uv decide *which
version* of a package to install — and does it matter *which index* that
version came from?**

The short answer is the most important thing to take away, so it comes first.

---

## TL;DR

**By default (`index-strategy = "first-index"`), uv stops at the first index
that contains a given package name and never considers versions from later
indexes.** Index origin is first-class. That is the inverse of pip, which
pools every index and picks the highest version regardless of origin.

Concretely, with

```
--index <private-mirror>          # extra / implicit index (higher priority)
--default-index <tsinghua>        # default index (lowest priority)
# or the legacy pip-compatible pair:
# --extra-index-url <private>  --index-url <tsinghua>
```

uv (default strategy):

1. builds an ordered index list:
   **`[implicit/extra indexes…, default index]`** — extras first, default last;
2. for each package, walks that list **serially** and **stops** at the first
   index that has the package;
3. candidate versions are limited to that one index;
4. among those candidates, picks the best (typically highest) compatible
   version.

Because step 2 is index-aware, a higher version living on Tsinghua **cannot**
shadow a package that already exists on the private mirror. That is exactly
the property pip lacks, and it is why this repo’s private-mirror design is
*forced* by pip but only *optional* (still recommended) with uv.

There are also two opt-in “unsafe” strategies that move closer to pip, plus
first-class features pip does not have: **named indexes**, **per-package
index pins** (`tool.uv.sources`), and **`explicit` indexes**.

---

## 1. How the index list is built

### 1.1 Config surface

Modern uv config (preferred):

| Concept | TOML / CLI / env |
|---|---|
| Named extra index | `[[tool.uv.index]]` / `--index` / `UV_INDEX` |
| Default (lowest-priority) index | `default = true` on an index / `--default-index` / `UV_DEFAULT_INDEX` |
| Legacy pip primary | `--index-url` / `UV_INDEX_URL` → treated as default |
| Legacy pip extra | `--extra-index-url` / `UV_EXTRA_INDEX_URL` → treated as extra |
| Flat find-links style | `format = "flat"` or `--find-links` / `UV_FIND_LINKS` |
| Disable registry | `--no-index` |
| Multi-index policy | `--index-strategy` / `UV_INDEX_STRATEGY` / `index-strategy` |

From the docs and `IndexLocations` construction: legacy flags map as

```
--index-url         ≡  --default-index   (unnamed, default = true)
--extra-index-url   ≡  --index           (unnamed extra)
```

### 1.2 Ordered consultation list

`IndexLocations::indexes` — `crates/uv-distribution-types/src/index_url.rs`:

```rust
/// Prioritizes the extra indexes over the default index.
pub fn indexes(&'a self) -> impl Iterator<Item = &'a Index> + 'a {
    self.implicit_indexes()   // non-default, non-explicit
        .chain(self.default_index())
        .filter(|index| !index.explicit)
}
```

So the walk order is always:

```
[ extra / implicit indexes in definition order ]  +  [ default index last ]
```

Explicit indexes are **excluded** from this automatic walk — they only
participate when a package is pinned to them (see §5).

If no default is configured, uv injects PyPI
(`https://pypi.org/simple`) as the default. Setting `default = true` on
another index (or using `--default-index`) **replaces** that PyPI default.

> Note: the doc-comment on `Index.default` in `index.rs` says marking an
> index default moves it to the “front / highest priority.” That comment is
> misleading relative to the actual iterator and to `docs/concepts/indexes.md`,
> which correctly state: **the default index is always lowest priority.**
> Trust the `indexes()` chain order and the docs, not that one comment.

### 1.3 Per-request expansion

For a package name `foo`, each Simple index URL is expanded to
`<base>/simple/foo/` (trailing slash required for relative link resolution),
then fetched. Same shape as pip’s Simple API client.

---

## 2. The three index strategies

Defined in `crates/uv-configuration/src/build_options.rs` as `IndexStrategy`:

| Strategy | CLI value | Default? | Fetch | Version selection |
|---|---|---|---|---|
| **FirstIndex** | `first-index` | **yes** | serial; stop at first hit | only that index’s versions |
| **UnsafeFirstMatch** | `unsafe-first-match` | no | concurrent; all indexes | walk indexes in order; first index with a *compatible* version wins (exhaust earlier indexes before later ones) |
| **UnsafeBestMatch** | `unsafe-best-match` | no | concurrent; all indexes | merge all versions; pick best (≈ pip) |

Source commentary (paraphrased from the enum docs):

* **`FirstIndex`** — “most secure”; deliberately **differs from pip**.
* **`UnsafeFirstMatch`** — still index-ordered; if version *V* is
  incompatible on index 0, that same *V* is **not** reconsidered on index 1
  even if index 1 has a compatible wheel tag for *V* (PEP 708-ish).
* **`UnsafeBestMatch`** — “most closely matches pip’s behavior,” but opens
  **dependency confusion** attacks (e.g. the December 2022 `torchtriton`
  incident).

Env / config:

```bash
UV_INDEX_STRATEGY=first-index          # default
uv pip install --index-strategy unsafe-best-match …
```

```toml
# uv.toml or [tool.uv] in pyproject.toml
index-strategy = "first-index"
```

---

## 3. Fetch path (`RegistryClient::simple_detail`)

`crates/uv-client/src/registry_client.rs`:

### 3.1 `FirstIndex` (default)

```text
for each index in order:
    fetch simple page for package
    if Found     → record it, break
    if NotFound  → continue
    if status failure we don't ignore (401/403 by default) → break (do NOT continue)
```

So a hard auth failure on an earlier index **stops the search** rather than
falling through (unless that index’s `ignore-error-codes` / status strategy
says otherwise). A `404` is always “NotFound” and continues.

### 3.2 `UnsafeBestMatch` / `UnsafeFirstMatch`

All indexes are queried **concurrently** (buffered stream). Auth failures
are ignored for the purpose of continuing the search. Every index that
returns metadata contributes a `VersionMap`.

### 3.3 Redirects (required for this repo’s server fallback)

pypiserver answers “package not stocked locally” with **HTTP 302/303** to
`<fallback-url>/<package>/`. uv follows redirects:

* `RedirectPolicy::RetriggerMiddleware` on the registry client
* `execute_with_redirect_handling` treats **301, 302, 303, 307, 308** as
  redirects (`crates/uv-client/src/base_client.rs`)
* After the redirect, metadata parsing uses the **final response URL** as
  the base for relative file links — so Tsinghua-relative wheel hrefs work.

**Implication for this repo:** a client that points uv at only the private
server still gets Tsinghua packages transparently, same as pip.

---

## 4. Candidate selection (`CandidateSelector`)

Once fetch returns one or more `VersionMap`s (one per contributing index),
`select_no_preference` in
`crates/uv-resolver/src/candidate_selector.rs` chooses a version:

### 4.1 Default / non–`UnsafeBestMatch` path

```rust
// simplified
version_maps.iter().find_map(|version_map| {
    Self::select_candidate(version_map.iter(range).rev(), …)  // highest first
})
```

`find_map` means: **try the first map (first index) completely; only if it
yields no compatible candidate, try the next.** Combined with the
`FirstIndex` fetch that returns a single map, this is “first index owns the
package.”

With `UnsafeFirstMatch` the fetch may return multiple maps, but selection
still walks them in index order and prefers an earlier index’s compatible
version over a later index’s higher version.

### 4.2 `UnsafeBestMatch` path

Maps are **k-merged** by version (highest first; index order is only a
tie-break for *identical* versions). That is the pip-like “highest version
wins across all indexes” behavior.

### 4.3 Comparison table

Assume private is an **extra** index (higher priority) and Tsinghua is
**default** (lower priority). Package `torch` exists on both.

| What each index has | uv `first-index` | uv `unsafe-best-match` | pip |
|---|---|---|---|
| private: `2.2.0+cu121`; tsinghua: `2.5.0` | **`2.2.0+cu121` from private** | `2.5.0` from tsinghua | `2.5.0` from tsinghua |
| only private has `torch` | from private | from private | from private |
| only tsinghua has `numpy` | from tsinghua | from tsinghua | from tsinghua |
| both have `foo==1.0` | private (first) | private (tie-break) | either (order not guaranteed) |

The first row is the failure mode this private mirror exists to prevent.
**uv’s default already prevents it on the client**; pip cannot.

---

## 5. Features pip does not have

### 5.1 Pin a package to a named index

```toml
[[tool.uv.index]]
name = "lab"
url = "http://private:8080/simple"
default = true

[tool.uv.sources]
torch = { index = "lab" }
torchvision = { index = "lab" }
torchaudio = { index = "lab" }
```

Resolver path: `RequirementSource::Registry { index: Some(...), … }` is
collected into `Indexes` (`crates/uv-resolver/src/resolver/indexes.rs`).
When a package has an explicit pin, only that index is queried for it —
global strategy does not re-open other indexes for that name.

Pins can also be environment-marker disambiguated (e.g. different CUDA
indexes on Linux vs macOS).

### 5.2 Explicit indexes

```toml
[[tool.uv.index]]
name = "pytorch"
url = "https://download.pytorch.org/whl/cu121"
explicit = true
```

An `explicit` index is **omitted** from `IndexLocations::indexes()`. It is
used **only** when some package’s `tool.uv.sources` names it. That is how you
add a CUDA wheelhouse without letting every package on the internet resolve
from it.

### 5.3 `--torch-backend` (special case, optional)

`crates/uv-torch` + `RegistryClient::index_urls_for` /
`index_strategy_for`:

* When a torch backend is set (`--torch-backend cu121`, `auto`, …), packages
  in the torch ecosystem (`torch`, `torchvision`, `torchaudio`, `triton`, …)
  are resolved against **PyTorch’s own indexes**, not the user’s configured
  indexes.
* For those names the strategy is forced to **`UnsafeFirstMatch`**.

That path is an **alternative** to stocking CUDA wheels on the private
mirror. For *this* repo’s goal (deterministic, operator-curated CUDA
builds), leave `--torch-backend` / `UV_TORCH_BACKEND` **unset** so torch
comes from the private server like everything else.

---

## 6. Authentication and error handling (brief)

* Credentials: URL-embedded, `UV_INDEX_<NAME>_USERNAME` /
  `UV_INDEX_<NAME>_PASSWORD`, netrc, keyring.
* Under `first-index`, **401/403** stop the multi-index walk (unless
  `ignore-error-codes` / index-specific strategy allows them). PyTorch’s
  index is a known special case that returns 403 for missing packages.
* **404** always means “try next index.”
* Cross-origin redirects do **not** propagate credentials by default
  (important if the private server 303s to Tsinghua — which is public and
  needs no auth).

---

## 7. Side-by-side with pip

| Concern | pip (see `pip-index-resolution.md`) | uv 0.10.8 (default) |
|---|---|---|
| Multi-index version ranking | highest version across **all** indexes | versions from **first** index that has the package |
| Index order effect | almost none (tie-break only) | decisive under `first-index` |
| Closest uv knob to pip | n/a | `index-strategy = "unsafe-best-match"` |
| Per-package “use only this index” | **does not exist** | `tool.uv.sources` + named indexes |
| Index usable only when pinned | no | `explicit = true` |
| Dependency-confusion posture | vulnerable by model | protected by default |
| Follows 302/303 fallback | yes | yes |
| Lockfile with index provenance | no (requirements only) | `uv.lock` |

---

## 8. Implications for this private mirror

### 8.1 Why the server design still stands

This repo puts Tsinghua **behind** pypiserver as `--fallback-url` and asks
clients for a **single** `--index-url` / `--default-index`. That design was
driven by pip’s index-blind ranking.

With uv it is **still the right default architecture**, because:

1. **One config works for every client** — pip, uv, poetry, CI images that
   still call pip. Server-side policy does not depend on every machine
   setting `index-strategy` correctly.
2. **Fallback is transparent** — uv follows 303 the same way pip does; no
   second index entry needed for “everything else.”
3. **No empty-page trap** — some multi-index setups break if the first index
   returns an empty Simple page (package “exists” with zero files). Server
   303 avoids that class of bug: unstocked names never look like a local hit.
4. **Operational clarity** — access logs on the private server show what was
   served locally vs redirected.

### 8.2 What uv *adds* on top of the same server

| Benefit | How |
|---|---|
| Safer multi-index *if* you ever add a second index | default `first-index` keeps private torch authoritative |
| Explicit package→index pins | `tool.uv.sources` without changing server routing |
| Reproducible environments | `uv lock` / `uv sync` against the private Simple API |
| Matching Python tags to stocked wheels | `uv python install 3.11` + install into that interpreter |
| Speed | Rust resolver + aggressive Simple/API + wheel cache |

Recommended client config against this server:

```bash
# single index — server fallback handles the rest
export UV_DEFAULT_INDEX=http://<private-host>:8080/simple
export UV_INSECURE_HOST=<private-host>   # if plain HTTP

uv venv --python 3.11
uv pip install 'torch==<VER>+<CU>' torchvision torchaudio torch-geometric
```

Or in project config:

```toml
[[tool.uv.index]]
name = "lab"
url = "http://<private-host>:8080/simple"
default = true
```

### 8.3 What not to do

* Do **not** set `index-strategy = "unsafe-best-match"` while also listing a
  public index that carries torch — that reintroduces the pip failure mode.
* Do **not** enable `--torch-backend` if the private mirror is meant to be
  authoritative for CUDA builds; torch will bypass your server.
* Do **not** drop the server-side `nvidia-*` closure: missing CUDA runtime
  wheels still 303 to Tsinghua, which does not host them, and the install
  fails for both pip and uv.

### 8.4 Optional uv-only dual-index sketch (not required)

If every client is uv and you trust `first-index`:

```toml
[[tool.uv.index]]
name = "lab"
url = "http://private:8080/simple"
# implicit extra → consulted first

[[tool.uv.index]]
name = "tsinghua"
url = "https://pypi.tuna.tsinghua.edu.cn/simple"
default = true
# consulted only when lab does not have the package
```

With stocked torch on `lab`, uv will never take torch from Tsinghua. This
**duplicates** policy the server already enforces, and does not help pip
clients — keep the server fallback as the source of truth.

---

## 9. Methods & files reference (uv 0.10.8)

| Concern | Crate / file | Key symbol |
|---|---|---|
| Strategy enum | `uv-configuration/src/build_options.rs` | `IndexStrategy` |
| Index list / priority | `uv-distribution-types/src/index_url.rs` | `IndexLocations::indexes`, `implicit_indexes`, `default_index` |
| Named / explicit / default index | `uv-distribution-types/src/index.rs` | `Index { name, url, explicit, default, … }` |
| Fetch + strategy dispatch | `uv-client/src/registry_client.rs` | `simple_detail`, `index_strategy_for`, `index_urls_for` |
| Redirect following | `uv-client/src/base_client.rs` | `RedirectPolicy`, `execute_with_redirect_handling`, `request_into_redirect` |
| Version pick | `uv-resolver/src/candidate_selector.rs` | `select_no_preference` |
| Per-package pin map | `uv-resolver/src/resolver/indexes.rs` | `Indexes::from_manifest` |
| Torch index override | `uv-torch/src/backend.rs` | `TorchStrategy::applies_to`, `index_urls` |
| CLI flags | `uv-cli/src/lib.rs` | `--index-strategy`, `--index`, `--default-index`, … |
| Settings / TOML | `uv-settings/src/settings.rs` | `index_strategy` default `"first-index"` |
| User-facing docs | `docs/concepts/indexes.md`, `docs/pip/compatibility.md` | multi-index behavior vs pip |

Local clone used for this note:

```
.src/uv-0.10.8   # git tag 0.10.8 (c021be36…)
```

---

## 10. TL;DR — one line

> **Pip is index-blind (highest version wins across every index); uv is
> index-first by default (first index that has the package owns it), with
> optional pip-like mode and real per-package index pins.** Use this repo’s
> private server as the sole client index so both tools stay correct; with
> uv you additionally get safer multi-index defaults, `tool.uv.sources`, and
> lockfiles on top of the same mirror.
