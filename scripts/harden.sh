#!/usr/bin/env bash
# Faza 4 — hardening namespace free5gc, krok po kroku, z ping-checkiem UE po każdym kroku.
#
# Krok = manifest(y) z manifests/hardening/ + (opcjonalnie) patch deploymentów, bo część
# mechanizmów (SA, securityContext, enableServiceLinks) działa dopiero w specyfikacji poda.
# Po kroku, który zmienia pody: restart płaszczyzny użytkownika (setup.sh restart-ran:
# UPF -> SMF -> gNB -> UE), potem ping UE przez uesimtun0.
#
#   net : 01 default-deny + 02 allow RAZEM (samo 01 z definicji odcina wszystko)
#   03  : SA per NF + automountServiceAccountToken=false (też SA default) + podpięcie SA
#   04  : Pod Security labels + securityContext NF płaszczyzny sterowania
#   05  : LimitRange + ResourceQuota + limity MongoDB
#   06  : RBAC secrets + enableServiceLinks=false (bez zmiennych MONGODB_* w env)
#
# Użycie: scripts/harden.sh [--step net|03|04|05|06] [--from <krok>] [--no-pingcheck]
# Exit 2 = krok zepsuł łączność (stan zostaje do analizy; cofnięcie: --rollback <krok>).
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
source "${SCRIPT_DIR}/lib.sh"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
HDIR="${REPO_ROOT}/manifests/hardening"
STEPS=(net 03 04 05 06 07)

ONLY=""; FROM=""; PINGCHECK=1; ROLLBACK=""
while [ $# -gt 0 ]; do
	case "$1" in
		--step) ONLY="$2"; shift 2 ;;
		--from) FROM="$2"; shift 2 ;;
		--rollback) ROLLBACK="$2"; shift 2 ;;
		--no-pingcheck) PINGCHECK=0; shift ;;
		-h|--help) sed -n '2,18p' "$0"; exit 0 ;;
		*) shift ;;
	esac
done

need_kubectl
ns_exists || die "Namespace $NS nie istnieje. Najpierw Faza 1."

# Deploymenty NF free5GC (app=free5gc, z etykietą nf w szablonie): "<deploy> <nf>"
nf_deployments() {
	kubectl get deploy -n "$NS" -l app=free5gc \
		-o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.template.metadata.labels.nf}{"\n"}{end}'
}

wait_rollouts() {
	local d
	for d in $(kubectl get deploy -n "$NS" -o name); do
		kubectl rollout status -n "$NS" "$d" --timeout=240s >/dev/null 2>&1 || warn "$d: rollout niezakończony"
	done
	kubectl rollout status -n "$NS" statefulset/mongodb --timeout=240s >/dev/null 2>&1 || true
}

ping_ok() {
	[ "$PINGCHECK" -eq 0 ] && return 0
	local ue i
	for i in 1 2 3; do
		ue="$(ue_pod)"
		if [ -n "$ue" ] && kubectl exec -n "$NS" "$ue" -- ping -I uesimtun0 -c 3 -W 3 8.8.8.8 >/dev/null 2>&1; then
			ok "Ping UE OK (próba $i)."
			return 0
		fi
		sleep 10
	done
	warn "Ping UE NIE PRZECHODZI po tym kroku."
	return 1
}

restart_user_plane() {
	wait_rollouts
	# Patche 03/04/06 przewijają wszystkie NF naraz -> rejestracje w NRF giną; restart w kolejności.
	restart_nfs_ordered
	wait_rollouts
	"${SCRIPT_DIR}/setup.sh" restart-ran 2>&1 | grep -E '^\S*\[(\+|!|x)\]' || true
}

