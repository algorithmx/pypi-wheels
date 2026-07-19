#!/usr/bin/env python3
"""audit.py — verify the wheel cache matches the manifest (tools/combos.tsv).

Manifest columns (TAB-separated): torch, cuda, python, os_scope[, pyg]
  pyg: "full" (default when omitted), "none", or a comma list of package names
       (e.g. "torch_scatter,torch_sparse").

Checks, per manifest row (torch x cuda x python x os_scope):
  1. torch / torchvision / torchaudio wheels exist with the row's exact
     <ver>+<cuda> local tag and the row's python ABI (torchvision/triton
     versions come from the skill's versions.tsv).
  2. The torch wheel's METADATA dependency closure: every nvidia-* / triton
     requirement (marker-filtered for the row's python) has a matching wheel.
     (Pure-python deps are left to the runtime fallback by design.)
  3. The row's pyg packages exist with the matching +pt<maj><min><cuda> tag
     and the row's python ABI.
  4. centos78 / glibc2.17 rows: every wheel in the row's closure must carry
     only glibc-2.17-compatible platform tags (linux_x86_64 / manylinux1 /
     2010 / 2014 / 2_17 / any).
  5. No sdists (*.tar.gz / *.zip) anywhere in the cache dir.
  6. Reverse check: wheels not claimed by any row are listed as warnings.

Exit 0 = PASS, 1 = FAIL. Run from the repo root:  audit.py [dir] [tsv]
"""
from __future__ import annotations

import sys
import zipfile
from email.parser import Parser
from pathlib import Path

from packaging.markers import Marker, default_environment
from packaging.requirements import Requirement
from packaging.utils import canonicalize_name, parse_wheel_filename


def load_versions(path: Path) -> dict[str, tuple[str, str]]:
    """torch -> (torchvision, triton) from the skill's versions.tsv."""
    out = {}
    for line in path.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parts = [p.strip() for p in line.split("\t")]
        out[parts[0]] = (parts[1], parts[2])
    return out


# torchaudio always equals the torch version.
VERSIONS = load_versions(Path(__file__).parent / "versions.tsv")

CENTOS_OK_PLATFORMS = {
    "any",
    "linux_x86_64",
    "manylinux1_x86_64",
    "manylinux2010_x86_64",
    "manylinux2014_x86_64",
    "manylinux_2_17_x86_64",
}

# Base versions of the compiled pyg extensions (the +ptXXcuYYY tag is appended
# to these). pyg_lib and any unlisted name are matched by tag suffix only.
PYG_BASE = {
    "torch_scatter": "2.1.2",
    "torch_sparse": "0.6.18",
    "torch_cluster": "1.6.3",
    "torch_spline_conv": "1.2.2",
}
PYG_FULL = list(PYG_BASE) + ["pyg_lib"]

# names whose closure we stock (everything else uses the runtime fallback)
STOCKED_DEP = lambda n: n.startswith("nvidia-") or n == "triton"


def read_rows(tsv: Path) -> list[tuple[str, str, str, str, list[str]]]:
    rows = []
    for line in tsv.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parts = [p.strip() for p in line.split("\t")]
        if len(parts) < 4:
            sys.exit(f"bad row in {tsv}: {line!r} (need >=4 tab-separated fields)")
        pyg_spec = parts[4] if len(parts) > 4 and parts[4] else "full"
        if pyg_spec == "none":
            pyg_pkgs: list[str] = []
        elif pyg_spec == "full":
            pyg_pkgs = PYG_FULL
        else:
            pyg_pkgs = [p.strip() for p in pyg_spec.split(",") if p.strip()]
        rows.append((parts[0], parts[1], parts[2], parts[3], pyg_pkgs))
    return rows


class WheelIndex:
    def __init__(self, directory: Path):
        self.dir = directory
        self.by_name: dict[str, list[dict]] = {}
        self.sdists: list[str] = []
        for f in sorted(directory.iterdir()):
            if f.suffix == ".whl":
                try:
                    name, version, _build, tags = parse_wheel_filename(f.name)
                except Exception as exc:  # unparsable -> pypiserver skips it too
                    print(f"WARN: unparsable wheel filename {f.name}: {exc}")
                    continue
                entry = {
                    "file": f,
                    "version": str(version),
                    "pythons": {t.interpreter for t in tags},
                    "abis": {t.abi for t in tags},
                    "platforms": {t.platform for t in tags},
                }
                self.by_name.setdefault(canonicalize_name(name), []).append(entry)
            elif f.suffixes[-2:] in ([".tar", ".gz"],) or f.suffix == ".zip":
                self.sdists.append(f.name)

    def find(self, name: str, version: str, abi: str) -> dict | None:
        """Wheel for (name, exact version) installable on python ABI `abi`."""
        for e in self.by_name.get(canonicalize_name(name), []):
            if e["version"] != version:
                continue
            if abi in e["pythons"] or any(p.startswith("py") for p in e["pythons"]):
                return e
        return None

    def find_suffix(self, name: str, local_suffix: str, abi: str) -> dict | None:
        """Wheel for `name` whose version carries local tag `local_suffix`
        (e.g. '+pt25cu124') installable on `abi` — for pyg_lib (version floats)."""
        for e in self.by_name.get(canonicalize_name(name), []):
            if local_suffix in e["version"] and (
                abi in e["pythons"] or any(p.startswith("py") for p in e["pythons"])
            ):
                return e
        return None


