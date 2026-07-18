# How pip Resolves Package Versions Across Multiple Indexes

> Source-code investigation of **pip 24.0** (`/usr/lib/python3/dist-packages/pip/`).
> The behavior described here is stable across recent pip series
> (22.x – 26.x); only flag defaults have shifted, never the resolution model.

This note answers one specific question:

**When both `--index-url` and `--extra-index-url` are set, how does pip decide
*which version* of a package to install — and does it matter *which index*
that version came from?**

The short answer is the most important thing to take away, so it comes first.

---

## TL;DR

**Pip pools every index together and installs the single highest-sorting
version it can find — *ignoring which index each version came from*. There is
no per-package "use this index only" selector, and index origin never enters
the version-ranking formula.**

Concretely, with

```
--index-url <private-mirror>
--extra-index-url <tsinghua>
```

pip:

1. builds the ordered list `[<index-url>, *<extra-index-url>]`; order matters
   **only as a tie-break** for *identical* versions;
2. fetches the simple-index page for the package from **every** URL in that
   list and merges all found versions into **one flat candidate list**;
3. ranks that list by **version first** (plus a few secondary signals:
   hash-allow-list, yanked status, wheel-vs-sdist, wheel-tag compatibility);
4. installs the top-ranked candidate.

Because step 3 is blind to source index, a higher version living on the
`--extra-index-url` mirror always wins over a lower version on
`--index-url` — the "primary" index enjoys no protection.  This fact drives
the entire architecture of the private mirror in this repo (see
[Implications for a private mirror](#implications-for-a-private-mirror) below).

---

## 1. How the index list is built

`SessionCommandMixin._get_index_urls` — `pip/_internal/cli/req_command.py`:

```python
index_urls = []
if not options.no_index:
    url = options.index_url             # --index-url  (default: https://pypi.org/simple)
    if url:
        index_urls.append(url)          # primary first
urls = options.extra_index_urls          # --extra-index-url (repeatable → list)
if urls:
    index_urls.extend(urls)              # then the extras, in CLI order
return index_urls or None                # [<index-url>, *<extra-index-url>]
```

* `--index-url` (`-i`, `--pypi-url`), single value, defaults to
  `https://pypi.org/simple` (`cmdoptions.py`).
* `--extra-index-url`, repeatable, defaults to `[]`. Each occurrence appends.
* `--no-index` whitelists the whole list (returns `None`).

The list order is the *only* structural distinction between "primary" and
"extra". As shown below, that order never affects version *selection*.

---

## 2. Each index becomes a `Simple` page URL

`SearchScope.get_index_urls_locations` — `pip/_internal/models/search_scope.py`:

```python
def get_index_urls_locations(self, project_name):
    def mkurl_pypi_url(url):
        loc = posixpath.join(url, quote(canonicalize_name(project_name)))
        return loc + "/"                       # trailing slash for compat
    return [mkurl_pypi_url(url) for url in self.index_urls]
```

Every index — primary and extras alike — is expanded to
`<base>/simple/<normalized-name>/`. The expansion is identical for all
entries; no index gets special metadata.

---

## 3. All indexes are fetched and merged into one candidate list

`LinkCollector.collect_sources` — `pip/_internal/index/collector.py` walks the
locations, `build_source` (`sources.py`) constructs a `LinkSource` per URL,
and an `OrderedDict` dedupes by URL:

```python
index_url_sources = OrderedDict(
    build_source(loc, ...)
    for loc in self.search_scope.get_index_urls_locations(project_name)
).values()
```

`PackageFinder.find_all_candidates` — `pip/_internal/index/package_finder.py`
then **concatenates** every source's page candidates with `itertools.chain`,
with **no per-index grouping and no per-index priority**:

```python
page_candidates_it = itertools.chain.from_iterable(
    source.page_candidates()
    for sources in collected_sources      # both index_urls AND find_links
    for source in sources
    if source is not None
)
```

The result is one flat list where contribution from every index is
interleaved. At this point the provenance of each candidate is effectively
lost — and, as the next section shows, deliberately discarded.

---

## 4. The ranking formula is blind to the source index

`CandidateEvaluator._sort_key` — `pip/_internal/index/package_finder.py`:

```python
def _sort_key(self, candidate):
    ...
    has_allowed_hash = int(link.is_hash_allowed(self._hashes))
    yank_value       = -1 * int(link.is_yanked)        # not-yanked preferred
    return (
        has_allowed_hash,          # 1. allowed-hash candidates always win
        yank_value,                # 2. not-yanked beats yanked  (PEP 592)
        binary_preference,         # 3. wheels vs sdists / --prefer-binary
        candidate.version,         # 4. ← HIGHER VERSION WINS, index ignored
        pri,                       # 5. wheel PEP-425 tag compatibility
        build_tag,                 # 6. wheel build tag
    )
```

`sort_best_candidate` returns `max(candidates, key=self._sort_key)`.

**`InstallationCandidate` (`pip/_internal/models/candidate.py`) stores nothing
about which index a candidate came from** — its slots are only
`(name, version, link)`. The index is not recorded precisely because the
resolution code is designed never to weigh it.

Read that sort tuple right-to-left for intuition:
- **version** is the dominant real-world signal (`candidate.version` is a
  `packaging.version.Version`, so ordering is proper version order);
- everything to its left only breaks ties *among the same version* (hashes,
  yanked-ness, wheel-vs-sdist, wheel tag).

So given the same version number on two indexes, pip prefers, in order:
a hash-allowed file → not-yanked → a wheel over a sdist → the most
compatible wheel. *Which mirror served it plays no role.*

---

## 5. The only place index order matters: identical-version tie-break

`get_applicable_candidates` sorts with Python's **stable** `sorted`, so when
`_sort_key` compares equal the original list order wins. That order is
`file_candidates + page_candidates` (`find_all_candidates`), and
`page_candidates` preserves index-list order. Net effect **only for identical
versions across indexes**:

```
find-links  >  --index-url  >  --extra-index-url[0]  >  --extra-index-url[1]  >  ...
```

In practice this tie-break almost never decides a real install, because any
version difference — no matter how small — outranks it.

---

## 6. Walk-through examples

Assume `--index-url <private>` and `--extra-index-url <tsinghua>`.

| What each index has | What pip installs | Why |
|---|---|---|
| private: `foo==1.0`; tsinghua: `foo==2.0` | **`foo 2.0` from tsinghua** | higher version wins; origin ignored |
| both: `foo==1.0` | `foo 1.0` from whichever is seen first | identical version → stable-sort tie-break (typically `--index-url`) |
| tsinghua only has `foo` | `foo` from tsinghua | `--extra-index-url` genuinely *fills gaps* |
| same version, tsinghua offers only an sdist, private offers a wheel | **the wheel from private** | wheel outranks sdist at the same version |

The common mental model — "`--index-url` is the 'real' index and
`--extra-index-url` is just a fallback" — is **backwards**. The two are peers
for version selection; `extra` only tends to rank lower because public
indexes tend to *lag* a private one that stocks newer builds, not because pip
privileges the primary.

---

## 7. Authentication across indexes

`PipSession` (`pip/_internal/network/session.py`) passes the full
`index_urls` list to `MultiDomainBasicAuth`. When pip needs credentials for a
request it calls `_get_index_url` (`pip/_internal/network/auth.py`) which
matches the *destination* URL against the configured index list by netloc (and
longest common path prefix) to pick which stored credential to send. Both
`--index-url` and `--extra-index-url` entries participate — they are treated
as one credential pool keyed by host/path, not two separate ones.

So if only the private mirror is private, put its credentials inline in the
`--index-url` (or in `.netrc`); extras that need auth should likewise carry
their own. Pip will match per-request.

---

## 8. Implications for a private mirror (why this repo's design is what it is)

You want the private mirror to be the *authoritative* source for torch /
torch-geometric / the nvidia CUDA wheels, and a public mirror (tsinghua) for
everything else — without the public mirror ever being allowed to serve a
*different* (wrong-CUDA) torch build.

Given the resolution model above, simply configuring the private as
`--index-url` and tsinghua as `--extra-index-url` **does not achieve that**:
tsinghua is also a torch source, and pip would happily install whatever
highest torch version it finds across both — exactly the wrong-CUDA failure
you're trying to avoid.

The robust fix is to move the "which index serves what" decision **out of pip
and onto the server**, which is what this repo does:

* **Private pypiserver = the *only* index the client configures** (single
  `--index-url`, no `extra`).
* **tsinghua lives *behind* the private server** as pypiserver's
  `--fallback-url`. pypiserver's rule is the inverse of the dangerous pip
  rule: a package it *has* locally is served locally and **never** consulted
  upstream; only a package it *lacks* issues a 302 to the fallback. So:
  * torch family + nvidia wheels (stocked locally) → served by the private
    mirror, tsinghua never queried for them;
  * everything else → transparent 302 to tsinghua, served to pip as if by the
    fallback.

This gives the "authoritative torch source, public mirror for the rest"
property that pip's own index model cannot express. It also matches pip's
other guarantee — since the client points at exactly one index, there is no
cross-index version race at all.

### Levers you still need on the server side

* **Stock every `nvidia-*` wheel the torch versions declare.** Those wheels
  live only on `download.pytorch.org`, not on tsinghua. If one is missing and
  the client relied on fallback, tsinghua won't have it either and the install
  breaks — so the private mirror must carry the full closure for each
  (torch × cuda × python) triple.
* **Pin versions** (`==2.2.0+cu121`, etc.) in your requirements. Pinning
  removes the resolver's freedom entirely; the exact CUDA-tagged build exists
  only on your mirror, so the version resolves deterministically.
* If you ever *do* expose two indexes to pip directly, remember there is no
  "scope this index to these packages" knob — for that you'd need a smarter
  proxy (e.g. devpi's per-package index routing) rather than pip flags.

---

## 9. Methods & files reference

| Concern | File | Key symbol |
|---|---|---|
| Build index list | `cli/req_command.py` | `SessionCommandMixin._get_index_urls` |
| Expand to simple pages | `models/search_scope.py` | `SearchScope.get_index_urls_locations` |
| Collect links per index | `index/collector.py` | `LinkCollector.collect_sources`, `LinkCollector.create` |
| Candidate source objects | `index/sources.py` | `build_source`, `_*Source` |
| Merge all sources | `index/package_finder.py` | `PackageFinder.find_all_candidates` |
| Version ranking (index-blind) | `index/package_finder.py` | `CandidateEvaluator._sort_key` |
| Final pick | `index/package_finder.py` | `CandidateEvaluator.sort_best_candidate`, `find_best_candidate` |
| Candidate has no origin record | `models/candidate.py` | `InstallationCandidate` (slots: name, version, link) |
| Per-request credential match | `network/auth.py` | `MultiDomainBasicAuth._get_index_url` |
| Flag definitions | `cli/cmdoptions.py` | `index_url`, `extra_index_url` |
| Client-side index merge | `cli/req_command.py` | `_get_index_urls` (again) |

(The duplication — `req_command._get_index_urls` and
`collector.LinkCollector.create` each recompute
`[index_url] + extra_index_urls` — is just pip building the same ordered list
in two places; both feed the same `SearchScope`.)

---

## 10. TL;DR — one line

> Pip installs the highest version it can reach across every index; the
> "primary" index is not preferred, and an extra index can shadow it. To
> make a private mirror authoritative for a *specific* set of packages, don't
> add a second index on the client — instead make the public mirror the
> private server's *fallback*, so only missing packages ever leave your
> control.