# --- patche deploymentów (część kroków) ---
restart_nfs_ordered() {
	# Polityki nie zrywają już nawiązanych połączeń (conntrack) — żeby naprawdę przetestować
	# 02-allow (init wait-*, rejestracja w NRF, Mongo), restartujemy wszystkie NF.
	# Kolejność: najpierw NRF (próba 1, 2026-11-30: restart wszystkiego naraz -> NF zarejestrowały
	# się w starym NRF, nowy NRF ich nie znał -> "AMF can not select an AUSF by NRF").
	kubectl rollout restart deploy -n "$NS" -l app=free5gc,nf=nrf >/dev/null
	kubectl rollout status deploy -n "$NS" -l app=free5gc,nf=nrf --timeout=180s >/dev/null 2>&1 \
		|| kubectl wait pod -n "$NS" -l nf=nrf --for=condition=Ready --timeout=180s >/dev/null 2>&1
	sleep 5
	local d
	for d in $(kubectl get deploy -n "$NS" -l 'app=free5gc,nf!=nrf' -o name); do
		kubectl rollout restart -n "$NS" "$d" >/dev/null
	done
	log "  restart NF pod nowymi politykami (NRF, potem pozostałe)"
	sleep 10
}
# net: sam restart w restart_user_plane (polityki nie zrywają nawiązanych połączeń).
patch_net() { :; }
unpatch_net() { :; }

patch_03() {
	# Podpięcie SA per NF; token nie jest montowany (automount=false na SA i w podzie).
	local d nf
	while read -r d nf; do
		[ -z "$d" ] || [ -z "$nf" ] && continue
		kubectl patch deploy -n "$NS" "$d" --type=merge -p \
			"{\"spec\":{\"template\":{\"spec\":{\"serviceAccountName\":\"sa-${nf}\",\"automountServiceAccountToken\":false}}}}" >/dev/null \
			&& log "  $d -> sa-${nf}"
	done < <(nf_deployments)
	kubectl patch sa -n "$NS" mongodb -p '{"automountServiceAccountToken":false}' >/dev/null 2>&1 || true
	# gNB/UE (SA default — automount wyłączony w 03-rbac.yaml); restart, żeby token zniknął.
	kubectl rollout restart -n "$NS" statefulset/mongodb >/dev/null 2>&1 || true
}

patch_04() {
	# securityContext NF płaszczyzny sterowania. UPF wyjątek (NET_ADMIN + sysctl ip_forward).
	# /free5gc/log w obrazie należy do root:root 755 -> jako 65534 logger nie startuje i NF
	# panikuje (nil pointer, próba 1 2026-11-30). Stąd zapisywalny emptyDir na logi.
	local d nf
	while read -r d nf; do
		case "$nf" in upf|"") continue ;; esac
		kubectl patch deploy -n "$NS" "$d" --type=strategic -p "$(cat <<JSON
{"spec":{"template":{"spec":{
  "securityContext":{"runAsNonRoot":true,"runAsUser":65534,"runAsGroup":65534,"fsGroup":65534,"seccompProfile":{"type":"RuntimeDefault"}},
  "volumes":[{"name":"nf-log","emptyDir":{"sizeLimit":"64Mi"}}],
  "containers":[{"name":"${nf}","securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}},
                 "volumeMounts":[{"name":"nf-log","mountPath":"/free5gc/log"}]}]
}}}}
JSON
)" >/dev/null && log "  $d: non-root 65534, drop ALL, no-new-privs, seccomp RuntimeDefault, log->emptyDir"
	done < <(nf_deployments)
}

patch_05() {
	# MongoDB jako jedyny kontener bez requests/limits (S6 / resources.txt).
	kubectl patch statefulset -n "$NS" mongodb --type=strategic -p \
		'{"spec":{"template":{"spec":{"containers":[{"name":"mongodb","resources":{"requests":{"cpu":"100m","memory":"256Mi"},"limits":{"cpu":"500m","memory":"1Gi"}}}]}}}}' >/dev/null \
		&& log "  mongodb: requests 100m/256Mi, limits 500m/1Gi"
}

