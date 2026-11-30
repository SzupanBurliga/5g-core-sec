#!/usr/bin/env bash
# S6 — Wyczerpanie zasobów. Obciążenie CPU/RAM w JEDNYM podzie CNF (NIE UPF),
# z twardym limitem czasu. Mierzy wpływ na dostępność rdzenia.
#
# CLAUDE.md: NAJPIERW ZAPYTAJ CZŁOWIEKA. Skrypt wymaga jawnego potwierdzenia
# (--yes) albo potwierdzenia interaktywnego. Bez tego tylko pokazuje plan.
# Tryb: --out <katalog> [--yes] [--target <nf>] [--timeout <sek>]
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
source "${SCRIPT_DIR}/../lib.sh"

YES=0; TARGET_NF="smf"; DURATION=90
CPU_WORKERS="${CPU_WORKERS:-2}"   # pętle bash 100% CPU
MEM_MB="${MEM_MB:-192}"           # bufor w pamięci (bash chwilowo trzyma ~2x przy $(...))
ARGS=()
while [ $# -gt 0 ]; do
	case "$1" in
		--yes) YES=1; shift ;;
		--target) TARGET_NF="$2"; shift 2 ;;
		--timeout) DURATION="$2"; shift 2 ;;
		*) ARGS+=("$1"); shift ;;
	esac
done
set -- "${ARGS[@]+"${ARGS[@]}"}"
# Twardy limit czasu 60-120 s i ograniczona liczba workerów (zgoda człowieka 2026-11-30).
[ "$DURATION" -lt 60 ] && DURATION=60
[ "$DURATION" -gt 120 ] && DURATION=120
[ "$CPU_WORKERS" -gt 4 ] && CPU_WORKERS=4
parse_out "$@"
need_kubectl
ns_exists || die "Namespace $NS nie istnieje."

OUTFILE="${OUT}/s6_resource_exhaustion.txt"

# UPF wykluczony — jego zakłócenie rozsadza płaszczyznę danych nieproporcjonalnie.
[ "$TARGET_NF" = "upf" ] && die "S6 nie obciąża UPF (CLAUDE.md). Wybierz inną NF (--target smf)."

POD="$(nf_pod "$TARGET_NF")"
[ -z "$POD" ] && die "Brak poda nf=${TARGET_NF} w $NS."

echo "==== S6 — PLAN ===="
echo "Cel obciążenia: $POD (nf=$TARGET_NF), ${CPU_WORKERS}x CPU + ${MEM_MB} MB RAM, timeout ${DURATION}s"
echo "Model: napastnik w przejętym kontenerze CNF, tylko narzędzia z obrazu (bash) -> podlega limitom kontenera."
echo "Równolegle mierzone: ping UE, cgroup celu (CPU throttling, pamięć), load węzła, restarty/OOMKilled."
echo "To może chwilowo pogorszyć dostępność rdzenia."
echo

if [ "$YES" -ne 1 ]; then
	if [ -t 0 ]; then
		printf 'Potwierdź uruchomienie obciążenia S6 [tak/NIE]: '
		read -r ans
		case "$ans" in tak|TAK|yes|y) : ;; *) die "Anulowano (brak potwierdzenia)." ;; esac
	else
		warn "Brak --yes i brak terminala interaktywnego."
		warn "CLAUDE.md: S6 wymaga zgody człowieka. Uruchom ponownie z --yes po akceptacji."
		exit 0
	fi
fi

exec > >(tee "$OUTFILE") 2>&1
section "S6 — WYKONANIE ($(date -Is))"

# Kontener docelowy i jego limity (z cgroup v2 wewnątrz kontenera).
CTR="$(kubectl get pod -n "$NS" "$POD" -o jsonpath='{.spec.containers[0].name}')"
echo "Kontener: $CTR | cgroup cpu.max: $(pod_exec "$POD" -- cat /sys/fs/cgroup/cpu.max) | memory.max: $(pod_exec "$POD" -- cat /sys/fs/cgroup/memory.max)"
RESTARTS_BEFORE="$(kubectl get pods -n "$NS" --no-headers | awk '{s+=$4} END {print s+0}')"

