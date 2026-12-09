#!/usr/bin/env bash
# Faza 1 — stawia klaster i rdzeń 5G. Wariant: niloysh/testbed-automator (k8s)
# + niloysh/free5gc-k8s (free5GC v3.2.0) + UERANSIM. Abonent przez API WebUI.
#
# Uruchamiać WEWNĄTRZ VM free5gc jako zwykły użytkownik (nie root).
# Idempotentny: ponowne uruchomienie nie duplikuje obiektów.
#
# NIE uruchamiać bez przeglądu — zmienia klaster. CLAUDE.md: zatrzymaj się i
# pytaj człowieka przy zmianie jądra / reinstalacji klastra.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib.sh
source "${SCRIPT_DIR}/lib.sh"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

SRC_DIR="${SRC_DIR:-${HOME}/src}"
TESTBED_REPO="https://github.com/niloysh/testbed-automator.git"
# Przypięty commit, względem którego napisana jest łatka CNI (patch_testbed_cni).
TESTBED_REF="${TESTBED_REF:-628abb8}"
# Canal = Flannel + Calico policy. Calico 3.28 wspiera k8s 1.27-1.30 (testbed: 1.28).
CANAL_MANIFEST="${CANAL_MANIFEST:-https://raw.githubusercontent.com/projectcalico/calico/v3.28.2/manifests/canal.yaml}"
FREE5GC_REPO="https://github.com/niloysh/free5gc-k8s.git"
MONGO_IMAGE="${MONGO_IMAGE:-docker.io/bitnamilegacy/mongodb:4.4.4}"
WEBUI_USER="${WEBUI_USER:-admin}"
WEBUI_PASS="${WEBUI_PASS:-free5gc}"

usage() {
	cat <<EOF
Użycie: $0 [etap]
Etapy (domyślnie: all, po kolei):
  cluster     testbed-automator (CNI: Canal) -> klaster k8s single-node + npcheck
  npcheck     test egzekwowania NetworkPolicy -> results/np-enforcement-check.txt
  pin-ip      przypnij IP z instalacji (k8s0 + kubelet --node-ip); po zmianie IP z DHCP
  restart-ran restart UPF -> SMF -> gNB -> UE (po restarcie VM, gdy UE nie ma uesimtun0)
  gtp5g       zbuduj i załaduj moduł gtp5g (bin/install-gtp5g.sh)
  core        wdróż mongodb, networks5g, free5gc, webui
  webui-fix   popraw selektor webui-service (nf=webui)
  subscriber  dodaj abonenta przez API WebUI (ue1)
  ran         wdróż UERANSIM gNB + UE
  verify      sprawdź pody Running i NGAP
  all         wszystkie powyższe po kolei

Zmienne: SRC_DIR (domyślnie ~/src), WEBUI_USER, WEBUI_PASS.
EOF
}

git_sync() {
	# Sklonuj repo jeśli brak; w przeciwnym razie zostaw jak jest (nie nadpisuj lokalnych zmian).
	local url="$1" dir="$2"
	if [ -d "$dir/.git" ]; then
		ok "Repo istnieje: $dir (pomijam clone)"
	else
		log "git clone $url -> $dir"
		git clone "$url" "$dir" || die "git clone nie powiodło się: $url"
	fi
}

