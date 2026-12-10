#!/usr/bin/env bash
# Kampania pomiarowa powtórzonych przebiegów (Faza 3/4, punkt "Rzetelność pomiarów").
# Zapisuje KAŻDY przebieg osobno do results/<stan>/runs/<test>_<nr>.txt (nic nie nadpisuje),
# plus jeden przebieg rozgrzewkowy ("<test>_warmup.txt", odrzucany w stats.py).
#
#   ping:   1 warmup + 10x (c=20) przez uesimtun0 -> 8.8.8.8
#   iperf3: 1 warmup + 10x UL(10s)+DL(10s) (jeden kontener efemeryczny na przebieg)
#   S6:     5x 90s obciążenie SMF (bez warmup — minimalizacja czasu DoS na rdzeniu)
#   S9:     5x 90s obciążenie AMF (bez warmup — jak wyżej), wymaga --yes
#
# Między przebiegami S6/S9: kubectl top nodes + uptime do logu serii, czekanie na
# ustabilizowanie (verify), w razie utraty RLS -> restart-ran i powtórzenie przebiegu
# (oznaczone w nazwie pliku "_retry").
#
# Tryb: scripts/campaign.sh <before|after> --yes
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
source "${SCRIPT_DIR}/lib.sh"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

STATE="${1:-}"; shift || true
YES=0; ONLY="ping iperf s6 s9"
while [ $# -gt 0 ]; do
	case "$1" in --yes) YES=1 ;; --only) ONLY="$2"; shift ;; esac
	shift
done
want() { case " $ONLY " in *" $1 "*) return 0 ;; esac; return 1; }
case "$STATE" in before|after) ;; *) die "Użycie: $0 before|after --yes" ;; esac
[ "$YES" -eq 1 ] || die "Wymagane --yes (S6/S9 wymagają zgody człowieka — CLAUDE.md)."

OUTDIR="${REPO_ROOT}/results/${STATE}"
RUNS="${OUTDIR}/runs"
mkdir -p "$RUNS"
need_kubectl
ns_exists || die "Namespace $NS nie istnieje."

LOG="${RUNS}/campaign.log"
exec > >(tee -a "$LOG") 2>&1
log "=== KAMPANIA '$STATE' START $(date -Is) ==="

node_load() { echo "uptime: $(uptime)"; kubectl top nodes 2>/dev/null || echo "(metrics-server brak)"; }

wait_stable() {
	# Czekaj, aż pody w ns przestaną restartować i ping UE przejdzie (do 60s).
	local tries=12
	while [ "$tries" -gt 0 ]; do
		if kubectl exec -n "$NS" "$(ue_pod)" -- ping -I uesimtun0 -c 2 -W 3 8.8.8.8 >/dev/null 2>&1; then
			return 0
		fi
		tries=$((tries-1)); sleep 5
	done
	return 1
}

ensure_link_or_restart() {
	# Jeśli ping nie przechodzi po przebiegu -> restart-ran i spróbuj ponownie (do 2x).
	local i
	for i in 1 2; do
		wait_stable && return 0
		warn "Łącze UE nie wróciło — restart-ran (próba $i)."
		"${SCRIPT_DIR}/setup.sh" restart-ran >/dev/null 2>&1 || true
	done
	wait_stable
}

### 1) PING ###################################################################
UE="$(ue_pod)"
if ! want ping; then :
else
section "PING (warmup + 10x c=20)"
node_load
if [ -z "$UE" ]; then warn "Brak poda UE — pomijam serię ping."; else
	kubectl exec -n "$NS" "$UE" -- ping -I uesimtun0 -c 20 -i 0.2 -W 2 8.8.8.8 > "${RUNS}/ping_warmup.txt" 2>&1 || true
	for i in $(seq 1 10); do
		kubectl exec -n "$NS" "$UE" -- ping -I uesimtun0 -c 20 -i 0.2 -W 2 8.8.8.8 > "${RUNS}/ping_${i}.txt" 2>&1 || true
		log "ping run $i/10 zapisany"
	done
fi
fi

### 2) IPERF3 (UL+DL razem na przebieg) #######################################
if ! want iperf; then :
else
section "IPERF3 (warmup + 10x UL10s/DL10s)"
node_load
"${SCRIPT_DIR}/scenarios/extra/x4_perf.sh" --out "$OUTDIR" >/dev/null 2>&1 || warn "x4_perf (serwer iperf3) nie wstał."
SRV="$(kubectl get pod -n perf -l app=iperf3-server -o jsonpath='{.items[0].status.podIP}' 2>/dev/null)"
if [ -z "$SRV" ] || [ -z "$UE" ]; then
	warn "Brak serwera iperf3 lub poda UE — pomijam serię iperf3."
