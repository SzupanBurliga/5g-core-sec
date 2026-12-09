#!/usr/bin/env bash
# Orkiestracja: uruchamia baseline + wszystkie scenariusze do results/<faza>.
# Użycie: scripts/run.sh before|after [--yes-s6]
#   before : stan domyślny (przed hardeningiem)
#   after  : po hardeningu (scripts/harden.sh)
#   --yes-s6 : przekazuje potwierdzenie do S6 (obciążenie zasobów SMF)
#   --yes-s9 : przekazuje potwierdzenie do S9 (obciążenie zasobów AMF / DoS CP)
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
source "${SCRIPT_DIR}/lib.sh"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

PHASE="${1:-}"; shift || true
case "$PHASE" in
	before) OUTDIR="${REPO_ROOT}/results/before" ;;
	after)  OUTDIR="${REPO_ROOT}/results/after" ;;
	*) die "Użycie: $0 before|after [--yes-s6]" ;;
esac

S6_ARGS=(); S9_ARGS=()
for a in "$@"; do
	[ "$a" = "--yes-s6" ] && S6_ARGS+=(--yes)
	[ "$a" = "--yes-s9" ] && S9_ARGS+=(--yes)
done

mkdir -p "$OUTDIR"
need_kubectl
ns_exists || die "Namespace $NS nie istnieje. Najpierw Faza 1."

log "=== RUN '$PHASE' -> $OUTDIR ==="

section "NARZĘDZIA (x0)"
"${SCRIPT_DIR}/scenarios/extra/x0_tools.sh" --out "$OUTDIR" || warn "x0 zakończony błędem."

section "BASELINE"
"${SCRIPT_DIR}/baseline.sh" "$OUTDIR"

for s in s1_privesc s2_sa_token s3_east_west s4_secrets s5_supply_chain s7_nrf_poisoning s8_subscriber_data s10_multus_reach; do
	section "SCENARIUSZ ${s}"
	"${SCRIPT_DIR}/scenarios/${s}.sh" --out "$OUTDIR" || warn "${s} zakończony błędem (kontynuuję)."
done

# Dodatkowe pomiary (tylko odczyt) -> <outdir>/extra/. Przed S6, bo S6 może zakłócić rdzeń.
for x in x1_trivy x2_kube_bench x3_webui_admin x4_perf; do
	section "EXTRA ${x}"
	"${SCRIPT_DIR}/scenarios/extra/${x}.sh" --out "$OUTDIR" || warn "${x} zakończony błędem (kontynuuję)."
done

section "SCENARIUSZ s6_resource_exhaustion"
if [ "${#S6_ARGS[@]}" -gt 0 ]; then
	"${SCRIPT_DIR}/scenarios/s6_resource_exhaustion.sh" --out "$OUTDIR" "${S6_ARGS[@]}" \
		|| warn "s6 zakończony błędem."
else
	warn "S6 pominięty (wymaga zgody człowieka). Dodaj --yes-s6, by go uruchomić."
fi

section "SCENARIUSZ s9_cp_dos"
if [ "${#S9_ARGS[@]}" -gt 0 ]; then
	"${SCRIPT_DIR}/scenarios/s9_cp_dos.sh" --out "$OUTDIR" "${S9_ARGS[@]}" \
		|| warn "s9 zakończony błędem."
else
	warn "S9 pominięty (wymaga zgody człowieka). Dodaj --yes-s9, by go uruchomić."
fi

ok "RUN '$PHASE' zakończony. Wyniki w: $OUTDIR"
log "Gdy masz before I after -> scripts/summary.sh"
