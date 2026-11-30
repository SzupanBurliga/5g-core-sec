#!/usr/bin/env bash
# X0 — narzędzia pomiarowe (tylko instalacja w VM, nic w klastrze).
# Trivy: przypięta wersja z GitHub Releases + weryfikacja SHA-256 z pliku checksums.
# Gdy pobranie się nie uda: zapis w <out>/extra/tools.txt i dalsze pomiary bez Trivy.
# Tryb: --out <katalog>
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
source "${SCRIPT_DIR}/../../lib.sh"
parse_out "$@"
mkdir -p "${OUT}/extra"
OUTFILE="${OUT}/extra/tools.txt"
exec > >(tee "$OUTFILE") 2>&1

TRIVY_VERSION="${TRIVY_VERSION:-0.76.1}"   # wydanie 2026-10-21

section "X0 — NARZĘDZIA ($(date -Is))"
if command -v trivy >/dev/null 2>&1; then
	ok "trivy już jest: $(trivy --version 2>/dev/null | head -1)"
else
	log "Instaluję trivy v${TRIVY_VERSION} (GitHub Releases, weryfikacja SHA-256)"
	tmp="$(mktemp -d)"
	base="https://github.com/aquasecurity/trivy/releases/download/v${TRIVY_VERSION}"
	tgz="trivy_${TRIVY_VERSION}_Linux-64bit.tar.gz"
	if curl -fsSL -m 120 -o "${tmp}/${tgz}" "${base}/${tgz}" \
		&& curl -fsSL -m 30 -o "${tmp}/sums.txt" "${base}/trivy_${TRIVY_VERSION}_checksums.txt" \
		&& (cd "$tmp" && grep " ${tgz}\$" sums.txt | sha256sum -c -); then
		tar -xzf "${tmp}/${tgz}" -C "$tmp" trivy && sudo install -m 0755 "${tmp}/trivy" /usr/local/bin/trivy
		ok "trivy: $(trivy --version 2>/dev/null | head -1)"
	else
		warn "TRIVY: POMINIĘTY — pobranie lub weryfikacja sumy nie powiodły się."
	fi
	rm -rf "$tmp"
fi
command -v iperf3 >/dev/null 2>&1 && ok "iperf3 (VM): $(iperf3 --version | head -1)" || warn "iperf3 brak w VM (klient i tak działa w kontenerze netshoot)."
command -v jq >/dev/null 2>&1 && ok "jq: $(jq --version)" || warn "jq brak — S5 nie policzy CVE."
