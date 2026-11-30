#!/usr/bin/env bash
# X1 — Trivy: CRITICAL/HIGH per obraz (szczegóły). Nie skanuje ponownie: czyta raporty JSON,
# które zapisał S5 w <out>/trivy/. Wynik: <out>/extra/trivy.txt
# Tryb: --out <katalog>
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
source "${SCRIPT_DIR}/../../lib.sh"
parse_out "$@"
mkdir -p "${OUT}/extra"
OUTFILE="${OUT}/extra/trivy.txt"
exec > >(tee "$OUTFILE") 2>&1

section "X1 — TRIVY: CVE HIGH/CRITICAL PER OBRAZ ($(date -Is))"
shopt -s nullglob
files=("${OUT}"/trivy/*.json)
if [ "${#files[@]}" -eq 0 ] || ! command -v jq >/dev/null 2>&1; then
	echo "Brak raportów Trivy w ${OUT}/trivy/ (S5 pominięty: brak trivy?) albo brak jq."
	echo "WERDYKT: SKIP"
	exit 0
fi

printf '%-46s %5s %5s %9s  %s\n' "OBRAZ" "CRIT" "HIGH" "FIXABLE" "OS"
for f in "${files[@]}"; do
	jq -r '
	  ([.Results[]?.Vulnerabilities[]?]) as $v
	  | [ .ArtifactName,
	      ([$v[] | select(.Severity=="CRITICAL") | .VulnerabilityID] | unique | length),
	      ([$v[] | select(.Severity=="HIGH") | .VulnerabilityID] | unique | length),
	      ([$v[] | select((.FixedVersion // "") != "") | .VulnerabilityID] | unique | length),
	      ((.Metadata.OS.Family // "?") + " " + (.Metadata.OS.Name // "") + (if .Metadata.OS.EOSL then " (EOSL)" else "" end))
	    ] | @tsv' "$f" | awk -F'\t' '{printf "%-46s %5s %5s %9s  %s\n", $1, $2, $3, $4, $5}'
done

section "Top CVE CRITICAL (max 3 na obraz, pakiet -> wersja z poprawką)"
for f in "${files[@]}"; do
	img="$(jq -r '.ArtifactName' "$f")"
	jq -r '[.Results[]?.Vulnerabilities[]? | select(.Severity=="CRITICAL")]
	       | unique_by(.VulnerabilityID) | .[:3][]
	       | "  \(.VulnerabilityID)  \(.PkgName) \(.InstalledVersion) -> \(.FixedVersion // "brak poprawki")"' "$f" \
		| sed "1i --- ${img}"
done

section "X1 — PODSUMOWANIE"
total="$(cat "${files[@]}" | jq -s '[.[] | .Results[]?.Vulnerabilities[]? | select(.Severity=="CRITICAL") | .VulnerabilityID] | unique | length')"
echo "Unikalnych CVE CRITICAL we wszystkich obrazach: ${total}"
[ "${total:-0}" -gt 0 ] && echo "WERDYKT: POSSIBLE (podatne obrazy; mitygacja: aktualizacja obrazów / skan w CI, nie mechanizmy k8s)" \
	|| echo "WERDYKT: BLOCKED"