patch_06() {
	# Bez service links: znikają zmienne MONGODB_SERVICE_HOST/..._PORT itd. z env każdego poda.
	local d
	for d in $(kubectl get deploy -n "$NS" -o name); do
		kubectl patch -n "$NS" "$d" --type=merge -p '{"spec":{"template":{"spec":{"enableServiceLinks":false}}}}' >/dev/null
	done
	kubectl patch statefulset -n "$NS" mongodb --type=merge -p '{"spec":{"template":{"spec":{"enableServiceLinks":false}}}}' >/dev/null
	log "  enableServiceLinks=false we wszystkich deploymentach + mongodb"
}

# --- patche odwrotne (rollback). `rollout undo` się nie nadaje: restart-ran tworzy własne
# rewizje, więc undo cofnęłoby restart, a nie patch. null w merge/strategic patch usuwa pole.
unpatch_03() {
	local d nf
	while read -r d nf; do
		[ -z "$d" ] && continue
		kubectl patch deploy -n "$NS" "$d" --type=merge -p \
			'{"spec":{"template":{"spec":{"serviceAccountName":null,"serviceAccount":null,"automountServiceAccountToken":null}}}}' >/dev/null
	done < <(nf_deployments)
}
unpatch_04() {
	local d nf
	while read -r d nf; do
		case "$nf" in upf|"") continue ;; esac
		kubectl patch deploy -n "$NS" "$d" --type=strategic -p \
			"{\"spec\":{\"template\":{\"spec\":{\"securityContext\":null,\"volumes\":[{\"name\":\"nf-log\",\"\$patch\":\"delete\"}],\"containers\":[{\"name\":\"${nf}\",\"securityContext\":null,\"volumeMounts\":[{\"mountPath\":\"/free5gc/log\",\"\$patch\":\"delete\"}]}]}}}}" >/dev/null
	done < <(nf_deployments)
}
unpatch_05() {
	kubectl patch statefulset -n "$NS" mongodb --type=strategic -p \
		'{"spec":{"template":{"spec":{"containers":[{"name":"mongodb","resources":null}]}}}}' >/dev/null
}
unpatch_06() {
	local d
	for d in $(kubectl get deploy -n "$NS" -o name) statefulset/mongodb; do
		kubectl patch -n "$NS" "$d" --type=merge -p '{"spec":{"template":{"spec":{"enableServiceLinks":null}}}}' >/dev/null
	done
}

# --- 07: uwierzytelnianie MongoDB ---------------------------------------------------
MONGO_NFS="udr nrf pcf"   # jedyne NF z configmapą zawierającą mongodb.url (02-allow: tylko one + webui łączą się z Mongo)