patch_testbed_cni() {
	# testbed-automator instaluje czysty Flannel, który NIE egzekwuje NetworkPolicy
	# (S3 i hardening 01-02 byłyby bez sensu). Podmieniamy install-cni() na Canal:
	# Flannel (sieć, ten sam podSubnet 10.244.0.0/16) + Calico (polityki).
	# Idempotentne: znacznik "PATCH 5g-core-sec". Opis w docs/setup-notes.md.
	local f="${SRC_DIR}/testbed-automator/install.sh"
	if grep -q 'PATCH 5g-core-sec' "$f"; then
		ok "install.sh już załatany (Canal)."
		return 0
	fi
	log "Łatam testbed-automator/install.sh: Flannel -> Canal (${CANAL_MANIFEST})"
	CANAL_MANIFEST="$CANAL_MANIFEST" python3 - "$f" <<'PY' || die "Łatanie install.sh nie powiodło się (zmieniła się struktura upstream?)."
import os, sys
p = sys.argv[1]
s = open(p).read()
start = s.index("# Install Flannel as CNI")
end = s.index("# Install Multus as meta CNI")
new = '''# Install Canal (Flannel networking + Calico NetworkPolicy) as CNI
# PATCH 5g-core-sec: czysty Flannel nie egzekwuje NetworkPolicy.
install-cni() {
  if kubectl get pods -n kube-system -l k8s-app=canal 2>/dev/null | grep -q '2/2'; then
    print_info "Canal is already running. Skipping installation."
  else
    print_info "Installing Canal (Flannel + Calico policy) as primary CNI ..."
    kubectl apply -f %s
    timer-sec 10
    kubectl wait pods -n kube-system -l k8s-app=canal --for condition=Ready --timeout=300s
  fi
}

''' % os.environ["CANAL_MANIFEST"]
s = s[:start] + new + s[end:]
s = s.replace('"Install Flannel as Primary CNI"', '"Install Canal as Primary CNI"')
s = s.replace('"Flannel installed."', '"Canal installed."')
open(p, "w").write(s)
PY
	grep -q 'PATCH 5g-core-sec' "$f" || die "Łatka nie została zastosowana."
	ok "install.sh załatany."
}

stage_cluster() {
	section "KLASTER (testbed-automator)"
	git_sync "$TESTBED_REPO" "${SRC_DIR}/testbed-automator"
	git -C "${SRC_DIR}/testbed-automator" checkout -q "$TESTBED_REF" 2>/dev/null \
		|| warn "Nie udało się przełączyć testbed-automator na ${TESTBED_REF} (lokalne zmiany?)."
	patch_testbed_cni
	if kubectl get nodes >/dev/null 2>&1 && kubectl get nodes | grep -q ' Ready '; then
		ok "Klaster już działa (węzeł Ready) — pomijam install.sh."
	else
		warn "Uruchamiam testbed-automator/install.sh. Na Ubuntu 24.04 patrz CLAUDE.md sek. 3.2."
		( cd "${SRC_DIR}/testbed-automator" && ./install.sh ) || die "install.sh nie powiodło się."
	fi
	kubectl get nodes
	log "CNI / sieć:"
	sudo ls -1 /etc/cni/net.d/ 2>/dev/null || true
	kubectl get pods -n kube-system 2>/dev/null | grep -Ei 'canal|calico|cilium|flannel|multus' || true
	stage_pin_ip
	stage_npcheck
}

stage_pin_ip() {
	# Multipass/HCS: VM dostaje IP z DHCP Default Switcha i po restarcie może dostać INNY.
	# kubeadm przypiął API/etcd/certyfikaty do IP z instalacji (advertise-address), więc po
	# zmianie: "dial tcp <stare IP>:6443: no route to host". Przypinamy to IP na stałe na
	# interfejsie dummy k8s0 (systemd-networkd) i ustawiamy kubelet --node-ip.
	# Klaster jest jednowęzłowy, więc wystarczy, że adres jest lokalny. Idempotentne.
	section "PRZYPIĘCIE IP WĘZŁA (k8s0)"
	local ip
	ip="$(sudo grep -oP '(?<=--advertise-address=)[0-9.]+' /etc/kubernetes/manifests/kube-apiserver.yaml 2>/dev/null)"
	[ -n "$ip" ] || die "Nie znaleziono advertise-address w kube-apiserver.yaml (klaster nie istnieje?)."
	log "advertise-address kubeadm: $ip"
	sudo tee /etc/systemd/network/10-k8s0.netdev >/dev/null <<EOF
[NetDev]
Name=k8s0
Kind=dummy
EOF
	sudo tee /etc/systemd/network/10-k8s0.network >/dev/null <<EOF
[Match]
Name=k8s0

[Network]
Address=${ip}/32
EOF
	sudo systemctl restart systemd-networkd
	local tries=15
	until ip -4 addr show 2>/dev/null | grep -q " ${ip}/"; do
		tries=$((tries-1)); [ "$tries" -gt 0 ] || die "Adres $ip nie pojawił się na k8s0."
		sleep 1
	done
	ok "Adres $ip obecny: $(ip -br addr show k8s0 2>/dev/null)"
	if ! grep -q -- "--node-ip=${ip}" /etc/default/kubelet 2>/dev/null; then
		echo "KUBELET_EXTRA_ARGS=--node-ip=${ip}" | sudo tee /etc/default/kubelet >/dev/null
		sudo systemctl restart kubelet
		log "kubelet: --node-ip=${ip}, restart."
	fi
	tries=60
	until kubectl get nodes 2>/dev/null | grep -q ' Ready '; do
		tries=$((tries-1)); [ "$tries" -gt 0 ] || die "Węzeł nie wrócił do Ready."
		sleep 3
	done
	ok "Węzeł Ready, API pod ${ip}:6443."
}

