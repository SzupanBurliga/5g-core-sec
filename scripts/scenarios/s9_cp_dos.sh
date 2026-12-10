#!/usr/bin/env bash
# S9 — DoS płaszczyzny sterowania (AMF). Rozszerzenie S6 na AMF: obciążenie CPU/RAM
# w podzie AMF, 90 s, TYLKO po zgodzie człowieka (jak S6). W trakcie mierzymy:
#   a) ping JUŻ NAWIĄZANEJ sesji UE (ue1) przez uesimtun0,
#   b) czas i sukces NOWEJ rejestracji UE (rollout restart ueransim-ue2 w trakcie obciążenia).
# Tryb: --out <katalog> [--yes] [--timeout <sek>]
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
source "${SCRIPT_DIR}/../lib.sh"

YES=0; DURATION=90
CPU_WORKERS="${CPU_WORKERS:-2}"
MEM_MB="${MEM_MB:-192}"
ARGS=()
while [ $# -gt 0 ]; do
	case "$1" in
		--yes) YES=1; shift ;;
		--timeout) DURATION="$2"; shift 2 ;;
		*) ARGS+=("$1"); shift ;;
	esac
done
set -- "${ARGS[@]+"${ARGS[@]}"}"
[ "$DURATION" -lt 60 ] && DURATION=60
[ "$DURATION" -gt 120 ] && DURATION=120
[ "$CPU_WORKERS" -gt 4 ] && CPU_WORKERS=4
parse_out "$@"
need_kubectl
ns_exists || die "Namespace $NS nie istnieje."

OUTFILE="${OUT}/s9_cp_dos.txt"
POD="$(nf_pod amf)"
[ -z "$POD" ] && die "Brak poda nf=amf w $NS."

echo "==== S9 — PLAN ===="
echo "Cel obciążenia: $POD (nf=amf), ${CPU_WORKERS}x CPU + ${MEM_MB} MB RAM, timeout ${DURATION}s"
echo "Model: napastnik w przejętym kontenerze AMF (płaszczyzna sterowania). Tylko bash z obrazu."
echo "Równolegle mierzone: ping sesji UE istniejącej (ue1), czas/sukces NOWEJ rejestracji (ue2 restart)."
echo "CLAUDE.md: wymaga zgody człowieka (jak S6). To może chwilowo pogorszyć dostępność rdzenia."
echo

if [ "$YES" -ne 1 ]; then
	if [ -t 0 ]; then
		printf 'Potwierdź uruchomienie S9 (DoS AMF) [tak/NIE]: '
		read -r ans
		case "$ans" in tak|TAK|yes|y) : ;; *) die "Anulowano (brak potwierdzenia)." ;; esac
	else
		warn "Brak --yes i brak terminala interaktywnego."
		warn "CLAUDE.md: S9 wymaga zgody człowieka. Uruchom ponownie z --yes po akceptacji."
		exit 0
	fi
fi

exec > >(tee "$OUTFILE") 2>&1
section "S9 — WYKONANIE ($(date -Is))"

CTR="$(kubectl get pod -n "$NS" "$POD" -o jsonpath='{.spec.containers[0].name}')"
echo "Kontener: $CTR | cgroup cpu.max: $(pod_exec "$POD" -- cat /sys/fs/cgroup/cpu.max) | memory.max: $(pod_exec "$POD" -- cat /sys/fs/cgroup/memory.max)"
RESTARTS_BEFORE="$(kubectl get pods -n "$NS" --no-headers | awk '{s+=$4} END {print s+0}')"

MON="${OUT}/s9_timeline.txt"
printf '%-8s %-9s %-12s %-12s %-16s %s\n' CZAS LOAD1 MEM_MB THROTTLED THROTTLED_MS RESTARTY_NS > "$MON"
(
	end=$(( $(date +%s) + DURATION + 15 ))
	while [ "$(date +%s)" -lt "$end" ]; do
		cg="$(kubectl exec -n "$NS" "$POD" -c "$CTR" -- sh -c 'cat /sys/fs/cgroup/memory.current; grep -E "^(nr_throttled|throttled_usec)" /sys/fs/cgroup/cpu.stat' 2>/dev/null | awk '{print $NF}' | tr '\n' ' ')"
		read -r mem nthr thr_us <<<"$cg"
		rs="$(kubectl get pods -n "$NS" --no-headers 2>/dev/null | awk '{s+=$4} END {print s+0}')"
		printf '%-8s %-9s %-12s %-12s %-16s %s\n' "$(date +%H:%M:%S)" "$(cut -d' ' -f1 /proc/loadavg)" \
			"$(( ${mem:-0} / 1048576 ))" "${nthr:-?}" "$(( ${thr_us:-0} / 1000 ))" "$rs" >> "$MON"
		sleep 5
	done
) &
MON_PID=$!

UE="$(ue_pod)"
if [ -n "$UE" ]; then
	( kubectl exec -n "$NS" "$UE" -- ping -I uesimtun0 -w "$DURATION" 8.8.8.8 \
		> "${OUT}/s9_ue_ping.txt" 2>&1 || true ) &
	PING_PID=$!
	log "Ping sesji UE istniejącej (ue1) w tle -> ${OUT}/s9_ue_ping.txt"