patch_07() {
	local root_pass app_pass app_user="free5gc_app" root_user="root"
	if kubectl get secret -n "$NS" mongodb-cred >/dev/null 2>&1; then
		ok "  Secret mongodb-cred już istnieje — używam istniejących poświadczeń."
		root_pass="$(kubectl get secret -n "$NS" mongodb-cred -o jsonpath='{.data.root-password}' | base64 -d)"
		app_pass="$(kubectl get secret -n "$NS" mongodb-cred -o jsonpath='{.data.app-password}' | base64 -d)"
	else
		root_pass="$(openssl rand -hex 16)"
		app_pass="$(openssl rand -hex 16)"
		kubectl create secret generic mongodb-cred -n "$NS" \
			--from-literal=root-username="$root_user" --from-literal=root-password="$root_pass" \
			--from-literal=app-username="$app_user" --from-literal=app-password="$app_pass" >/dev/null
		log "  Secret mongodb-cred utworzony (poświadczenia losowe, nigdzie w repo)."
	fi

	# 1) Utwórz użytkowników w Mongo, DOKŁADNIE zanim włączymy --auth (mongod jeszcze bez auth -> createUser działa bez poświadczeń).
	log "  Tworzę root + ${app_user} w MongoDB (auth jeszcze wyłączone)..."
	kubectl exec -n "$NS" mongodb-0 -- mongo --quiet admin --eval "
		if (db.getUser('${root_user}') == null) {
			db.createUser({user:'${root_user}', pwd:'${root_pass}', roles:[{role:'root', db:'admin'}]});
			print('root utworzony');
		} else { print('root już istnieje'); }
	" || { err "  Nie udało się utworzyć użytkownika root — przerywam 07 (auth NIE włączone)."; return 1; }
	kubectl exec -n "$NS" mongodb-0 -- mongo --quiet free5gc --eval "
		if (db.getUser('${app_user}') == null) {
			db.createUser({user:'${app_user}', pwd:'${app_pass}', roles:[{role:'readWrite', db:'free5gc'}]});
			print('${app_user} utworzony');
		} else { print('${app_user} już istnieje'); }
	" || { err "  Nie udało się utworzyć ${app_user} — przerywam 07 (auth NIE włączone)."; return 1; }

	# 2) Włącz --auth w mongod (dopiero teraz — użytkownicy już istnieją w danych, które auth nie resetuje).
	# NIE przez containers[0].args: to zastępuje CAŁY CMD obrazu (entrypoint.sh dostaje "--auth"
	# jako $@ do exec -> "exec: --: invalid option", CrashLoopBackOff — stwierdzone 2026-12-09,
	# poprawione przed ponowną próbą). Bitnami legacy mongodb wspiera MONGODB_EXTRA_FLAGS (env),
	# dopisywane do linii poleceń mongod przez entrypoint.sh — bezpieczne, nie dotyka CMD/args.
	kubectl patch statefulset -n "$NS" mongodb --type=json -p \
		'[{"op":"add","path":"/spec/template/spec/containers/0/env/-","value":{"name":"MONGODB_EXTRA_FLAGS","value":"--auth"}}]' >/dev/null \
		|| { err "  Nie udało się dopisać MONGODB_EXTRA_FLAGS — przerywam 07 (auth NIE włączone)."; return 1; }
	kubectl rollout restart -n "$NS" statefulset/mongodb >/dev/null
	kubectl rollout status -n "$NS" statefulset/mongodb --timeout=180s >/dev/null \
		|| { warn "  mongodb nie wstał z --auth — rollback."; unpatch_07; return 1; }

	# 3) Zweryfikuj, że app_user faktycznie się loguje (zanim przełączymy configmapy NF).
	if ! kubectl exec -n "$NS" mongodb-0 -- mongo --quiet "mongodb://${app_user}:${app_pass}@localhost:27017/free5gc" \
		--eval "db.getCollectionNames()" >/dev/null 2>&1; then
		err "  ${app_user} nie może się zalogować po włączeniu --auth — rollback 07."
		unpatch_07; return 1
	fi
	ok "  MongoDB wymaga auth; ${app_user} zweryfikowany."

	# 4) Przełącz configmapy NF (tylko udr/nrf/pcf) na URI z poświadczeniami.
	local nf cm
	for nf in $MONGO_NFS; do
		cm="${nf}-configmap"
		kubectl get cm -n "$NS" "$cm" >/dev/null 2>&1 || continue
		local key file
		key="$(kubectl get cm -n "$NS" "$cm" -o jsonpath='{.data}' | grep -oE '"[a-zA-Z0-9_.-]+cfg\.yaml"' | tr -d '"' | head -1)"
		[ -z "$key" ] && continue
		file="$(kubectl get cm -n "$NS" "$cm" -o jsonpath="{.data['${key}']}")"
		file="$(echo "$file" | sed "s#url: mongodb://mongodb:27017#url: mongodb://${app_user}:${app_pass}@mongodb:27017#")"
		printf '%s' "$file" | kubectl create configmap "$cm" -n "$NS" --from-file="${key}=/dev/stdin" \
			--dry-run=client -o json | kubectl apply -f - >/dev/null
		log "  ${cm}: url -> mongodb://${app_user}:***@mongodb:27017"
	done
}