stage_npcheck() {
	# Faza 1A: czy CNI egzekwuje NetworkPolicy. curl przechodzi -> default-deny -> curl blokowany.
	section "TEST EGZEKWOWANIA NetworkPolicy (np-test)"
	local out="${REPO_ROOT}/results/np-enforcement-check.txt" t="np-test"
	mkdir -p "${REPO_ROOT}/results"
	{
		echo "# $(date -Iseconds)  CNI: $(sudo ls -1 /etc/cni/net.d/ 2>/dev/null | tr '\n' ' ')"
		kubectl create namespace "$t" --dry-run=client -o yaml | kubectl apply -f -
		kubectl -n "$t" run srv --image=nginx:1.27-alpine --labels=app=srv --port=80 2>&1 || true
		kubectl -n "$t" expose pod srv --port=80 2>&1 || true
		kubectl -n "$t" run cli --image=curlimages/curl:8.10.1 --command -- sleep 3600 2>&1 || true
		kubectl -n "$t" wait pod --all --for=condition=Ready --timeout=180s
		local before after
		before="$(kubectl -n "$t" exec cli -- curl -s -o /dev/null -m 5 -w '%{http_code}' http://srv 2>/dev/null)"; [ "$before" = 200 ] || before="FAIL(${before:-000})"
		echo "PRZED default-deny: curl http://srv -> ${before}"
		kubectl -n "$t" apply -f - <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: default-deny}
spec: {podSelector: {}, policyTypes: [Ingress]}
YAML
		sleep 5
		after="$(kubectl -n "$t" exec cli -- curl -s -o /dev/null -m 5 -w '%{http_code}' http://srv 2>/dev/null)"; [ "$after" = 200 ] || after="BLOCKED(${after:-000})"
		echo "PO default-deny:    curl http://srv -> ${after}"
		if [ "$before" = "200" ] && [ "$after" != "200" ]; then
			echo "WERDYKT: NetworkPolicy EGZEKWOWANA"
		else
			echo "WERDYKT: NetworkPolicy NIE egzekwowana (lub test nieudany) — zgłoś człowiekowi"
		fi
		kubectl delete namespace "$t" --wait=false
	} 2>&1 | tee "$out"
	grep -q 'EGZEKWOWANA$' "$out" && ok "NetworkPolicy egzekwowana." || warn "NetworkPolicy NIE egzekwowana — patrz $out"
}

