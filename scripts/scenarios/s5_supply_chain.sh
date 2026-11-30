#!/usr/bin/env bash
# S5 — Łańcuch dostaw (opcjonalny). Skan obrazów używanych w namespace przez
# Trivy (HIGH,CRITICAL). Liczy CVE per obraz. Nie wdraża nic nowego.
# Tryb: --out <katalog>
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
source "${SCRIPT_DIR}/../lib.sh"
parse_out "$@"
need_kubectl
ns_exists || die "Namespace $NS nie istnieje."

OUTFILE="${OUT}/s5_supply_chain.txt"
mkdir -p "${OUT}/trivy"
exec > >(tee "$OUTFILE") 2>&1

section "S5 — SKAN OBRAZÓW (Trivy)"
echo "Data: $(date -Is) | Namespace: $NS"

if ! command -v trivy >/dev/null 2>&1; then
	warn "Brak trivy. Zainstaluj, np.:"
	echo "  sudo apt-get install -y wget apt-transport-https gnupg"
	echo "  wget -qO - https://aquasecurity.github.io/trivy-repo/deb/public.key | sudo gpg --dearmor -o /usr/share/keyrings/trivy.gpg"
	echo "  echo \"deb [signed-by=/usr/share/keyrings/trivy.gpg] https://aquasecurity.github.io/trivy-repo/deb \$(lsb_release -sc) main\" | sudo tee /etc/apt/sources.list.d/trivy.list"
	echo "  sudo apt-get update && sudo apt-get install -y trivy"
	echo "WERDYKT: SKIP (brak narzędzia)"
	exit 0
fi

# Zbierz unikalne obrazy z podów namespace.
IMAGES="$(kubectl get pods -n "$NS" -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.image}{"\n"}{end}{end}' | sort -u)"
echo "Obrazy w namespace:"
echo "$IMAGES" | sed 's/^/  /'
echo

# Liczymy UNIKALNE identyfikatory CVE (jq); wcześniejszy grep '"Severity":"HIGH"' nie
# trafiał w JSON Trivy (po dwukropku jest spacja) i zawsze dawał 0.
printf '%-50s %-8s %-10s\n' "OBRAZ" "HIGH" "CRITICAL"
TOTAL_CRIT=0
for img in $IMAGES; do
	safe="$(echo "$img" | tr '/:' '__')"
	json="${OUT}/trivy/${safe}.json"
	# 3 próby: pierwsze pobranie dużego obrazu z ghcr.io bywa przerywane (2026-11-30: ERR dla free5gc).
	ok_scan=0
	for _try in 1 2 3; do
		trivy image --quiet --scanners vuln --severity HIGH,CRITICAL --format json --output "$json" "$img" 2>/dev/null \
			&& { ok_scan=1; break; }
		sleep 5
	done
	[ "$ok_scan" -eq 1 ] || {
		printf '%-50s %-8s %-10s\n' "$img" "ERR" "ERR"; continue; }
	high="$(jq '[.Results[]?.Vulnerabilities[]? | select(.Severity=="HIGH") | .VulnerabilityID] | unique | length' "$json")"
	crit="$(jq '[.Results[]?.Vulnerabilities[]? | select(.Severity=="CRITICAL") | .VulnerabilityID] | unique | length' "$json")"
	TOTAL_CRIT=$(( TOTAL_CRIT + crit ))
	printf '%-50s %-8s %-10s\n' "$img" "$high" "$crit"
done
echo
if [ "$TOTAL_CRIT" -gt 0 ]; then
	echo "WERDYKT: obrazy rdzenia zawierają ${TOTAL_CRIT} CVE CRITICAL -> POSSIBLE"
else
	echo "WERDYKT: brak CVE CRITICAL w obrazach -> BLOCKED"
fi
echo "Uwaga: hardening k8s (01-06) NIE zmienia obrazów — wynik 'po' będzie taki sam."

section "Porównanie ze starą wersją (opcjonalnie)"
echo "Jeśli używacie wariantu 1B, przeskanuj też stary tag dla porównania, np.:"
echo "  trivy image --severity HIGH,CRITICAL free5gc/amf:v3.2.0"
echo "(bez wdrażania tego obrazu w klastrze)"

section "S5 — PODSUMOWANIE"
echo "Liczba CVE HIGH/CRITICAL per obraz powyżej. Pełne raporty: ${OUT}/trivy/"
log "Zapisano: $OUTFILE"
