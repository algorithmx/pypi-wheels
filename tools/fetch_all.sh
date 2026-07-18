#!/usr/bin/env bash
# fetch_all.sh [combos.tsv] [dest]
#
# Fetch every row of the manifest (torch family + pyg extensions) into the
# staging dir. Idempotent: pip keeps already-downloaded files, so re-runs
# only fetch what is missing.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TSV="${1:-${HERE}/combos.tsv}"
DEST="${2:-staging}"

n=0
while IFS=$'\t' read -r torch cuda python scope _rest; do
    [[ -z "${torch//[[:space:]]/}" || "$torch" == \#* ]] && continue
    n=$((n + 1))
    echo "=== row ${n}: torch=${torch} cuda=${cuda} python=${python} scope=${scope}"
    "${HERE}/fetch_combo.sh" "$torch" "$cuda" "$python" "$DEST"
    "${HERE}/fetch_pyg.sh"  "$torch" "$cuda" "$python" "$DEST"
done < "$TSV"
echo "=== done: ${n} row(s) fetched into ${DEST}"