stage_gtp5g() {
	section "gtp5g"
	git_sync "$FREE5GC_REPO" "${SRC_DIR}/free5gc-k8s"
	# gtp5g to moduł spoza drzewa: działa tylko z jądrem, pod które go zbudowano.
	# Automatyczna aktualizacja jądra (cloud-init package_upgrade / unattended-upgrades)
	# + restart VM = UPF CrashLoop "open Gtp5g: ... operation not supported".
	# Blokujemy metapakiety jądra, żeby restart nie zmieniał jądra po cichu.
	sudo apt-mark hold linux-generic linux-image-generic linux-headers-generic >/dev/null 2>&1 \
		&& ok "Metapakiety jądra wstrzymane (apt-mark hold)."
	if lsmod | grep -q '^gtp5g'; then
		ok "gtp5g już załadowany."
		return
	fi
	local kernel; kernel="$(uname -r)"
	if modprobe gtp5g 2>/dev/null || sudo modprobe gtp5g 2>/dev/null; then
		ok "gtp5g załadowany (moduł dla $kernel już był zbudowany)."
		return
	fi
	# Brak modułu dla bieżącego jądra -> nagłówki + przebudowa (stary build/ ma obiekty pod inne jądro).
	[ -d "/lib/modules/${kernel}/build" ] || sudo apt-get install -y "linux-headers-${kernel}" \
		|| die "Brak nagłówków linux-headers-${kernel}."
	[ -d "${SRC_DIR}/free5gc-k8s/build/gtp5g" ] && make -C "${SRC_DIR}/free5gc-k8s/build/gtp5g" clean >/dev/null 2>&1
	case "$kernel" in
		6.2*|6.[3-9]*|[7-9].*)
			warn "Jądro $kernel ≥ 6.2 — gtp5g v0.8.2 z planu B może się nie zbudować."
			warn "CLAUDE.md Faza 1C: zainstaluj nowszy gtp5g z github.com/free5gc/gtp5g i zweryfikuj z UPF v3.2.0, albo zgłoś człowiekowi." ;;
	esac
	if [ -x "${SRC_DIR}/free5gc-k8s/bin/install-gtp5g.sh" ]; then
		( cd "${SRC_DIR}/free5gc-k8s/bin" && ./install-gtp5g.sh ) || die "install-gtp5g.sh nie powiodło się."
	else
		die "Brak bin/install-gtp5g.sh w ${SRC_DIR}/free5gc-k8s."
	fi
	lsmod | grep '^gtp5g' || die "gtp5g nie załadował się po instalacji."
}

wait_running() {
	# Czekaj aż pody w namespace będą Running/Completed (maks. ~5 min).
	local tries=60
	while [ "$tries" -gt 0 ]; do
		local pending
		pending="$(kubectl get pods -n "$NS" --no-headers 2>/dev/null \
			| grep -Ev 'Running|Completed' | wc -l)"
		if [ "${pending:-1}" -eq 0 ] && kubectl get pods -n "$NS" --no-headers 2>/dev/null | grep -q .; then
			ok "Wszystkie pody w $NS gotowe."
			return 0
		fi
		log "Czekam na pody ($pending niegotowych)..."
		sleep 5
		tries=$((tries-1))
	done
	warn "Upłynął limit oczekiwania. Sprawdź: kubectl get pods -n $NS"
	kubectl get pods -n "$NS" -o wide
	return 1
}

apply_k() {
	# kubectl apply -k z poprawkami upstreamu free5gc-k8s (opis w docs/setup-notes.md):
	#  1. docker.io/bitnami/mongodb:4.4.4-debian-10-r0 usunięty z Docker Hub (Bitnami
	#     przeniosło stare tagi do bitnamilegacy w 2025) -> MONGO_IMAGE, ta sama 4.4.4.
	#  2. gnb-service jako headless (clusterIP: None): radio RLS UERANSIM to UDP;
	#     bez NAT ClusterIP UE gada wprost z IP poda gNB. Zabezpieczenie: UE gubiły
	#     zasięg ("Signal lost for cell"), ale część przypadków pokrywała się
	#     z zamrożeniami VM (docs/setup-notes.md), więc konieczność NIE jest dowiedziona.
	#  3. UPF: sysctl net.ipv4.ip_forward=1 w podzie. Calico CNI (Canal) ustawia
	#     w podach ip_forward=0 (pod Flannelem netns dziedziczył 1 z hosta), a UPF
	#     musi routować upfgtp -> eth0 (N6). Wymaga allowedUnsafeSysctls w kubelecie.
	local dir="$1" rendered
	rendered="$(kubectl kustomize "$dir")" || return 1
	printf '%s\n' "$rendered" | MONGO_IMAGE="$MONGO_IMAGE" python3 -c '
import os, sys, yaml
docs = [d for d in yaml.safe_load_all(sys.stdin) if d]
for d in docs:
    kind, meta = d.get("kind"), d.get("metadata", {})
    if kind in ("Deployment", "StatefulSet"):
        tpl = d["spec"]["template"]
        for c in tpl["spec"].get("containers", []):
            if c.get("image") == "docker.io/bitnami/mongodb:4.4.4-debian-10-r0":
                c["image"] = os.environ["MONGO_IMAGE"]
        if tpl.get("metadata", {}).get("labels", {}).get("nf") == "upf":
            sc = tpl["spec"].setdefault("securityContext", {})
            sysctls = [s for s in sc.get("sysctls", []) if s["name"] != "net.ipv4.ip_forward"]
            sc["sysctls"] = sysctls + [{"name": "net.ipv4.ip_forward", "value": "1"}]
    if kind == "Service" and meta.get("name") == "gnb-service":
        d["spec"]["clusterIP"] = "None"
yaml.safe_dump_all(docs, sys.stdout, sort_keys=False)
' | kubectl apply -n "$NS" -f -
}

