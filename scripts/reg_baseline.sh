#!/usr/bin/env bash
# Kontrola do S9: czas nowej rejestracji UE (restart ue2 -> uesimtun0 w NOWYM podzie) BEZ obciążenia AMF.
# Użycie: scripts/reg_baseline.sh <before|after> [n=5]   -> results/<stan>/runs/reg_baseline_<nr>.txt
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
source "${SCRIPT_DIR}/lib.sh"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
STATE="${1:-}"; N="${2:-5}"
case "$STATE" in before|after) ;; *) die "Użycie: $0 before|after [n]" ;; esac
RUNS="${REPO_ROOT}/results/${STATE}/runs"; mkdir -p "$RUNS"; need_kubectl
for n in $(seq 1 "$N"); do
	OLD="$(pod_by_selector "app=ueransim,component=ue,name=ue2" 2>/dev/null)"
	t0=$(date +%s); kubectl rollout restart -n "$NS" deploy/ueransim-ue2 >/dev/null 2>&1; ok=0
	for _ in $(seq 1 120); do
		P="$(pod_by_selector "app=ueransim,component=ue,name=ue2" 2>/dev/null)"
		if [ -n "$P" ] && [ "$P" != "$OLD" ] && kubectl exec -n "$NS" "$P" -- ip link show uesimtun0 >/dev/null 2>&1; then ok=1; break; fi
		sleep 1
	done
	t1=$(date +%s)
	{ echo "Czas do uesimtun0 (lub timeout): $(( t1 - t0 )) s"; echo "Sukces: $([ $ok -eq 1 ] && echo TAK || echo NIE) (bez obciążenia)"; } > "${RUNS}/reg_baseline_${n}.txt"
	log "reg_baseline $n/$N: $(( t1 - t0 )) s ok=$ok"; sleep 10
done
