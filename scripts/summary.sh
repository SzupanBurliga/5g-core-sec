#!/usr/bin/env bash
# Faza 5 — buduje tabelę przed/po do results/summary.md na podstawie werdyktów
# z plików w results/before i results/after.
# Werdykt = tylko linie "WERDYKT ..." albo "... -> POSSIBLE|BLOCKED" (legendy się nie liczą).
# Użycie: scripts/summary.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
source "${SCRIPT_DIR}/lib.sh"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
BEFORE="${REPO_ROOT}/results/before"
AFTER="${REPO_ROOT}/results/after"
OUT="${REPO_ROOT}/results/summary.md"

vlines() { grep -E 'WERDYKT|-> (POSSIBLE|BLOCKED)' "$1" 2>/dev/null; }

# "P=<n> B=<n>" z linii werdyktów.
verdicts() {
	local f="$1" p b
	[ -f "$f" ] || { echo "brak"; return; }
	p="$(vlines "$f" | grep -c 'POSSIBLE')" || true
	b="$(vlines "$f" | grep -c 'BLOCKED')" || true
	echo "P=${p} B=${b}"
}

state() {
	local f="$1"
	[ -f "$f" ] || { echo "n/d"; return; }
	if vlines "$f" | grep -q 'POSSIBLE'; then echo "**PODATNE**"; else echo "OK"; fi
}

row() {
	local label="$1" file="$2" mech="$3" impact="${4:-}"
	local bf="${BEFORE}/${file}" af="${AFTER}/${file}"
	printf '| %s | %s (%s) | %s (%s) | %s | %s | `%s` |\n' \
		"$label" "$(state "$bf")" "$(verdicts "$bf")" \
		"$(state "$af")" "$(verdicts "$af")" "$mech" "$impact" "results/*/${file}"
}