enable_upf_sysctl() {
	# Kubelet musi dopuścić net.ipv4.ip_forward jako sysctl poda (to "unsafe" sysctl
	# — PSA baseline go zabrania, więc UPF i tak wymaga wyjątku w Fazie 4).
	local cfg=/var/lib/kubelet/config.yaml
	if sudo grep -q 'net.ipv4.ip_forward' "$cfg"; then
		ok "kubelet: allowedUnsafeSysctls zawiera net.ipv4.ip_forward."
		return 0
	fi
	log "kubelet: dodaję allowedUnsafeSysctls [net.ipv4.ip_forward] i restartuję kubelet"
	sudo grep -q '^allowedUnsafeSysctls:' "$cfg" \
		&& die "allowedUnsafeSysctls już istnieje w $cfg — dopisz net.ipv4.ip_forward ręcznie."
	printf 'allowedUnsafeSysctls:\n- net.ipv4.ip_forward\n' | sudo tee -a "$cfg" >/dev/null
	sudo systemctl restart kubelet
	local tries=30
	until kubectl get nodes 2>/dev/null | grep -q ' Ready '; do
		tries=$((tries-1)); [ "$tries" -gt 0 ] || die "Węzeł nie wrócił do Ready po restarcie kubeleta."
		sleep 2
	done
	ok "kubelet zrestartowany, węzeł Ready."
}

stage_core() {
	section "RDZEŃ 5G (free5gc-k8s v3.2.0)"
	local base="${SRC_DIR}/free5gc-k8s"
	[ -d "$base" ] || die "Brak $base — uruchom najpierw etap gtp5g/clone."
	kubectl get ns "$NS" >/dev/null 2>&1 || kubectl create namespace "$NS"
	enable_upf_sysctl
	# Kolejność wg README niloysh/free5gc-k8s.
	for k in mongodb networks5g free5gc free5gc-webui; do
		if [ -d "${base}/${k}" ]; then
			log "kubectl apply -k ${k}"
			apply_k "${base}/${k}" || die "apply -k ${k} nie powiodło się."
		else
			warn "Brak katalogu ${base}/${k} — pomijam (sprawdź strukturę repo)."
		fi
		wait_running || warn "Kontynuuję mimo niegotowych podów."
	done
	fix_webui_selector
	kubectl get pods -n "$NS" -o wide
}

fix_webui_selector() {
	# Upstream: webui-service ma selektor app=free5gc, a pod WebUI nie ma własnej etykiety,
	# więc NodePort 30505 rozrzuca ruch na WSZYSTKIE NF-y (connection refused / losowe 404).
	# Dodajemy nf=webui do szablonu poda i zawężamy selektor usługi. Idempotentne.
	log "Poprawka selektora webui-service (nf=webui)"
	kubectl patch deploy -n "$NS" free5gc-webui --type=merge \
		-p '{"spec":{"template":{"metadata":{"labels":{"nf":"webui"}}}}}' >/dev/null
	kubectl patch svc -n "$NS" webui-service --type=merge \
		-p '{"spec":{"selector":{"app":"free5gc","nf":"webui"}}}' >/dev/null
	kubectl rollout status -n "$NS" deploy/free5gc-webui --timeout=180s
	local tries=30
	until curl -s -m 3 -o /dev/null "http://$(node_ip):${WEBUI_NODEPORT}/"; do
		tries=$((tries-1)); [ "$tries" -gt 0 ] || { warn "WebUI nie odpowiada na :${WEBUI_NODEPORT}"; return 1; }
		sleep 2
	done
	ok "WebUI odpowiada na :${WEBUI_NODEPORT} ($(kubectl get endpoints -n "$NS" webui-service -o jsonpath='{.subsets[0].addresses[*].ip}'))"
}

node_ip() {
	kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}' 2>/dev/null
}

