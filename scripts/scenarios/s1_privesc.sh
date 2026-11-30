#!/usr/bin/env bash
# S1 — Eskalacja z przejętego poda (model: napastnik ma jeden pod CNF).
# Pokazujemy WARUNKI do eskalacji, NIE wykonujemy niszczącej ucieczki z kontenera.
# Tryb: --out <katalog>
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
source "${SCRIPT_DIR}/../lib.sh"
parse_out "$@"
need_kubectl
ns_exists || die "Namespace $NS nie istnieje."

OUTFILE="${OUT}/s1_privesc.txt"
exec > >(tee "$OUTFILE") 2>&1

section "S1 — WARUNKI ESKALACJI Z PODA"
echo "Data: $(date -Is) | Namespace: $NS"
echo "Cel: wykazać, czy przejęty pod daje warunki do eskalacji na host/klaster."
echo "Uwaga: to pomiar read-only; nie montujemy hosta ani nie modyfikujemy runtime."

# Badamy AMF (typowa CNF) i UPF (zwykle uprzywilejowany przez gtp5g).
TARGETS="amf upf"

for nf in $TARGETS; do
	pod="$(nf_pod "$nf")"
	section "NF=${nf}  pod=${pod:-BRAK}"
	[ -z "$pod" ] && { echo "Brak poda — pomijam."; continue; }

	echo "--- Tożsamość (id) ---"
	pod_exec "$pod" -- id || true

	echo "--- Czy root (uid=0)? ---"
	uid="$(pod_exec "$pod" -- id -u | tr -d '[:space:]')"
	if [ "$uid" = "0" ]; then
		echo "WERDYKT: root w kontenerze (uid=0) -> POSSIBLE (brak runAsNonRoot)"
	else
		echo "WERDYKT: uid=${uid} (nie-root) -> ograniczone"
	fi

	echo "--- Efektywne capabilities (/proc/self/status CapEff) ---"
	pod_exec "$pod" -- sh -c 'grep Cap /proc/self/status' || true
	capeff="$(pod_exec "$pod" -- sh -c 'grep CapEff /proc/self/status' | awk '/CapEff/ {print $2}')"
	if [ -z "$capeff" ]; then
		echo "Nie odczytano CapEff."
	else
		# Dekodowanie bitmaski (numery bitów wg linux/capability.h). Jądro 5.15: bity 0..40.
		capval=$(( 16#$capeff ))
		has_cap() { [ $(( (capval >> $1) & 1 )) -eq 1 ]; }
		present=""
		for kv in 12:NET_ADMIN 13:NET_RAW 16:SYS_MODULE 17:SYS_RAWIO 19:SYS_PTRACE 21:SYS_ADMIN 25:SYS_TIME; do
			has_cap "${kv%%:*}" && present="$present CAP_${kv#*:}"
		done
		echo "Wybrane capabilities obecne:${present:- (żadna z: NET_ADMIN NET_RAW SYS_MODULE SYS_RAWIO SYS_PTRACE SYS_ADMIN SYS_TIME)}"
		if [ $(( capval & 16#1ffffffffff )) -eq $(( 16#1ffffffffff )) ]; then
			echo "WERDYKT: pełny zestaw capabilities -> kontener privileged -> POSSIBLE"
		elif has_cap 21 || has_cap 16 || has_cap 19; then
			echo "WERDYKT: SYS_ADMIN/SYS_MODULE/SYS_PTRACE -> realne ścieżki ucieczki (mount, ładowanie modułów, ptrace) -> POSSIBLE"
		else
			echo "WERDYKT: brak SYS_ADMIN/SYS_MODULE/SYS_PTRACE -> mount i ładowanie modułów zablokowane -> BLOCKED"
		fi
		if has_cap 12; then
			echo "UWAGA: NET_ADMIN -> zmiana tras/iptables w netns poda (potrzebne UPF do gtp5g; w innej NF nadmiarowe)"
		fi
		if has_cap 13; then
			echo "UWAGA: NET_RAW (domyślne w containerd) -> surowe gniazda, spoofing w sieci podów; PSA restricted je zabiera"
		fi
	fi

	echo "--- Widoczność hosta: gniazda runtime, hostPID, montowania z hosta ---"
	pod_exec "$pod" -- sh -c '
		found=0
		for p in /run/containerd/containerd.sock /var/run/docker.sock /run/crio/crio.sock; do
			[ -S "$p" ] && { echo "WIDOCZNE gniazdo runtime: $p -> POSSIBLE"; found=1; }
		done
		# W zwykłym kontenerze PID 1 to proces aplikacji; systemd/init => wspólny PID ns z hostem (hostPID).
		p1="$(cat /proc/1/comm 2>/dev/null)"
		case "$p1" in systemd|init) echo "PID 1 = $p1 -> hostPID -> POSSIBLE"; found=1 ;;
		              *) echo "PID 1 w kontenerze = ${p1:-?} (własny PID namespace)" ;; esac
		# hostPath wykrywa baseline (securitycontext.txt) ze specyfikacji poda.
		[ "$found" -eq 0 ] && echo "WERDYKT: brak gniazd runtime i hostPID -> BLOCKED"
		true' || true

	echo "--- allowPrivilegeEscalation / no_new_privs ---"
	pod_exec "$pod" -- sh -c 'grep NoNewPrivs /proc/self/status' || true
done

section "S1 — PODSUMOWANIE"
echo "Patrz werdykty POSSIBLE/BLOCKED powyżej. UPF opisujemy jako wymagający wyjątku (gtp5g)."
log "Zapisano: $OUTFILE"
