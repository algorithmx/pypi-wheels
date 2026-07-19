#!/usr/bin/env bash
# fetch_all.sh [combos.tsv] [dest]
#
# Fetch every row of the manifest (torch family + pyg extensions) from official
# sources only into the staging dir. Idempotent: pip keeps already-downloaded
# files, so re-runs only fetch what is missing.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The manifest is project DATA and lives at <repo>/tools/combos.tsv; run from
# the repo root (or pass its path explicitly as $1).
TSV="${1:-tools/combos.tsv}"
DEST="${2:-staging}"

n=0
# Manifest columns: torch, cuda, python, os_scope[, pyg]
# pyg (optional): "full" (default), "none", or a comma list of package names.
while IFS=$'\t' read -r torch cuda python scope pyg _rest; do
    [[ -z "${torch//[[:space:]]/}" || "$torch" == \#* ]] && continue
    pyg="${pyg:-full}"
    n=$((n + 1))
    echo "=== row ${n}: torch=${torch} cuda=${cuda} python=${python} scope=${scope} pyg=${pyg}"
    "${HERE}/fetch_combo.sh" "$torch" "$cuda" "$python" "$DEST"
    if [[ "$pyg" == "none" ]]; then
        echo "    (pyg skipped for this row)"
    elif [[ "$pyg" == "full" ]]; then
        "${HERE}/fetch_pyg.sh" "$torch" "$cuda" "$python" "$DEST"
    else
        "${HERE}/fetch_pyg.sh" "$torch" "$cuda" "$python" "$DEST" "$pyg"
    fi
done < "$TSV"
echo "=== done: ${n} row(s) fetched into ${DEST}"