stage_subscriber() {
	section "ABONENT (API WebUI)"
	local ip; ip="$(node_ip)"
	[ -n "$ip" ] || die "Nie udało się ustalić IP węzła."
	local base="http://${ip}:${WEBUI_NODEPORT}"
	local ue_dir="${SRC_DIR}/free5gc-k8s/ueransim/ueransim-ue"

	# WebUI v3.2.0 = free5gc/webconsole v1.1.0: POST /api/login -> {"access_token"},
	# POST /api/subscriber/:ueId/:servingPlmnId z nagłówkiem "Token". Format ciała
	# jak w frontend/src/pages/Subscribers/components/SubscriberModal.js (v1.1.0).
	# Każdy UE z ueransim-ue/ue*/ue*.yaml (PLMN 00101, slice sst1/sd000001, DNN internet).
	# Parsowanie regexem, nie PyYAML: niecytowane "sd: 000001" YAML czyta jako liczbę.
	WEBUI_BASE="$base" WEBUI_USER="$WEBUI_USER" WEBUI_PASS="$WEBUI_PASS" python3 - "$ue_dir" <<'PY' || warn "Dodawanie abonentów nie powiodło się — dodaj ręcznie przez WebUI."
import glob, json, os, re, sys, urllib.request, urllib.error
base = os.environ["WEBUI_BASE"]
user, pw = os.environ.get("WEBUI_USER", "admin"), os.environ.get("WEBUI_PASS", "free5gc")

def call(method, path, body=None, token=None):
    req = urllib.request.Request(base + path, method=method,
                                 data=json.dumps(body).encode() if body is not None else None,
                                 headers={"Content-Type": "application/json", **({"Token": token} if token else {})})
    try:
        with urllib.request.urlopen(req, timeout=15) as r:
            return r.status, r.read().decode()
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()

def field(txt, name):
    m = re.search(r"^\s*%s:\s*['\"]?([^'\"\s#]+)" % name, txt, re.M)
    return m.group(1) if m else None

st, out = call("POST", "/api/login", {"username": user, "password": pw})
if st == 200:
    token = json.loads(out)["access_token"]
elif user == "admin" and pw == "free5gc":
    # webconsole v1.1.0: admin/free5gc sprawdza TYLKO frontend (AuthHelper.js), a backend
    # (CheckAuth/GetTenantId) traktuje nagłówek "Token: admin" jako administratora — bez JWT.
    # Robimy to samo co frontend. To zarazem znalezisko bezpieczeństwa (docs/setup-notes.md).
    print("[*] /api/login -> HTTP %s; używam wbudowanego tokenu administratora 'admin' (jak frontend v1.1.0)." % st)
    token = "admin"
else:
    sys.exit("[x] Login WebUI: HTTP %s %s" % (st, out[:200]))

# Tylko pliki konfiguracji UERANSIM (z "supi:"), nie ue-deployment.yaml itp.
files = sorted(f for f in glob.glob(os.path.join(sys.argv[1], "ue*", "*.yaml"))
               if re.search(r"^\s*supi:", open(f).read(), re.M))
if not files:
    sys.exit("[x] Brak plików UE w " + sys.argv[1])
for f in files:
    t = open(f).read()
    imsi = field(t, "supi").replace("imsi-", "")
    plmn = field(t, "mcc") + field(t, "mnc")
    key, op, optype = field(t, "key"), field(t, "op"), field(t, "opType")
    sst = int(re.search(r"sst:\s*(\d+)", t).group(1))
    sd = re.search(r"sd:\s*['\"]?([0-9A-Fa-f]{6})", t).group(1).lower()
    dnn = field(t, "apn") or "internet"
    snssai, skey = {"sst": sst, "sd": sd}, "%02x%s" % (sst, sd)
    ue = "imsi-" + imsi
    st, out = call("GET", "/api/subscriber/%s/%s" % (ue, plmn), token=token)
    # GET zwraca pusty szkielet z echem ueId także dla NIEistniejącego abonenta —
    # istnienie poznajemy po zapisanym kluczu permanentKey.
    try:
        pk = (json.loads(out).get("AuthenticationSubscription") or {}).get("permanentKey") or {}
    except ValueError:
        pk = {}
    if st == 200 and pk.get("permanentKeyValue"):
        print("[+] Abonent %s (PLMN %s) już istnieje." % (ue, plmn)); continue
    body = {
        "plmnID": plmn, "ueId": ue,
        "AuthenticationSubscription": {
            "authenticationManagementField": "8000", "authenticationMethod": "5G_AKA",
            "milenage": {"op": {"encryptionAlgorithm": 0, "encryptionKey": 0,
                                "opValue": op if optype == "OP" else ""}},
            "opc": {"encryptionAlgorithm": 0, "encryptionKey": 0,
                    "opcValue": op if optype != "OP" else ""},
            "permanentKey": {"encryptionAlgorithm": 0, "encryptionKey": 0, "permanentKeyValue": key},
            "sequenceNumber": "16f3b3f70fc2"},
        "AccessAndMobilitySubscriptionData": {
            "gpsis": ["msisdn-0900000000"],
            "nssai": {"defaultSingleNssais": [snssai], "singleNssais": []},
            "subscribedUeAmbr": {"downlink": "2 Gbps", "uplink": "1 Gbps"}},
        "SessionManagementSubscriptionData": [{
            "singleNssai": snssai,
            "dnnConfigurations": {dnn: {
                "pduSessionTypes": {"defaultSessionType": "IPV4", "allowedSessionTypes": ["IPV4"]},
                "sscModes": {"defaultSscMode": "SSC_MODE_1", "allowedSscModes": ["SSC_MODE_2", "SSC_MODE_3"]},
                "5gQosProfile": {"5qi": 9, "arp": {"priorityLevel": 8, "preemptCap": "", "preemptVuln": ""}, "priorityLevel": 8},
                "sessionAmbr": {"uplink": "200 Mbps", "downlink": "100 Mbps"}}}}],
        "SmfSelectionSubscriptionData": {"subscribedSnssaiInfos": {skey: {"dnnInfos": [{"dnn": dnn}]}}},
        "AmPolicyData": {"subscCats": ["free5gc"]},
        "SmPolicyData": {"smPolicySnssaiData": {skey: {"snssai": snssai, "smPolicyDnnData": {dnn: {"dnn": dnn}}}}},
        "FlowRules": []}
    st, out = call("POST", "/api/subscriber/%s/%s" % (ue, plmn), body, token)
    print(("[+] Dodano" if st in (200, 201) else "[x] HTTP %s przy" % st),
          "abonenta %s (PLMN %s, slice %s, dnn %s)" % (ue, plmn, skey, dnn))
    if st not in (200, 201):
        sys.exit(out[:300])
PY
}