def torch_metadata_requires(wheel_file: Path) -> list[Requirement]:
    with zipfile.ZipFile(wheel_file) as z:
        meta_name = next(n for n in z.namelist() if n.endswith(".dist-info/METADATA"))
        msg = Parser().parsestr(z.read(meta_name).decode())
    reqs = []
    for line in msg.get_all("Requires-Dist") or []:
        reqs.append(Requirement(line))
    return reqs


def marker_applies(req: Requirement, py: str) -> bool:
    if req.marker is None:
        return True
    env = default_environment()
    env.update({
        "python_version": py,
        "python_full_version": f"{py}.0",
        "platform_system": "Linux",
        "platform_machine": "x86_64",
        "extra": "",
    })
    return Marker(str(req.marker)).evaluate(env)


def main() -> int:
    directory = Path(sys.argv[1]) if len(sys.argv) > 1 else Path("staging")
    tsv = Path(sys.argv[2]) if len(sys.argv) > 2 else Path("tools/combos.tsv")
    if not directory.is_dir():
        sys.exit(f"cache dir {directory} does not exist")
    rows = read_rows(tsv)
    idx = WheelIndex(directory)

    failures: list[str] = []
    warnings: list[str] = []
    claimed: set[Path] = set()

    def check(row_label, ok, msg, entry=None):
        tag = "OK  " if ok else "FAIL"
        print(f"  [{tag}] {msg}")
        if not ok:
            failures.append(f"{row_label}: {msg}")
        if entry is not None:
            claimed.add(entry["file"])

    for torch_v, cuda, py, scope, pyg_pkgs in rows:
        label = f"torch={torch_v} {cuda} py={py} [{scope}]"
        abi = "cp" + py.replace(".", "")
        maj, minor = torch_v.split(".")[:2]
        print(f"\n== {label}")

        row_entries: list[tuple[str, dict | None]] = []

        # 1. torch family
        if torch_v not in VERSIONS:
            sys.exit(f"torch {torch_v} not in versions.tsv — add a row there")
        family = [
            ("torch", f"{torch_v}+{cuda}"),
            ("torchvision", f"{VERSIONS[torch_v][0]}+{cuda}"),
            ("torchaudio", f"{torch_v}+{cuda}"),
        ]
        torch_entry = None
        for name, ver in family:
            e = idx.find(name, ver, abi)
            row_entries.append((f"{name}=={ver} ({abi})", e))
            if name == "torch":
                torch_entry = e

        # 2. nvidia/triton closure from the torch wheel's own METADATA
        closure: list[tuple[str, dict | None]] = []
        if torch_entry is not None:
            for req in torch_metadata_requires(torch_entry["file"]):
                name = canonicalize_name(req.name)
                if not STOCKED_DEP(name) or not marker_applies(req, py):
                    continue
                pins = [s.version for s in req.specifier if s.operator == "=="]
                if not pins:
                    warnings.append(f"{label}: {req} not ==-pinned, cannot audit")
                    continue
                closure.append((f"{name}=={pins[0]} ({abi})", idx.find(name, pins[0], abi)))
        else:
            closure.append(("closure (needs torch wheel)", None))

        # 3. pyg extensions (per-row list from the manifest's pyg column)
        pt = f"+pt{maj}{minor}{cuda}"
        pyg: list[tuple[str, dict | None]] = []
        for name in pyg_pkgs:
            if name in PYG_BASE:
                ver = f"{PYG_BASE[name]}{pt}"
                pyg.append((f"{name}=={ver} ({abi})", idx.find(name, ver, abi)))
            else:
                pyg.append((f"{name} *{pt} ({abi})", idx.find_suffix(name, pt, abi)))

        for msg, e in row_entries + closure + pyg:
            check(label, e is not None, msg, e)

        # 4. glibc-2.17 platform audit over everything this row uses
        if "centos78" in scope or "glibc2.17" in scope:
            for msg, e in row_entries + closure + pyg:
                if e is None:
                    continue
                bad = e["platforms"] - CENTOS_OK_PLATFORMS
                if bad:
                    check(label, False, f"{e['file'].name}: platform {sorted(bad)} not centos78-safe")
                else:
                    claimed.add(e["file"])

    # 5. no sdists
    for s in idx.sdists:
        check("global", False, f"sdist in cache: {s}")

    # 6. reverse check
    extras = [
        e["file"].name
        for entries in idx.by_name.values()
        for e in entries
        if e["file"] not in claimed
    ]
    for name in extras:
        warnings.append(f"unclaimed wheel: {name}")

    print("\n" + "=" * 60)
    if extras:
        print(f"warnings ({len(extras)} unclaimed wheels, served but outside the manifest):")
        for name in extras:
            print(f"  - {name}")
    if failures:
        print(f"AUDIT FAIL — {len(failures)} problem(s):")
        for f_ in failures:
            print(f"  * {f_}")
        return 1
    print(f"AUDIT PASS — {len(rows)} row(s), {len(claimed)} wheels claimed"
          + (f", {len(extras)} unclaimed (warnings)" if extras else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main())
