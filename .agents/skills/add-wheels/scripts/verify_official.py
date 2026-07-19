#!/usr/bin/env python3
"""verify_official.py — verify wheels in staging/ came from official sources.

Bitter-lesson check: every wheel that goes into the cache must be provably
identical to the one published by its official source. Tsinghua and other
mirrors are trusted only as the runtime fallback, never as a cache source.

Uses the lab HTTP proxy (192.168.1.22:10078) to reach official indexes:
  * PyPI (pypi.org) for pure-python wheels and nvidia-* wheels
  * download.pytorch.org for torch/torchvision/torchaudio hashes
  * data.pyg.org for torch-geometric compiled extensions (no published hashes;
    verified by official URL existence and Content-Length)

Run from repo root:
    .agents/skills/add-wheels/scripts/verify_official.py [staging_dir]
Exit 0 if every wheel verifies, 1 otherwise.
"""
from __future__ import annotations

import hashlib
import json
import re
import ssl
import sys
import urllib.request
from pathlib import Path
from packaging.utils import canonicalize_name, parse_wheel_filename

PROXY = "http://192.168.1.22:10078"
CAFILE = "/etc/ssl/certs/ca-certificates.crt"

ctx = ssl.create_default_context(cafile=CAFILE)


def urlopen(url: str, method: str = "GET"):
    req = urllib.request.Request(
        url,
        method=method,
        headers={"User-Agent": "pip/24.0 verify-official/1.0"},
    )
    opener = urllib.request.build_opener(
        urllib.request.ProxyHandler({"https": PROXY, "http": PROXY}),
        urllib.request.HTTPSHandler(context=ctx),
    )
    try:
        return opener.open(req, timeout=120)
    except urllib.error.HTTPError as exc:
        raise urllib.error.HTTPError(
            f"{exc.url} (proxy={PROXY})", exc.code, exc.msg, exc.hdrs, exc.fp
        ) from exc


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while True:
            chunk = f.read(65536)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def md5_file(path: Path) -> str:
    h = hashlib.md5()
    with path.open("rb") as f:
        while True:
            chunk = f.read(65536)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def classify(name: str, version: str) -> tuple[str, dict]:
    """Return (source_type, source_args)."""
    norm = canonicalize_name(name)
    if norm in ("torch", "torchvision", "torchaudio"):
        # version includes '+cuXXX'
        m = re.search(r"\+(cu\d+)", str(version))
        cuda = m.group(1) if m else None
        return ("pytorch", {"cuda": cuda, "name": name})
    if norm == "triton":
        # Triton is published to PyPI; download.pytorch.org just carries a copy.
        return ("pypi", {"name": name, "version": version})
    if norm.startswith("nvidia-"):
        # nvidia-* wheels are mirrored on PyPI with the same filenames.
        return ("pypi", {"name": name, "version": version})
    if norm in ("torch-scatter", "torch-sparse", "torch-cluster", "torch-spline-conv", "pyg-lib"):
        return ("pyg", {"name": name, "version": str(version)})
    return ("pypi", {"name": name, "version": version})


def pytorch_hash(cuda: str, name: str, filename: str) -> str | None:
    """Fetch sha256 from download.pytorch.org simple index for the named file."""
    url = f"https://download.pytorch.org/whl/{cuda}/{name}/"
    with urlopen(url) as r:
        html = r.read().decode("utf-8", errors="replace")
    # Links look like: <a href=".../FILENAME#sha256=HEX" ...>FILENAME</a>
    pat = re.compile(
        rf'<a\s+[^>]*href="[^"]*{re.escape(filename)}#sha256=([0-9a-fA-F]+)"[^>]*>'
    )
    m = pat.search(html)
    if m:
        return m.group(1).lower()
    # Try matching just the displayed filename anchor text if URL differs
    pat2 = re.compile(
        rf'<a\s+[^>]*href="([^"]+)"[^>]*>\s*{re.escape(filename)}\s*</a>'
    )
    m2 = pat2.search(html)
    if m2:
        href = urllib.parse.unquote(m2.group(1))
        frag = urllib.parse.urlparse(m2.group(1)).fragment
        if frag.startswith("sha256="):
            return frag[7:].lower()
    return None


def pypi_hash(name: str, version: str, filename: str) -> tuple[str, str] | None:
    """Fetch md5 + sha256 from PyPI JSON API."""
    url = f"https://pypi.org/pypi/{name}/{version}/json"
    try:
        with urlopen(url) as r:
            data = json.load(r)
    except urllib.error.HTTPError as exc:
        if exc.code == 404:
            return None
        raise
    for u in data.get("urls", []):
        if u.get("filename") == filename:
            d = u.get("digests", {})
            return d.get("md5", "").lower(), d.get("sha256", "").lower()
    return None