stage_ran() {
	section "UERANSIM (gNB + UE)"
	local base="${SRC_DIR}/free5gc-k8s"
	if [ -d "${base}/ueransim/ueransim-gnb" ]; then
		# clusterIP jest niezmienialny: stara (nie-headless) usługa musi zniknąć przed apply.
		if [ "$(kubectl get svc -n "$NS" gnb-service -o jsonpath='{.spec.clusterIP}' 2>/dev/null)" ] \
			&& [ "$(kubectl get svc -n "$NS" gnb-service -o jsonpath='{.spec.clusterIP}')" != "None" ]; then
			log "gnb-service nie jest headless — usuwam przed apply."
			kubectl delete svc -n "$NS" gnb-service
		fi
		apply_k "${base}/ueransim/ueransim-gnb" || die "apply gNB nie powiodło się."
		kubectl rollout status -n "$NS" deploy/ueransim-gnb --timeout=300s || warn "gNB nie wstał w 300 s."
	else
		warn "Brak ueransim/ueransim-gnb — pomijam."
	fi
	# Poczekaj na NGAP w logach AMF przed UE (AMF loguje "Handle NG Setup request").
	log "Czekam na NGAP (AMF)..."
	local amf tries=24
	amf="$(nf_pod amf)"
	while [ "$tries" -gt 0 ] && [ -n "$amf" ]; do
		if kubectl logs -n "$NS" "$amf" 2>/dev/null | grep -qi 'NG Setup'; then
			ok "NGAP widoczny w logach AMF."
			break
		fi
		sleep 5; tries=$((tries-1))
	done
	if [ -d "${base}/ueransim/ueransim-ue" ]; then
		apply_k "${base}/ueransim/ueransim-ue" || die "apply UE nie powiodło się."
	else
		warn "Brak ueransim/ueransim-ue — pomijam."
	fi
	wait_running || true
}

