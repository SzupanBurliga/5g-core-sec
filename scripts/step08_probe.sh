#!/usr/bin/env bash
# Krok 08 — dowód wykonalności: pod o securityContext UPF (NET_ADMIN, sysctl ip_forward, root)
# przechodzi admission PSA w ns "free5gc-dataplane" (enforce=privileged), a jest odrzucany w ns
# z enforce=baseline. Niczego nie przenosi — działający rdzeń nietknięty (patrz nagłówek 08).
# Użycie: scripts/step08_probe.sh [--out <katalog>]
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
source "${SCRIPT_DIR}/lib.sh"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
parse_out "$@"; need_kubectl
OUTFILE="${OUT}/step08_psa_probe.txt"; exec > >(tee "$OUTFILE") 2>&1
section "KROK 08 — sonda PSA ($(date -Is))"
kubectl apply -f "${REPO_ROOT}/manifests/hardening/08-upf-uransim-ns.yaml" | sed 's/^/  /'
PROBE='{"apiVersion":"v1","kind":"Pod","metadata":{"name":"upf-psa-probe"},"spec":{"securityContext":{"sysctls":[{"name":"net.ipv4.ip_forward","value":"1"}]},"containers":[{"name":"p","image":"docker.io/nicolaka/netshoot:v0.14","command":["sleep","60"],"securityContext":{"capabilities":{"add":["NET_ADMIN"]}}}]}}'
for ns in free5gc-dataplane free5gc-probe-baseline; do
	if [ "$ns" = free5gc-probe-baseline ]; then
		kubectl create ns "$ns" >/dev/null 2>&1
		kubectl label ns "$ns" pod-security.kubernetes.io/enforce=baseline --overwrite >/dev/null
	fi
	echo "--- ns=$ns PSA enforce=$(kubectl get ns "$ns" -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')"
	r="$(echo "$PROBE" | kubectl create -n "$ns" --dry-run=server -f - 2>&1)"
	echo "  admission (server dry-run): $r"
	if echo "$r" | grep -qi 'forbidden\|violates'; then echo "  WERDYKT $ns: pod o profilu UPF ODRZUCONY przez PSA -> BLOCKED"; else echo "  WERDYKT $ns: pod o profilu UPF PRZYJĘTY przez admission -> POSSIBLE"; fi
done
kubectl delete ns free5gc-probe-baseline --wait=false >/dev/null 2>&1
echo "--- ns free5gc-dataplane zostaje (pusty, enforce=privileged) jako docelowe miejsce dla UPF/gNB/UE; rdzeń w 'free5gc' bez zmian."
