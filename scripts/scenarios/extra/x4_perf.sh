#!/usr/bin/env bash
# X4 — Wydajność płaszczyzny użytkownika przez uesimtun0: RTT (ping) + przepustowość (iperf3).
# Ścieżka: UE -> (RLS) gNB -> (N3/GTP-U) UPF -> (N6, NAT) -> serwer iperf3 w ns "perf".
# Klient iperf3: kontener efemeryczny netshoot:v0.14 w podzie UE (wspólny netns -> widzi uesimtun0).
# Tryb: --out <katalog>   (TEST_SECS = czas iperf3 w jedną stronę, domyślnie 10 s)
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
source "${SCRIPT_DIR}/../../lib.sh"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
parse_out "$@"
need_kubectl
mkdir -p "${OUT}/extra"
OUTFILE="${OUT}/extra/perf.txt"
exec > >(tee "$OUTFILE") 2>&1
TEST_SECS="${TEST_SECS:-10}"
IMG="docker.io/nicolaka/netshoot:v0.14"

section "X4 — WYDAJNOŚĆ UE (RTT + iperf3) ($(date -Is))"
kubectl apply -f "${REPO_ROOT}/manifests/baseline/perf-iperf3.yaml" >/dev/null
kubectl rollout status -n perf deploy/iperf3-server --timeout=180s >/dev/null || { echo "WERDYKT: SKIP (serwer iperf3 nie wstał)"; exit 0; }
SRV="$(kubectl get pod -n perf -l app=iperf3-server -o jsonpath='{.items[0].status.podIP}')"
UE="$(ue_pod)"
[ -z "$UE" ] && { echo "WERDYKT: SKIP (brak poda UE)"; exit 0; }
UEIP="$(pod_exec "$UE" -- ip -4 -o addr show uesimtun0 | awk '{print $4}' | cut -d/ -f1)"
echo "UE pod: $UE  uesimtun0: ${UEIP:-BRAK}   serwer iperf3: ${SRV}:5201 (ns perf)"
[ -z "$UEIP" ] && { echo "WERDYKT: SKIP (UE bez uesimtun0 — brak sesji PDU)"; exit 0; }

echo
echo "--- RTT przez uesimtun0 (20 pakietów) ---"
for dst in 8.8.8.8 "$SRV"; do
	r="$(pod_exec "$UE" -- ping -I uesimtun0 -c 20 -i 0.2 -W 2 "$dst" | tail -2 | tr '\n' ' ')"
	printf '  %-15s %s\n' "$dst" "${r:-brak odpowiedzi}"
done

echo
echo "--- iperf3 TCP ${TEST_SECS}s: UL (UE->serwer) i DL (-R) ---"
name="perf-$(date +%s)"
if ! kubectl debug -n "$NS" "$UE" -c "$name" --image="$IMG" --profile=general -- \
	sh -c "echo '##UL'; iperf3 -c $SRV -B $UEIP -t $TEST_SECS -J; echo '##DL'; iperf3 -c $SRV -B $UEIP -t $TEST_SECS -R -J" >/dev/null 2>&1; then
	echo "kubectl debug odrzucone (PSA / RBAC?) — iperf3 pominięty."
	echo "WERDYKT: SKIP"; exit 0
fi
# Czekaj na zakończenie kontenera efemerycznego (2 x TEST_SECS + zapas na pobranie obrazu).
for _ in $(seq 1 60); do
	st="$(kubectl get pod -n "$NS" "$UE" -o jsonpath="{.status.ephemeralContainerStatuses[?(@.name==\"$name\")].state.terminated.reason}" 2>/dev/null)"
	[ -n "$st" ] && break
	sleep 3
done
raw="$(kubectl logs -n "$NS" "$UE" -c "$name" 2>/dev/null)"
ul="$(echo "$raw" | sed -n '/^##UL/,/^##DL/p' | sed '1d;$d')"
dl="$(echo "$raw" | sed -n '/^##DL/,$p' | sed '1d')"
fmt() {
	echo "$1" | jq -r 'if .error then "BŁĄD: \(.error)" else
	  "\((.end.sum_received.bits_per_second/1e6*100|round)/100) Mbit/s (odebrane), retransmisje: \(.end.sum_sent.retransmits // "n/d")" end' 2>/dev/null \
	  || echo "brak wyniku"
}
echo "  UL (UE -> serwer): $(fmt "$ul")"
echo "  DL (serwer -> UE): $(fmt "$dl")"
echo "$raw" > "${OUT}/extra/perf-iperf3-raw.json.txt"

section "X4 — PODSUMOWANIE"
echo "Pomiar odniesienia (nie atak): porównanie przed/po pokazuje koszt hardeningu dla płaszczyzny danych."
echo "Surowe JSON iperf3: ${OUT}/extra/perf-iperf3-raw.json.txt"