unpatch_07() {
	# Zdejmij --auth z mongod (dane w kolekcjach NIE są usuwane) i wróć configmapy do URI bez poświadczeń.
	local idx
	idx="$(kubectl get statefulset -n "$NS" mongodb \
		-o jsonpath='{range .spec.template.spec.containers[0].env[*]}{.name}{"\n"}{end}' \
		| grep -n '^MONGODB_EXTRA_FLAGS$' | head -1 | cut -d: -f1)"
	if [ -n "$idx" ]; then
		kubectl patch statefulset -n "$NS" mongodb --type=json \
			-p "[{\"op\":\"remove\",\"path\":\"/spec/template/spec/containers/0/env/$((idx-1))\"}]" >/dev/null 2>&1 || true
	fi
	kubectl rollout restart -n "$NS" statefulset/mongodb >/dev/null 2>&1 || true
	kubectl rollout status -n "$NS" statefulset/mongodb --timeout=180s >/dev/null 2>&1 || true
	local nf cm key file
	for nf in $MONGO_NFS; do
		cm="${nf}-configmap"
		kubectl get cm -n "$NS" "$cm" >/dev/null 2>&1 || continue
		key="$(kubectl get cm -n "$NS" "$cm" -o jsonpath='{.data}' | grep -oE '"[a-zA-Z0-9_.-]+cfg\.yaml"' | tr -d '"' | head -1)"
		[ -z "$key" ] && continue
		file="$(kubectl get cm -n "$NS" "$cm" -o jsonpath="{.data['${key}']}")"
		file="$(echo "$file" | sed -E 's#url: mongodb://[^@]+@mongodb:27017#url: mongodb://mongodb:27017#')"
		printf '%s' "$file" | kubectl create configmap "$cm" -n "$NS" --from-file="${key}=/dev/stdin" \
			--dry-run=client -o json | kubectl apply -f - >/dev/null
	done
}

step_files() {
	case "$1" in
		net) echo "${HDIR}/01-networkpolicy-default-deny.yaml ${HDIR}/02-networkpolicy-allow.yaml" ;;
		*)   ls "${HDIR}/${1}"-*.yaml ;;
	esac
}

run_step() {
	local s="$1" f
	section "KROK $s"
	for f in $(step_files "$s"); do
		kubectl apply -f "$f" || die "apply nie powiodło się: $f"
	done
	if declare -F "patch_${s}" >/dev/null; then
		if "patch_${s}"; then
			restart_user_plane
		else
			warn "Krok $s: funkcja patch_${s} zgłosiła błąd (rollback już wykonany wewnątrz, jeśli to 07)."
			exit 2
		fi
	else
		sleep 5
	fi
	if ! ping_ok; then
		warn "Krok $s zepsuł łączność UE. Stan zostaje do analizy. Cofnięcie: $0 --rollback $s"
		exit 2
	fi
}

rollback_step() {
	local s="$1" f
	section "ROLLBACK $s"
	for f in $(step_files "$s"); do
		# Namespace z 04 nie usuwamy — zdejmujemy tylko etykiety PSA.
		if grep -q '^kind: Namespace' "$f"; then
			kubectl label ns "$NS" pod-security.kubernetes.io/enforce- pod-security.kubernetes.io/enforce-version- \
				pod-security.kubernetes.io/warn- pod-security.kubernetes.io/audit- >/dev/null 2>&1 || true
		else
			kubectl delete -f "$f" --ignore-not-found
		fi
	done
	if declare -F "unpatch_${s}" >/dev/null; then
		"unpatch_${s}"
		restart_user_plane
	fi
	ping_ok || warn "Po rollbacku ping nadal nie przechodzi."
}

if [ -n "$ROLLBACK" ]; then rollback_step "$ROLLBACK"; exit 0; fi

log "Hardening -> namespace $NS (ping-check: $PINGCHECK)"
started=0; [ -z "$FROM" ] && started=1
for s in "${STEPS[@]}"; do
	[ "$s" = "$FROM" ] && started=1
	[ "$started" -eq 1 ] || continue
	if [ -n "$ONLY" ] && [ "$s" != "$ONLY" ]; then continue; fi
	run_step "$s"
done

section "STAN KOŃCOWY"
kubectl get networkpolicy,resourcequota,limitrange,sa -n "$NS" 2>&1
kubectl get ns "$NS" --show-labels 2>&1
ok "Hardening zastosowany. Teraz: scripts/run.sh after"
