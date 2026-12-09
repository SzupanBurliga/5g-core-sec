#!/usr/bin/env bash
# Sprawdza stabilność werdyktów S1,S2,S3,S4,S5,S7,S8,X3 — 3 przebiegi w każdym stanie
# (results/<stan>/runs/<name>_{1,2,3}.txt), wypisuje tabelę markdown do
# results/stability.md. Werdykt = pierwsza linia zawierająca "WERDYKT" lub "-> POSSIBLE|BLOCKED".
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
OUT="${REPO_ROOT}/results/stability.md"

NAMES="s1 s2 s3 s4 s5 s7 s8 x3"

verdict_set() {
	local f="$1"
	grep -oE 'POSSIBLE|BLOCKED' "$f" 2>/dev/null | sort -u | tr '\n' ',' | sed 's/,$//'
}

{
	echo "# Stabilność werdyktów (3 przebiegi na stan)"
	echo
	echo "Wygenerowano: $(date -Is)"
	echo
	echo "| Test | Przed (1,2,3) | Przed stabilny? | Po (1,2,3) | Po stabilny? |"
	echo "| --- | --- | --- | --- | --- |"
	for name in $NAMES; do
		local_before=""; stable_before="TAK"
		for n in 1 2 3; do
			v="$(verdict_set "${REPO_ROOT}/results/before/runs/${name}_${n}.txt")"
			local_before="${local_before}${v};"
		done
		v1="$(echo "$local_before" | cut -d';' -f1)"
		[ "$(echo "$local_before" | cut -d';' -f1)" = "$(echo "$local_before" | cut -d';' -f2)" ] \
			&& [ "$(echo "$local_before" | cut -d';' -f2)" = "$(echo "$local_before" | cut -d';' -f3)" ] \
			|| stable_before="NIE — NIESTABILNY"

		local_after=""; stable_after="TAK"
		for n in 1 2 3; do
			v="$(verdict_set "${REPO_ROOT}/results/after/runs/${name}_${n}.txt")"
			local_after="${local_after}${v};"
		done
		[ "$(echo "$local_after" | cut -d';' -f1)" = "$(echo "$local_after" | cut -d';' -f2)" ] \
			&& [ "$(echo "$local_after" | cut -d';' -f2)" = "$(echo "$local_after" | cut -d';' -f3)" ] \
			|| stable_after="NIE — NIESTABILNY"

		printf '| %s | %s | %s | %s | %s |\n' "$name" "${local_before%;}" "$stable_before" "${local_after%;}" "$stable_after"
	done
} > "$OUT"
cat "$OUT"