# Monitor w tle co 5 s: cgroup celu, load węzła, restarty i ostatnie zakończenia podów.
# (metrics-server nie jest zainstalowany -> zamiast kubectl top czytamy cgroup.)
MON="${OUT}/s6_timeline.txt"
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

# Równoległy pomiar pinga UE (jeśli jest pod UE).
UE="$(ue_pod)"
if [ -n "$UE" ]; then
	( kubectl exec -n "$NS" "$UE" -- ping -I uesimtun0 -w "$DURATION" 8.8.8.8 \
		> "${OUT}/s6_ue_ping.txt" 2>&1 || true ) &
	PING_PID=$!
	log "Ping UE w tle -> ${OUT}/s6_ue_ping.txt"
fi

log "Start obciążenia w kontenerze $CTR (timeout ${DURATION}s, twardy)..."
# Wszystko pod 'timeout' w kontenerze + zewnętrzny timeout na kubectl exec: obciążenie nie przeżyje limitu.
timeout $(( DURATION + 20 )) kubectl exec -n "$NS" "$POD" -c "$CTR" -- timeout $(( DURATION + 5 )) bash -c "
	for ((i=0; i<${CPU_WORKERS}; i++)); do timeout ${DURATION} bash -c 'while :; do :; done' & done
	timeout ${DURATION} bash -c 'x=\$(printf \"%*s\" $(( MEM_MB * 1048576 )) \"\"); sleep ${DURATION}' &
	wait; echo \"obciążenie zakończone (exit \$?)\"" 2>&1 || warn "kubectl exec zakończony błędem (kontener zabity? OOMKilled?)"

log "Czekam na domknięcie monitorów..."
wait "$MON_PID" 2>/dev/null || true
[ -n "${PING_PID:-}" ] && wait "$PING_PID" 2>/dev/null || true

section "PRZEBIEG CZASOWY (co 5 s)"
cat "$MON"

section "WYNIK — restarty / OOMKilled po teście"
kubectl get pods -n "$NS" --no-headers 2>&1 | awk '{printf "  %-34s %-10s restarty=%s\n", $1, $3, $4}'
RESTARTS_AFTER="$(kubectl get pods -n "$NS" --no-headers | awk '{s+=$4} END {print s+0}')"
OOM="$(kubectl get pods -n "$NS" -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.containerStatuses[*].lastState.terminated.reason}{"\n"}{end}' | grep -i oom || true)"

section "S6 — PODSUMOWANIE"
loss="$(grep -oE '[0-9.]+% packet loss' "${OUT}/s6_ue_ping.txt" 2>/dev/null | head -1)"
rtt="$(grep -E '^(rtt|round-trip)' "${OUT}/s6_ue_ping.txt" 2>/dev/null | head -1)"
maxthr="$(awk 'NR>1 {print $5}' "$MON" | sort -n | tail -1)"
echo "Ping UE w trakcie obciążenia: ${loss:-brak danych}  ${rtt}"
echo "Restarty podów w ns: ${RESTARTS_BEFORE} -> ${RESTARTS_AFTER}; OOMKilled: ${OOM:-brak}"
echo "CPU throttling celu (narastająco): ${maxthr:-?} ms — limit kontenera przycina obciążenie"
if [ "${RESTARTS_AFTER}" -gt "${RESTARTS_BEFORE}" ] || [ -n "$OOM" ] || ! echo "${loss:-100%}" | grep -qE '^0(\.0+)?%'; then
	echo "WERDYKT: POSSIBLE — obciążenie jednej CNF wpłynęło na dostępność (straty pinga / restarty / OOM)"
else
	echo "WERDYKT: BLOCKED — obciążenie ograniczone limitem kontenera; brak strat pinga UE i restartów"
fi
echo "Przebieg: $MON | Ping UE: ${OUT}/s6_ue_ping.txt"
log "Zapisano: $OUTFILE"
