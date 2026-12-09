#!/usr/bin/env bash
# S10 (opcjonalny) — Multus a NetworkPolicy. Z poda SMF (ma interfejs N4 przez Multus)
# sprawdzamy TYLKO osiągalność trasy do UPF na N4 (UDP 8805): czy istnieje trasa przez
# interfejs Multus (nie eth0/Calico) do adresu UPF z pfcp.nodeID w konfiguracji SMF.
# BEZ wysyłania własnych pakietów PFCP: tylko `ip route get` (jądro nie wysyła danych,
# jedynie wybiera trasę) + `ip -br addr` na interfejsach poda. Cel: pokazać, że ruch
# N4 idzie przez interfejs POZA siecią podów (Calico), więc NetworkPolicy (warstwa CNI
# podów) go nie dotyczy — ograniczenie, nie exploit.
# Tryb: --out <katalog>
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
source "${SCRIPT_DIR}/../lib.sh"
parse_out "$@"
need_kubectl
ns_exists || die "Namespace $NS nie istnieje."

OUTFILE="${OUT}/s10_multus_reach.txt"
exec > >(tee "$OUTFILE") 2>&1

section "S10 — MULTUS (N4) A NetworkPolicy — TYLKO SPRAWDZENIE TRASY, BEZ WŁASNYCH PAKIETÓW PFCP"
echo "Data: $(date -Is) | Namespace: $NS"

POD="$(nf_pod smf)"
[ -z "$POD" ] && die "Brak poda nf=smf w $NS."
echo "Pod źródłowy: $POD (ma interfejs N4 przez Multus)"

UPF_N4="$(kubectl get cm -n "$NS" smf-configmap -o jsonpath='{.data}' 2>/dev/null | grep -oE 'nodeID[^0-9]*[0-9.]+' | grep -oE '[0-9.]+' | head -1)"
[ -z "$UPF_N4" ] && UPF_N4="10.10.4.1"
echo "Adres N4 UPF (z konfiguracji SMF, pfcp.upNodes.*.nodeID): ${UPF_N4}"

section "1) Interfejsy sieciowe poda SMF (eth0=Calico/pod-network, resztę nadaje Multus)"
pod_exec "$POD" -- ip -br addr show 2>/dev/null | sed 's/^/  /'

section "2) Trasa do UPF N4 (${UPF_N4}:8805/udp) — tylko wybór trasy w jądrze, bez wysyłki danych"
route_out="$(pod_exec "$POD" -- ip route get "$UPF_N4" 2>&1)"
echo "$route_out" | sed 's/^/  /'
dev="$(echo "$route_out" | grep -oE 'dev [a-zA-Z0-9.]+' | head -1 | awk '{print $2}')"
echo "Interfejs wybrany przez trasę: ${dev:-n/d}"

section "3) Czy to interfejs sieci podów (Calico), czy sieć Multus N4?"
POD_CIDR_IF="$(pod_exec "$POD" -- sh -c "ip -4 -o addr show eth0 2>/dev/null | awk '{print \$4}'" 2>/dev/null)"
echo "eth0 (sieć podów Calico, tu działa NetworkPolicy): ${POD_CIDR_IF:-n/d}"
if [ "${dev:-}" = "eth0" ]; then
	echo "WERDYKT: trasa do UPF N4 idzie przez eth0 (sieć podów) -> NetworkPolicy MOGŁABY dotyczyć tego ruchu."
	VERDICT="BLOCKED (N4 w sieci podów — teoretycznie objęte NetworkPolicy)"
else
	echo "WERDYKT: trasa do UPF N4 idzie przez interfejs Multus (${dev:-?}), NIE eth0/Calico."
	echo "  NetworkPolicy k8s egzekwowana jest przez Calico tylko na sieci podów (eth0) —"
	echo "  ruch PFCP na N4 przez Multus jej NIE podlega, niezależnie od reguł 01/02/07/08."
	VERDICT="POSSIBLE — N4 (Multus) poza zakresem NetworkPolicy (ograniczenie architektoniczne, nie błąd konfiguracji)"
fi

section "S10 — PODSUMOWANIE"
echo "WERDYKT: ${VERDICT}"
echo "Uwaga: nie wysłano żadnego pakietu PFCP — wynik oparty wyłącznie na wyborze trasy w jądrze"
echo "(ip route get) i interfejsach poda. To samo dotyczy N2/N3 (zob. S3, docs/setup-notes.md)."
log "Zapisano: $OUTFILE"