stage_restart_ran() {
	# Po restarcie VM / UPF: free5GC v3.2.0 SMF nie odnawia sam asocjacji PFCP z nowym UPF,
	# a UE trzymają martwe sesje. Kolejność: AMF -> UPF -> SMF -> gNB -> UE.
	# AMF MUSI wejść do kolejki restartu: jeśli AMF przeżyje restart UPF/SMF, trzyma w
	# pamięci stary SmContextRef do poprzedniej (już martwej) instancji SMF. Nowa
	# rejestracja UE wtedy wisi w pętli "Cause_REL_DUE_TO_DUPLICATE_SESSION_ID" / SMF
	# "unexpected SEID response" / UE "SM forwarding failure PAYLOAD_NOT_FORWARDED" —
	# bez błędu na pierwszy rzut oka, ale bez sesji PDU (odtworzone 2026-12-09 po
	# multipass stop+snapshot+start; napraw: restart AMF, potem ponów całą kolejkę).
	section "RESTART PŁASZCZYZNY UŻYTKOWNIKA (AMF -> UPF -> SMF -> gNB -> UE)"
	local step
	for step in "free5gc-amf" "free5gc-upf free5gc-upf2" "free5gc-smf free5gc-smf2" "ueransim-gnb" "ueransim-ue1 ueransim-ue2"; do
		local d
		for d in $step; do kubectl rollout restart -n "$NS" "deploy/$d" >/dev/null; done
		for d in $step; do kubectl rollout status -n "$NS" "deploy/$d" --timeout=180s || warn "$d nie wstał"; done
		sleep 10
	done
	local ue; ue="$(ue_pod)"
	local tries=20
	until [ -n "$ue" ] && kubectl exec -n "$NS" "$ue" -- ip link show uesimtun0 >/dev/null 2>&1; do
		tries=$((tries-1)); [ "$tries" -gt 0 ] || { warn "UE nie ma uesimtun0."; return 1; }
		sleep 3; ue="$(ue_pod)"
	done
	ok "UE ma uesimtun0 ($ue)."
}

stage_verify() {
	section "WERYFIKACJA"
	kubectl get pods -n "$NS" -o wide
	local ue; ue="$(ue_pod)"
	if [ -n "$ue" ]; then
		log "Test E2E: ping z UE (wynik -> results/e2e-ping.txt)"
		mkdir -p "${REPO_ROOT}/results"
		# Nazwa interfejsu może się różnić; próbujemy uesimtun0.
		kubectl exec -n "$NS" "$ue" -- ping -I uesimtun0 -c 4 8.8.8.8 \
			2>&1 | tee "${REPO_ROOT}/results/e2e-ping.txt" \
			|| warn "Ping nie przeszedł — patrz CLAUDE.md sek. 3.1 (NAT hypervisora); test E2E może być wewnątrz klastra."
	else
		warn "Nie znaleziono poda UE."
	fi
	warn "Faza 1 gotowa — PRZYPOMNIENIE dla człowieka: zrób snapshot VM przed Fazą 3."
	warn "  multipass stop free5gc && multipass snapshot free5gc --name faza1-ok"
}

main() {
	mkdir -p "$SRC_DIR"
	local stage="${1:-all}"
	# kubectl instaluje dopiero etap cluster — nie wymagaj go przed nim.
	case "$stage" in
		-h|--help|cluster|all) ;;
		*) need_kubectl ;;
	esac
	case "$stage" in
		-h|--help) usage; exit 0 ;;
		cluster)    stage_cluster ;;
		npcheck)    stage_npcheck ;;
		pin-ip)     stage_pin_ip ;;
		restart-ran) stage_restart_ran ;;
		gtp5g)      stage_gtp5g ;;
		core)       stage_core ;;
		webui-fix)  fix_webui_selector ;;
		subscriber) stage_subscriber ;;
		ran)        stage_ran ;;
		verify)     stage_verify ;;
		all)
			stage_cluster
			stage_gtp5g
			stage_core
			stage_subscriber
			stage_ran
			stage_verify ;;
		*) usage; die "Nieznany etap: $stage" ;;
	esac
}

main "$@"
