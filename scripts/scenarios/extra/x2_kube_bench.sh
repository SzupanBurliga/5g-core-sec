#!/usr/bin/env bash
# X2 — kube-bench (CIS Kubernetes Benchmark), Job read-only w namespace kube-bench.
# Wynik: <out>/extra/kube-bench.txt (pełny raport) + liczniki PASS/FAIL/WARN/INFO.
# Tryb: --out <katalog>
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
source "${SCRIPT_DIR}/../../lib.sh"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
parse_out "$@"
need_kubectl
mkdir -p "${OUT}/extra"
OUTFILE="${OUT}/extra/kube-bench.txt"
SUMFILE="${OUT}/extra/kube-bench-summary.txt"
MANIFEST="${REPO_ROOT}/manifests/baseline/kube-bench-job.yaml"

{
	section "X2 — kube-bench v0.16.0 (CIS) ($(date -Is))"
	kubectl delete job -n kube-bench kube-bench --ignore-not-found --wait=true >/dev/null 2>&1
	kubectl apply -f "$MANIFEST"
	if ! kubectl wait -n kube-bench --for=condition=complete job/kube-bench --timeout=300s; then
		warn "kube-bench nie zakończył się w 300 s (pobranie obrazu?)."
		kubectl get pods -n kube-bench -o wide
		echo "WERDYKT: SKIP"
		exit 0
	fi
} > "$SUMFILE" 2>&1

kubectl logs -n kube-bench job/kube-bench > "$OUTFILE" 2>&1
{
	echo
	echo "Pełny raport: $OUTFILE"
	echo "Liczniki (sekcja '== Summary total ==' raportu kube-bench):"
	sed -n '/== Summary total ==/,$p' "$OUTFILE" | sed 's/^/  /'
	echo
	echo "FAIL wg sekcji:"
	grep -E '^\[FAIL\]' "$OUTFILE" | awk '{print $2}' | cut -d. -f1-2 | sort | uniq -c | sed 's/^/  /'
	fails="$(grep -c '^\[FAIL\]' "$OUTFILE")"
	echo
	[ "${fails:-0}" -gt 0 ] && echo "WERDYKT: ${fails} kontroli CIS FAIL -> POSSIBLE" || echo "WERDYKT: 0 FAIL -> BLOCKED"
	echo "Uwaga: kube-bench ocenia węzeł/control plane; hardening 01-06 działa na poziomie namespace'u free5gc,"
	echo "więc liczby PASS/FAIL nie powinny się zmienić (poza ewentualnymi kontrolami 5.x — polityki)."
} >> "$SUMFILE"
kubectl delete job -n kube-bench kube-bench --wait=false >/dev/null 2>&1
cat "$SUMFILE"