else
	UEIP="$(pod_exec "$UE" -- ip -4 -o addr show uesimtun0 | awk '{print $4}' | cut -d/ -f1)"
	run_iperf() {
		local tag="$1" name="perf-${STATE}-$(date +%s%N | tail -c 6)"
		# Czysty serwer na przebieg: zawieszony strumień DL (0 bit/s) blokuje jedyny serwer iperf3
		# (w kampanii 'before' przebiegi UL 4-10 / DL 3-10 wyszły puste z tego powodu).
		kubectl delete pod -n perf -l app=iperf3-server --wait=true >/dev/null 2>&1
		kubectl rollout status -n perf deploy/iperf3-server --timeout=120s >/dev/null 2>&1
		SRV="$(kubectl get pod -n perf -l app=iperf3-server -o jsonpath='{.items[0].status.podIP}' 2>/dev/null)"
		sleep 3  # po Ready serwer potrafi jeszcze odmówić połączenia (Connection refused w DL #4 po)
		kubectl debug -n "$NS" "$UE" -c "$name" --image=docker.io/nicolaka/netshoot:v0.14 --profile=general -- \
			sh -c "echo '##UL'; timeout 40 iperf3 -c $SRV -B $UEIP -t 10 -J; echo '##DL'; timeout 40 iperf3 -c $SRV -B $UEIP -t 10 -R -J" >/dev/null 2>&1
		local tries=40
		while [ "$tries" -gt 0 ]; do
			local st
			st="$(kubectl get pod -n "$NS" "$UE" -o jsonpath="{.status.ephemeralContainerStatuses[?(@.name==\"$name\")].state.terminated.reason}" 2>/dev/null)"
			[ -n "$st" ] && break
			tries=$((tries-1)); sleep 3
		done
		local raw; raw="$(kubectl logs -n "$NS" "$UE" -c "$name" 2>/dev/null)"
		local ul dl
		ul="$(echo "$raw" | sed -n '/^##UL/,/^##DL/p' | sed '1d;$d')"
		dl="$(echo "$raw" | sed -n '/^##DL/,$p' | sed '1d')"
		{ echo "$ul"; echo "$ul" | jq -r '"SUMMARY: \((.end.sum_received.bits_per_second/1e6*100|round)/100) Mbit/s"' 2>/dev/null; } > "${RUNS}/iperf_ul_${tag}.txt"
		{ echo "$dl"; echo "$dl" | jq -r '"SUMMARY: \((.end.sum_received.bits_per_second/1e6*100|round)/100) Mbit/s"' 2>/dev/null; } > "${RUNS}/iperf_dl_${tag}.txt"
	}
	# IPERF_TAGS="4 7" — powtórz tylko wskazane przebiegi (po przeniesieniu nieudanych plików na bok).
	[ -z "${IPERF_TAGS:-}" ] && run_iperf warmup
	for i in ${IPERF_TAGS:-$(seq 1 10)}; do run_iperf "$i"; log "iperf3 run $i/10 zapisany"; done
fi
fi

### 3) S6 — SMF, 5x90s #########################################################
section "S6 (5x 90s, SMF)"
want s6 && for i in ${S6_RUNS:-$(seq 1 5)}; do
	node_load > "${RUNS}/s6_${i}_nodeload.txt"
	"${SCRIPT_DIR}/scenarios/s6_resource_exhaustion.sh" --out "$RUNS" --yes --target smf --timeout 90 >/dev/null 2>&1
	tag="$i"
	if ! ensure_link_or_restart; then tag="${i}_retry"; fi
	mv "${RUNS}/s6_resource_exhaustion.txt" "${RUNS}/s6_${tag}.txt" 2>/dev/null || true
	mv "${RUNS}/s6_timeline.txt" "${RUNS}/s6_${tag}_timeline.txt" 2>/dev/null || true
	mv "${RUNS}/s6_ue_ping.txt" "${RUNS}/s6_${tag}_ue_ping.txt" 2>/dev/null || true
	log "S6 run $i/5 zapisany jako s6_${tag}.*"
done

### 4) S9 — AMF, 5x90s #########################################################
section "S9 (5x 90s, AMF)"
want s9 && for i in ${S9_RUNS:-$(seq 1 5)}; do
	node_load > "${RUNS}/s9_${i}_nodeload.txt"
	"${SCRIPT_DIR}/scenarios/s9_cp_dos.sh" --out "$RUNS" --yes --timeout 90 >/dev/null 2>&1
	tag="$i"
	if ! ensure_link_or_restart; then tag="${i}_retry"; fi
	mv "${RUNS}/s9_cp_dos.txt" "${RUNS}/s9_${tag}.txt" 2>/dev/null || true
	mv "${RUNS}/s9_timeline.txt" "${RUNS}/s9_${tag}_timeline.txt" 2>/dev/null || true
	mv "${RUNS}/s9_ue_ping.txt" "${RUNS}/s9_${tag}_ue_ping.txt" 2>/dev/null || true
	mv "${RUNS}/s9_new_registration.txt" "${RUNS}/s9_${tag}_new_registration.txt" 2>/dev/null || true
	log "S9 run $i/5 zapisany jako s9_${tag}.*"
done

ok "=== KAMPANIA '$STATE' KONIEC $(date -Is) ==="