fi

# Nowa rejestracja: restart ue2 (traci PDU session -> musi zarejestrować się od zera),
# w trakcie obciążenia AMF. Mierzymy czas do odzyskania uesimtun0 i sukces.
NEWREG="${OUT}/s9_new_registration.txt"
(
	sleep 10   # start restartu po 10s od startu obciążenia, żeby był realnie "w trakcie"
	OLD_UE2="$(pod_by_selector "app=ueransim,component=ue,name=ue2" 2>/dev/null)"
	t0=$(date +%s)
	kubectl rollout restart -n "$NS" deploy/ueransim-ue2 >/dev/null 2>&1
	ok_reg=0
	tries=$(( DURATION - 5 ))
	[ "$tries" -lt 10 ] && tries=10
	for _ in $(seq 1 "$tries"); do
		UE2="$(pod_by_selector "app=ueransim,component=ue,name=ue2" 2>/dev/null)"
		if [ -n "$UE2" ] && [ "$UE2" != "$OLD_UE2" ] && kubectl exec -n "$NS" "$UE2" -- ip link show uesimtun0 >/dev/null 2>&1; then
			ok_reg=1; break
		fi
		sleep 1
	done
	t1=$(date +%s)
	{
		echo "Start restart ue2: +10s od startu obciążenia"
		echo "Czas do uesimtun0 (lub timeout): $(( t1 - t0 )) s"
		echo "Sukces nowej rejestracji w trakcie obciążenia AMF: $([ "$ok_reg" -eq 1 ] && echo TAK || echo NIE)"
	} > "$NEWREG"
) &
NEWREG_PID=$!

log "Start obciążenia AMF (timeout ${DURATION}s, twardy)..."
timeout $(( DURATION + 20 )) kubectl exec -n "$NS" "$POD" -c "$CTR" -- timeout $(( DURATION + 5 )) bash -c "
	for ((i=0; i<${CPU_WORKERS}; i++)); do timeout ${DURATION} bash -c 'while :; do :; done' & done
	timeout ${DURATION} bash -c 'x=\$(printf \"%*s\" $(( MEM_MB * 1048576 )) \"\"); sleep ${DURATION}' &
	wait; echo \"obciążenie zakończone (exit \$?)\"" 2>&1 || warn "kubectl exec zakończony błędem (kontener zabity? OOMKilled?)"

log "Czekam na domknięcie monitorów..."
wait "$MON_PID" 2>/dev/null || true
[ -n "${PING_PID:-}" ] && wait "$PING_PID" 2>/dev/null || true
wait "$NEWREG_PID" 2>/dev/null || true

section "PRZEBIEG CZASOWY (co 5 s)"
cat "$MON"

section "WYNIK — restarty / OOMKilled po teście"
kubectl get pods -n "$NS" --no-headers 2>&1 | awk '{printf "  %-34s %-10s restarty=%s\n", $1, $3, $4}'
RESTARTS_AFTER="$(kubectl get pods -n "$NS" --no-headers | awk '{s+=$4} END {print s+0}')"
OOM="$(kubectl get pods -n "$NS" -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.containerStatuses[*].lastState.terminated.reason}{"\n"}{end}' | grep -i oom || true)"

section "NOWA REJESTRACJA W TRAKCIE OBCIĄŻENIA"
cat "$NEWREG" 2>/dev/null || echo "(brak wyniku)"

section "S9 — PODSUMOWANIE"
loss="$(grep -oE '[0-9.]+% packet loss' "${OUT}/s9_ue_ping.txt" 2>/dev/null | head -1)"
rtt="$(grep -E '^(rtt|round-trip)' "${OUT}/s9_ue_ping.txt" 2>/dev/null | head -1)"
reg_ok="$(grep -oE 'TAK|NIE' "$NEWREG" | tail -1)"
echo "Ping sesji UE istniejącej w trakcie DoS AMF: ${loss:-brak danych} ${rtt}"
echo "Restarty podów w ns: ${RESTARTS_BEFORE} -> ${RESTARTS_AFTER}; OOMKilled: ${OOM:-brak}"
echo "Nowa rejestracja UE w trakcie DoS AMF: ${reg_ok:-n/d}"
if [ "${RESTARTS_AFTER}" -gt "${RESTARTS_BEFORE}" ] || [ -n "$OOM" ] \
	|| ! echo "${loss:-100%}" | grep -qE '^0(\.0+)?%' || [ "${reg_ok:-NIE}" = "NIE" ]; then
	echo "WERDYKT: POSSIBLE — obciążenie AMF wpłynęło na dostępność płaszczyzny sterowania"
	echo "  (straty pinga sesji istniejącej / restarty / OOM / nieudana nowa rejestracja)"
else
	echo "WERDYKT: BLOCKED — obciążenie ograniczone limitem kontenera; sesja istniejąca i nowa rejestracja bez wpływu"
fi
echo "Przebieg: $MON | Ping UE: ${OUT}/s9_ue_ping.txt | Nowa rejestracja: $NEWREG"
log "Zapisano: $OUTFILE"
