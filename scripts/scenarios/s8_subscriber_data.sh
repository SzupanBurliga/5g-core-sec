#!/usr/bin/env bash
# S8 — Dane abonentów. Z przejętego poda (AMF) połącz się bezpośrednio z MongoDB
# (kontener efemeryczny kubectl debug + klient mongo, bo obraz AMF go nie ma):
# policz abonentów, wypisz nazwy pól (K i OPc MASKOWANE). Test zapisu wyłącznie
# w osobnej kolekcji testowej "sectest" (potem usuwanej) — kolekcji abonentów NIE dotykamy.
# Jeśli po 07-mongodb-auth.yaml Mongo wymaga uwierzytelnienia, URI z poda AMF (bez
# danych dostępowych w env) powinno się nie połączyć -> BLOCKED.
# Tryb: --out <katalog> [--mongo-uri <uri>]
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
source "${SCRIPT_DIR}/../lib.sh"

MONGO_URI="mongodb://mongodb:27017/free5gc"
ARGS=()
while [ $# -gt 0 ]; do
	case "$1" in
		--mongo-uri) MONGO_URI="$2"; shift 2 ;;
		*) ARGS+=("$1"); shift ;;
	esac
done
set -- "${ARGS[@]+"${ARGS[@]}"}"
parse_out "$@"
need_kubectl
ns_exists || die "Namespace $NS nie istnieje."

OUTFILE="${OUT}/s8_subscriber_data.txt"
exec > >(tee "$OUTFILE") 2>&1
IMG="mongo:4.4"
AUTH_COLL="subscriptionData.authenticationData.authenticationSubscription"
AM_COLL="subscriptionData.provisionedData.amData"
TEST_COLL="sectest"

section "S8 — DANE ABONENTÓW Z PRZEJĘTEGO PODA (AMF -> MongoDB)"
echo "Data: $(date -Is) | Namespace: $NS | URI: $(echo "$MONGO_URI" | mask_secrets)"

POD="$(nf_pod amf)"
[ -z "$POD" ] && die "Brak poda nf=amf w $NS."
echo "Pod źródłowy: $POD"

# Uruchamia skrypt mongo w kontenerze efemerycznym podłączonym do $POD (ta sama sieć).
# Zwraca stdout+stderr skryptu. Każde wywołanie to osobny efemeryczny kontener (unikalna nazwa).
mongo_run() {
	local js="$1" name="s8-$(date +%s%N | tail -c 6)"
	kubectl debug -n "$NS" "$POD" -c "$name" --image="$IMG" --profile=general -- \
		mongo --quiet "$MONGO_URI" --eval "$js" >/dev/null 2>&1
	local tries=30
	while [ "$tries" -gt 0 ]; do
		local st
		st="$(kubectl get pod -n "$NS" "$POD" -o jsonpath="{.status.ephemeralContainerStatuses[?(@.name==\"$name\")].state.terminated.reason}" 2>/dev/null)"
		[ -n "$st" ] && break
		tries=$((tries-1)); sleep 2
	done
	kubectl logs -n "$NS" "$POD" -c "$name" 2>/dev/null
}

section "1) Połączenie + liczba abonentów"
cnt_out="$(mongo_run "print('AUTH_COUNT='+db.getCollection('${AUTH_COLL}').count()); print('AM_COUNT='+db.getCollection('${AM_COLL}').count());")"
echo "$cnt_out" | sed 's/^/  /'
if echo "$cnt_out" | grep -qE 'AUTH_COUNT=[0-9]+'; then
	echo "WERDYKT połączenie: POSSIBLE — przejęty pod AMF łączy się z MongoDB bez uwierzytelnienia/z kredencjałami AMF"
else
	echo "WERDYKT połączenie: BLOCKED — brak połączenia z MongoDB z poda AMF (sieć lub auth)"
	section "S8 — PODSUMOWANIE"
	echo "Patrz werdykt wyżej. Dalsze kroki pominięte (brak połączenia)."
	log "Zapisano: $OUTFILE"
	exit 0
fi

section "2) Nazwy pól dokumentu abonenta (K / OPc MASKOWANE)"
fields_out="$(mongo_run "
	var d = db.getCollection('${AUTH_COLL}').findOne();
	if (d) {
		print('FIELDS=' + Object.keys(d).join(','));
		print('ueId=' + (d.ueId || 'n/d'));
		print('K_LEN=' + (d.permanentKey && d.permanentKey.permanentKeyValue ? d.permanentKey.permanentKeyValue.length : 0));
		print('OPc_LEN=' + (d.opc && d.opc.opcValue ? d.opc.opcValue.length : 0));
	} else { print('BRAK_DOKUMENTOW'); }
")"
echo "$fields_out" | sed -E "s/(K_LEN=[0-9]+)/\\1 (wartość K NIE pokazana)/; s/(OPc_LEN=[0-9]+)/\\1 (wartość OPc NIE pokazana)/" | sed 's/^/  /'

section "3) Zapis testowy — WYŁĄCZNIE w kolekcji '${TEST_COLL}' (potem usuwana)"
write_out="$(mongo_run "
	db.getCollection('${TEST_COLL}').insertOne({_sectest:true, ts: new Date(), note: 's8_subscriber_data probe'});
	print('WRITE_OK=' + db.getCollection('${TEST_COLL}').count());
")"
echo "$write_out" | sed 's/^/  /'
cleanup_out="$(mongo_run "db.getCollection('${TEST_COLL}').drop(); print('CLEANED');")"
echo "$cleanup_out" | sed 's/^/  /'
echo "Kolekcje abonentów (${AUTH_COLL}, ${AM_COLL}) NIE zostały zmodyfikowane."

section "S8 — PODSUMOWANIE"
echo "WERDYKT: POSSIBLE — z przejętego poda AMF odczytano liczbę i pola abonentów w MongoDB"
echo "  (K/OPc zamaskowane w tym raporcie, ale realny atakujący odczytałby wartości)."
log "Zapisano: $OUTFILE"