# Pojedyncza metryka: ekstrakcja z pliku przez sed/awk -> komórka.
m_s3()    { grep -oE 'OK=[0-9]+ +REF=[0-9]+ +BLK=[0-9]+' "$1/s3_east_west.txt" 2>/dev/null | head -1 | tr -s ' '; }
m_mongo() { grep -E '^WERDYKT MongoDB' "$1/s3_east_west.txt" 2>/dev/null | sed -e 's/^WERDYKT MongoDB: //' -e 's/ — dostęp do bazy abonentów z NF, które jej nie używają:/: z/' -e 's/ — baza osiągalna tylko z /: tylko /'; }
m_uid()   { grep -cE 'root w kontenerze \(uid=0\) -> POSSIBLE' "$1/s1_privesc.txt" 2>/dev/null || true; }
m_rtt()   { grep -E '^ +8\.8\.8\.8' "$1/extra/perf.txt" 2>/dev/null | grep -oE '[0-9]+% packet loss|= [0-9.]+/[0-9.]+' | sed 's/= [0-9.]*\//avg /' | tr '\n' ' '; }
m_ul()    { grep -oE 'UL \(UE -> serwer\): [0-9.]+ Mbit/s' "$1/extra/perf.txt" 2>/dev/null | grep -oE '[0-9.]+ Mbit/s'; }
m_dl()    { grep -oE 'DL \(serwer -> UE\): [0-9.]+ Mbit/s' "$1/extra/perf.txt" 2>/dev/null | grep -oE '[0-9.]+ Mbit/s'; }
m_s6()    { grep -E '^Ping UE w trakcie' "$1/s6_resource_exhaustion.txt" 2>/dev/null | grep -oE '[0-9.]+% packet loss|/[0-9.]+/[0-9.]+/' | awk -F/ 'NF>1{print "max RTT "$3" ms"; next}{print}' | tr '\n' ' '; }
m_s6r()   { grep -oE 'Restarty podów w ns: [0-9]+ -> [0-9]+; OOMKilled: [a-z]+' "$1/s6_resource_exhaustion.txt" 2>/dev/null | sed 's/Restarty podów w ns: //'; }
m_kb()    { awk '/checks (PASS|FAIL)/{printf "%s %s ", $1, $3}' "$1/extra/kube-bench-summary.txt" 2>/dev/null; }
m_cve()   {
	local d="$1/trivy" sum uniq
	sum="$(grep -oE '[0-9]+ CVE CRITICAL' "$1/s5_supply_chain.txt" 2>/dev/null | head -1 | grep -oE '^[0-9]+')"
	if command -v jq >/dev/null 2>&1 && ls "$d"/*.json >/dev/null 2>&1; then
		uniq="$(jq -r '.Results[]?.Vulnerabilities[]? | select(.Severity=="CRITICAL") | .VulnerabilityID' "$d"/*.json 2>/dev/null | sort -u | wc -l)"
		echo "${sum:-?} (suma po obrazach) / ${uniq} unikalnych"
	else
		echo "${sum:-?} (suma po obrazach)"
	fi
}
m_tok()   { grep -cE '^/var/run/secrets|Token SA OBECNY' "$1/s2_sa_token.txt" 2>/dev/null || true; }
m_s7()    { grep -E '^Rejestracja fałszywego profilu' "$1/s7_nrf_poisoning.txt" 2>/dev/null; }
m_s8()    { grep -oE 'AUTH_COUNT=[0-9]+' "$1/s8_subscriber_data.txt" 2>/dev/null | head -1; }
m_s9()    { grep -E '^Ping sesji UE istniejącej' "$1/s9_cp_dos.txt" 2>/dev/null | grep -oE '[0-9.]+% packet loss'; }
m_s9reg() { grep -E '^Nowa rejestracja UE' "$1/s9_cp_dos.txt" 2>/dev/null | grep -oE 'TAK|NIE|n/d'; }

mrow() {
	local label="$1" fn="$2"
	printf '| %s | %s | %s |\n' "$label" "$("$fn" "$BEFORE")" "$("$fn" "$AFTER")"
}

log "Buduję $OUT"
{
	echo "# Podsumowanie przed/po — bezpieczeństwo CNF free5GC"
	echo
	echo "Wygenerowano: $(date -Is) przez \`scripts/summary.sh\`."
	echo "'**PODATNE**' = co najmniej jedna linia werdyktu POSSIBLE; 'OK' = same BLOCKED."
	echo "W nawiasie liczba linii werdyktów P=POSSIBLE / B=BLOCKED w pliku dowodowym."
	echo
	echo "| Scenariusz | Przed | Po | Mechanizm | Wpływ na 5GC | Plik z dowodem |"
	echo "| --- | --- | --- | --- | --- | --- |"
	row "S1 — eskalacja z poda"         "s1_privesc.txt"                 "securityContext non-root/drop ALL/seccomp (04)" "Przejęty kontener root -> potencjalna ucieczka do hosta/innych CNF na węźle"
	row "S2 — token SA do API"          "s2_sa_token.txt"                "SA per NF + automountServiceAccountToken:false (03)" "Token SA -> odczyt/zmiana obiektów k8s (pody, secrety) całego rdzenia"
	row "S3 — ruch między CNF"          "s3_east_west.txt"               "NetworkPolicy default-deny + allow (01,02)" "Przejęta CNF atakuje bezpośrednio inne NF i MongoDB (ruch wschód-zachód)"
	row "S4 — odczyt secrets"           "s4_secrets.txt"                 "enableServiceLinks:false, RBAC secrets (06); Mongo bez auth" "Wyciek URI/hasła MongoDB -> dostęp do całej bazy abonentów"
	row "S5 — łańcuch dostaw"           "s5_supply_chain.txt"            "poza k8s: aktualizacja obrazów / skan w CI" "CVE w obrazach NF -> potencjalny RCE w płaszczyźnie sterowania/danych"
	row "S6 — wyczerpanie zasobów"      "s6_resource_exhaustion.txt"     "limity kontenera + LimitRange/ResourceQuota (05)" "Przeciążenie SMF -> utrata nowych sesji PDU dla całej sieci"
	row "S7 — zatrucie NRF"             "s7_nrf_poisoning.txt"           "brak w 01-06; poza k8s: OAuth2 NRF (free5GC Config)" "Fałszywy profil NF w discovery -> MITM/DoS logiczny (AMF kieruje ruch SBI do atakującego)"
	row "S8 — dane abonentów (Mongo)"   "s8_subscriber_data.txt"         "uwierzytelnianie MongoDB + Secret jako plik (07)" "Odczyt K/OPc wszystkich abonentów -> klonowanie tożsamości w sieci"
	row "S9 — DoS płaszczyzny sterowania (AMF)" "s9_cp_dos.txt"           "limity kontenera + LimitRange/ResourceQuota (05)" "Przeciążenie AMF -> blokada rejestracji/mobilności WSZYSTKICH UE w sieci"
	row "S10 — Multus N4 a NetworkPolicy" "s10_multus_reach.txt"         "ograniczenie architektoniczne (Multus poza Calico)" "Ruch PFCP (N4) niewidoczny dla NetworkPolicy -> hardening namespace'u nie chroni N2/N3/N4"
	row "X1 — Trivy CRIT/HIGH"          "extra/trivy.txt"                "poza k8s (obrazy)" "Patrz S5"
	row "X2 — kube-bench CIS"           "extra/kube-bench-summary.txt"   "poza zakresem 01-06 (węzeł/control plane)" "Słaba konfiguracja control plane -> ryzyko eskalacji poza namespace free5gc"
	row "X3 — WebUI 'Token: admin'"     "extra/webui-admin-token.txt"    "NetworkPolicy: WebUI tylko z NodePort (02)" "Pełny dostęp administracyjny do danych abonentów bez logowania"
	echo
	echo "## Metryki przed/po"
	echo
	echo "| Metryka | Przed | Po |"
	echo "| --- | --- | --- |"
	mrow "S1: NF z uid=0 (pody AMF+UPF)"          m_uid
	mrow "S2: token SA zamontowany w podzie"     m_tok
	mrow "S3: komórki macierzy E-W"               m_s3
	mrow "S3: MongoDB z NF, które jej nie używają" m_mongo
	mrow "S5: unikalne CVE CRITICAL"              m_cve
	mrow "S6: ping UE w trakcie obciążenia SMF"  m_s6
	mrow "S6: restarty w ns / OOMKilled"          m_s6r
	mrow "X2: kube-bench PASS/FAIL"               m_kb
	mrow "X4: ping UE->8.8.8.8 (20 pakietów)"     m_rtt
	mrow "X4: iperf3 UL (UE->serwer)"             m_ul
	mrow "X4: iperf3 DL (serwer->UE)"             m_dl
	mrow "S8: liczba abonentów widoczna z AMF"    m_s8
	mrow "S9: ping sesji UE w trakcie DoS AMF"    m_s9
	mrow "S9: nowa rejestracja UE w trakcie DoS"  m_s9reg
	echo
	echo "**Definicja CVE:** 'suma po obrazach' = CVE CRITICAL liczone osobno w każdym z 3 obrazów"
	echo "(ta sama CVE w dwóch obrazach liczy się 2x); 'unikalne' = liczba różnych identyfikatorów CVE."
	echo
	echo "## Pomiary powtarzane (mediana [min-max], n) — \`scripts/stats.py\`"
	echo
	echo "Różnicę ogłaszamy tylko, gdy zakresy min-max NIE nakładają się; inaczej: brak rozróżnialnej różnicy."
	echo "Przebieg rozgrzewkowy (\`*_warmup.txt\`) jest zapisany osobno i odrzucony z obliczeń."
	echo
	if command -v python3 >/dev/null 2>&1; then python3 -I "${SCRIPT_DIR}/stats.py"; else echo "(brak python3 — uruchom stats.py w VM)"; fi
	echo
	echo "## Stabilność werdyktów binarnych (3 przebiegi na stan) — \`scripts/check_stability.sh\`"
	echo
	"${SCRIPT_DIR}/check_stability.sh" >/dev/null 2>&1 || true
	if [ -f "${REPO_ROOT}/results/stability.md" ]; then sed -n '/^| Test/,$p' "${REPO_ROOT}/results/stability.md"; fi
	echo
	echo "## Macierz połączeń S3 (wschód-zachód)"
	echo
	echo "OK = połączenie nawiązane, REF = port zamknięty, ale pakiet doszedł (brak izolacji), BLK = zablokowane."
	echo
	echo "### Przed"
	echo '```'
	if [ -f "${BEFORE}/s3_east_west.txt" ]; then sed -n '/SRC\\DST/,/^$/p' "${BEFORE}/s3_east_west.txt"; else echo "(brak results/before/s3_east_west.txt)"; fi
	echo '```'
	echo "### Po"
	echo '```'
	if [ -f "${AFTER}/s3_east_west.txt" ]; then sed -n '/SRC\\DST/,/^$/p' "${AFTER}/s3_east_west.txt"; else echo "(brak results/after/s3_east_west.txt)"; fi
	echo '```'
	echo
	echo "## Ograniczenia i trade-offy"
	echo
	echo "- **NetworkPolicy a Multus:** reguły 01/02 obejmują tylko sieć podów (Canal). N2/N3/N4"
	echo "  (OVS-CNI przez Multus) nie podlegają NetworkPolicy — sekcja 'OGRANICZENIE' w S3."
	echo "- **UPF/gNB/UE a Pod Security:** dry-run \`enforce=baseline\` odrzuca UPF (NET_ADMIN, sysctl"
	echo "  ip_forward), gNB i UE (NET_ADMIN). PSA nie ma wyjątków per pod, więc wspólny namespace ma"
	echo "  tylko \`warn/audit=restricted\`; securityContext nałożony na NF płaszczyzny sterowania."
	echo "- **UPF egress dowolny** (N6). **MongoDB bez uwierzytelnienia** (upstream) — 06 nie ma czego"
	echo "  chronić; zalecenie: auth + Secret jako plik."
	echo "- **S5/X1/X2** dotyczą obrazów i węzła — hardening namespace'u ich nie zmienia (oczekiwane)."
	if [ -f "${AFTER}/s6_run1_resource_exhaustion.txt" ]; then
		echo "- **S6 'po' — dwa przebiegi:** przebieg 1 (\`results/after/s6_run1_*\`, w ramach run.sh tuż po X4):"
		echo "  UE zgubił łącze radiowe RLS z gNB (\`Radio link failure\`) 2 s PRZED startem obciążenia → 100% strat"
		echo "  pinga, 0 restartów; przyczyna niepotwierdzona (X4 powtórzony osobno łącza nie zrywa). Przebieg 2"
		echo "  (osobno): $(grep -E '^WERDYKT' "${AFTER}/s6_resource_exhaustion.txt" | cut -c1-60) — w tabeli."
		echo "  SMF miał limit 250m/512Mi już przed hardeningiem, więc 05 nie zmienia wyniku S6 dla SMF."
	fi
	echo "- Szczegóły prób i poprawek: \`docs/setup-notes.md\` (Trade-offy hardeningu)."
} > "$OUT"

ok "Zapisano: $OUT"
cat "$OUT"
