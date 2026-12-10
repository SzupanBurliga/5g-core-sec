#!/usr/bin/env bash
# Powtarza testy binarne (S1,S2,S3,S4,S5,S7,S8,X3) 3x w danym stanie.
# Każdy przebieg -> results/<stan>/runs/<nazwa>_<nr>.txt (nic nie nadpisuje, istniejące pomija).
# Użycie: scripts/repeat_binary.sh <before|after> [liczba_powtórzeń]
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
source "${SCRIPT_DIR}/lib.sh"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
STATE="${1:-}"; N="${2:-3}"
case "$STATE" in before|after) ;; *) die "Użycie: $0 before|after [n]" ;; esac
RUNS="${REPO_ROOT}/results/${STATE}/runs"; mkdir -p "$RUNS"
need_kubectl
# nazwa:skrypt:plik_wyjściowy
TESTS="s1:s1_privesc.sh:s1_privesc.txt s2:s2_sa_token.sh:s2_sa_token.txt s3:s3_east_west.sh:s3_east_west.txt
s4:s4_secrets.sh:s4_secrets.txt s5:s5_supply_chain.sh:s5_supply_chain.txt s7:s7_nrf_poisoning.sh:s7_nrf_poisoning.txt
s8:s8_subscriber_data.sh:s8_subscriber_data.txt x3:extra/x3_webui_admin.sh:extra/webui-admin-token.txt"
log "=== POWTÓRZENIA BINARNE '$STATE' x$N START $(date -Is) ==="
for n in $(seq 1 "$N"); do
	for t in $TESTS; do
		name="${t%%:*}"; rest="${t#*:}"; script="${rest%%:*}"; outf="${rest#*:}"
		dst="${RUNS}/${name}_${n}.txt"
		[ -s "$dst" ] && { log "$name #$n już jest — pomijam"; continue; }
		tmp="$(mktemp -d)"
		"${SCRIPT_DIR}/scenarios/${script}" --out "$tmp" >/dev/null 2>&1 || true
		if [ -f "${tmp}/${outf}" ]; then cp "${tmp}/${outf}" "$dst"; else echo "BRAK WYJŚCIA ${outf}" > "$dst"; fi
		rm -rf "$tmp"
		log "$name #$n -> $(grep -oE 'POSSIBLE|BLOCKED' "$dst" | sort -u | tr '\n' ',')"
	done
done
ok "=== POWTÓRZENIA BINARNE '$STATE' KONIEC $(date -Is) ==="