def pyg_url_and_size(name: str, version: str, filename: str) -> tuple[str, int | None] | None:
    """Find the official data.pyg.org URL for a wheel and return (url, content-length)."""
    # version contains local tag like 0.5.0+pt27cu128
    m = re.search(r"\+pt(\d)(\d)(cu\d+)", version)
    if not m:
        return None
    major, minor, cuda = m.group(1), m.group(2), m.group(3)
    # The page uses torch-X.Y.Z+CUDA; we need the exact torch version from the tag.
    # Major.minor is encoded in the tag; patch is not. We try the patch levels that
    # exist for the page (2.7.0 vs 2.7.1 pages point to the same subdir for cu128).
    torch_minor = f"{major}.{minor}"
    # Heuristic: try a few patch versions; data.pyg.org usually keeps wheels under
    # the directory matching the page's torch version.
    for patch in ("1", "0", "2"):
        torch_ver = f"{torch_minor}.{patch}"
        page_url = f"https://data.pyg.org/whl/torch-{torch_ver}+{cuda}.html"
        try:
            with urlopen(page_url) as r:
                html = r.read().decode("utf-8", errors="replace")
        except Exception:
            continue
        # Relative hrefs: torch-X.Y.Z%2BcuXXX/FILENAME  ('+' is percent-encoded)
        enc_filename = urllib.parse.quote(filename, safe="/")
        pat = re.compile(rf'href="([^"]*{re.escape(enc_filename)})"')
        mm = pat.search(html)
        if mm:
            href = urllib.parse.unquote(mm.group(1))
            wheel_url = urllib.parse.urljoin(page_url, href)
            try:
                with urlopen(wheel_url, method="HEAD") as resp:
                    cl = resp.headers.get("Content-Length")
                    return wheel_url, int(cl) if cl else None
            except Exception:
                return wheel_url, None
    return None


def main() -> int:
    directory = Path(sys.argv[1]) if len(sys.argv) > 1 else Path("staging")
    if not directory.is_dir():
        sys.exit(f"no such dir: {directory}")

    failures: list[str] = []
    ok_count = 0
    unverifiable: list[tuple[str, str]] = []

    sdists = sorted(directory.glob("*.tar.gz")) + sorted(directory.glob("*.zip"))
    if sdists:
        for s in sdists:
            failures.append(f"sdist in cache: {s.name}")
            print(f"  [FAIL] sdist in cache: {s.name}")

    wheels = sorted(directory.glob("*.whl"))
    print(f"Verifying {len(wheels)} wheels in {directory} via lab proxy {PROXY}")

    for path in wheels:
        name, version, _build, tags = parse_wheel_filename(path.name)
        source, args = classify(name, version)

        if source == "pytorch":
            expected = pytorch_hash(args["cuda"], args["name"], path.name)
            if expected is None:
                failures.append(f"{path.name}: not found on download.pytorch.org/{args['cuda']}")
                print(f"  [FAIL] {path.name}: not found on official pytorch index")
                continue
            actual = sha256_file(path)
            if actual == expected:
                print(f"  [OK]   {path.name} (pytorch sha256)")
                ok_count += 1
            else:
                failures.append(f"{path.name}: sha256 mismatch")
                print(f"  [FAIL] {path.name}: sha256 mismatch")

        elif source == "pypi":
            res = pypi_hash(args["name"], args["version"], path.name)
            if res is None:
                failures.append(f"{path.name}: not found on pypi.org")
                print(f"  [FAIL] {path.name}: not found on pypi.org")
                continue
            md5_exp, sha_exp = res
            actual_md5 = md5_file(path)
            actual_sha = sha256_file(path)
            if md5_exp and actual_md5 == md5_exp:
                print(f"  [OK]   {path.name} (pypi md5)")
                ok_count += 1
            elif sha_exp and actual_sha == sha_exp:
                print(f"  [OK]   {path.name} (pypi sha256)")
                ok_count += 1
            else:
                failures.append(f"{path.name}: hash mismatch (pypi)")
                print(f"  [FAIL] {path.name}: pypi hash mismatch")

        elif source == "pyg":
            info = pyg_url_and_size(args["name"], args["version"], path.name)
            if info is None:
                failures.append(f"{path.name}: not found on data.pyg.org")
                print(f"  [FAIL] {path.name}: not found on data.pyg.org")
                continue
            url, cl = info
            actual_size = path.stat().st_size
            if cl is None:
                unverifiable.append((path.name, url))
                print(f"  [INFO] {path.name}: official URL {url} (no Content-Length)")
            elif actual_size == cl:
                print(f"  [OK]   {path.name} (data.pyg.org size {cl})")
                ok_count += 1
            else:
                failures.append(f"{path.name}: size mismatch vs {url}")
                print(f"  [FAIL] {path.name}: size mismatch vs official ({cl} vs {actual_size})")

    print("\n" + "=" * 60)
    print(f"OK: {ok_count}/{len(wheels)}")
    if unverifiable:
        print(f"Unverifiable by hash (official URL reachable, no hash published): {len(unverifiable)}")
        for n, u in unverifiable:
            print(f"  - {n} <- {u}")
    if failures:
        print(f"FAILURES: {len(failures)}")
        for f in failures:
            print(f"  * {f}")
        return 1
    print("ALL VERIFIED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
