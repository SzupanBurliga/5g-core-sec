# setup-notes — co zadziałało, wersje, problemy

Notatki techniczne dla drugiej osoby i następnej sesji. Kto skończy pierwszy,
dopisuje, co zadziałało, żeby druga osoba poszła szybciej.

## Wersje (uzupełnij po Fazie 0–1)

| Element | Wartość | Skąd |
| --- | --- | --- |
| OS VM | Ubuntu 22.04.5 LTS (stan 2026-12-09; patrz niżej uwaga o 5.15.0-204) | `lsb_release -a` |
| Jądro | 5.15.0-204-generic | `uname -r` |
| CNI podstawowe | Canal (Flannel sieć + Calico NetworkPolicy) — patch 5g-core-sec w testbed-automator | `ls /etc/cni/net.d/`, `kubectl get pods -n kube-system` |
| free5GC | v3.2.0 | niloysh/free5gc-k8s README |
| gtp5g | v0.8.2 (zbudowany pod 5.15.0-203; patrz niżej 5.15.0-204) | `bin/install-gtp5g.sh`, `lsmod` |
| Kubernetes | 1.28.x (testbed-automator, przypięty commit 628abb8) | `kubectl version` |
| UERANSIM | v3.2.6 | manifesty ueransim (`image: ghcr.io/niloysh/ueransim:v3.2.6`) |
| Zasoby VM | 4 vCPU, 11 GiB RAM (`free -h`), dysk patrz `multipass info` | `nproc`, `free -h`, `df -h /` |

## Decyzje projektowe (kod)

- **Wariant rdzenia:** plan B — niloysh/free5gc-k8s (free5GC v3.2.0), nie Helm 1B.
  Scenariusze i hardening są identyczne dla obu (testujemy warstwę k8s).
- **Etykiety/porty w skryptach i manifestach** wzięte z opisu manifestów niloysh:
  namespace `free5gc`; `app=free5gc`, `nf=amf|smf|upf|nrf|ausf|udm|udr|nssf|pcf`;
  SBI `8000`; MongoDB `27017`; WebUI NodePort `30505`. Zmienne w `scripts/lib.sh`
  (`NS`, `NF_LIST`, `SBI_PORT`, …) — jeśli realne nazwy się różnią, popraw tam.
- **Do zweryfikowania przy pierwszym uruchomieniu** (`kubectl get svc,secret -n free5gc`):
  - nazwa usługi MongoDB i etykieta (`app=mongodb`) w 02/06,
  - realna nazwa sekretu MongoDB w `06-secrets.yaml` (`resourceNames`),
  - czy usługi NF nazywają się dokładnie jak wartość `nf` (fallback na podIP jest w kodzie).

## Stawianie 2026-11-30 (VM Osoby A) — co nie działało w upstreamie i co zmieniono

Wszystko robi `scripts/setup.sh` automatycznie (apply_k, enable_upf_sysctl, fix_webui_selector).

| Problem | Objaw | Poprawka |
| --- | --- | --- |
| `bitnami/mongodb:4.4.4-debian-10-r0` usunięty z Docker Hub | mongodb-0 ImagePullBackOff (NotFound) | `bitnamilegacy/mongodb:4.4.4` (ta sama wersja) |
| `webui-service` selektor `app=free5gc`, pod WebUI bez własnej etykiety | NodePort 30505 trafia losowo w NF-y (connection refused) | etykieta `nf=webui` + zawężony selektor |
| WebUI v3.2.0 (webconsole v1.1.0): `/api/login` 403 dla admin/free5gc | brak tokenu | backend akceptuje nagłówek `Token: admin` bez JWT (frontend sprawdza hasło lokalnie) — **znalezisko bezpieczeństwa: każdy z dostępem do :30505 jest adminem** |
| Abonent: PLMN/slice na sztywno 20893/010203 | UE by się nie zarejestrował | parsowanie `ue*/ue1.yaml`: PLMN 00101, sst 1 / sd 000001 (ue2: 000002, dnn streaming) |
| Calico CNI ustawia w podach `ip_forward=0` (Flannel: dziedziczone 1 z hosta) | UE rejestruje się, PDU OK, ping 100% strat; UPF nie routuje upfgtp→eth0 (N6) | `securityContext.sysctls: net.ipv4.ip_forward=1` tylko w podach UPF + `allowedUnsafeSysctls` w kubelecie. Zweryfikowane: 0 → 100% strat, 1 → 0% strat |
| AMF loguje „Handle NG Setup request” | setup.sh nie wykrywał NGAP | grep `NG Setup` |

**Trade-off do Fazy 4:** `net.ipv4.ip_forward` to „unsafe sysctl” — PSA `baseline` go zabrania,
więc UPF i tak potrzebuje wyjątku (osobny namespace / poziom privileged). Wybrano sysctl per pod
zamiast globalnego `allow_ip_forwarding` w Calico, żeby forwarding miał tylko UPF i było to widoczne w specyfikacji.

### Niestabilność VM — ROZWIĄZANE: Multipass na sterowniku HCS

Rozwiązanie (2026-11-30): `multipass set local.driver=hcs` (działa na Windows 11 Home —
wystarcza Virtual Machine Platform, pełny Hyper-V niepotrzebny) i nowa VM z `vm/cloud-init.yaml`:
`multipass launch 22.04 --name free5gc --cpus 4 --memory 12G --disk 60G --cloud-init vm\cloud-init.yaml`.
Jądro 5.15.0-203-generic, gtp5g v0.8.2 buduje się. `setup.sh all` od zera do pinga UE bez
ręcznych poprawek. Stara VM (VirtualBox) zostaje nieosiągalna, dopóki sterownik to hcs.
**Druga osoba na Windows: od razu używaj sterownika HCS, nie VirtualBox.**

### Po restarcie VM (HCS) — dwie pułapki, obie obsłużone w setup.sh

1. **Zmiana IP z DHCP.** Default Switch dał po restarcie 10.97.0.37 zamiast 10.97.0.237;
   kubeadm przypiął API/etcd/certyfikaty do IP z instalacji → `kubectl`: „dial tcp
   10.97.0.237:6443: no route to host”. Etap `pin-ip` (wywoływany też w `cluster`):
   stały adres z `--advertise-address` na interfejsie dummy `k8s0` (systemd-networkd,
   `/etc/systemd/network/10-k8s0.*`) + `KUBELET_EXTRA_ARGS=--node-ip=...`.
2. **Nowe jądro po restarcie.** cloud-init (`package_upgrade: true`) zainstalował
   5.15.0-204, VM wstała na nim, a gtp5g był zbudowany pod 203 → UPF CrashLoop
   „open Gtp5g: open link: create: operation not supported”. Etap `gtp5g` blokuje teraz
   metapakiety jądra (`apt-mark hold linux-generic linux-image-generic linux-headers-generic`)
   i przebudowuje moduł, gdy brak go dla bieżącego jądra. Jądra NIE zmieniamy — dopasowujemy moduł.

Po restarcie / przywróceniu snapshotu (snapshot `faza1-ok` ma już zainstalowane jądro 204,
ale moduł tylko pod 203 — wymaga tej samej procedury):
```
./scripts/setup.sh pin-ip
./scripts/setup.sh gtp5g
./scripts/setup.sh restart-ran   # UPF -> SMF -> gNB -> UE
./scripts/setup.sh verify
```

Opis problemu na VirtualBox (dla porządku):

Multipass na tym hoście używa sterownika **VirtualBox**, a Windows ma włączony Hyper-V
(`HypervisorPresent=True`) → VirtualBox działa w trybie NEM na Hyper-V. Gość jest
okresowo wstrzymywany: w `dmesg` soft lockupy na `native_safe_halt` (CPU bezczynny)
i skoki zegara 85 s / 444 s / 287 s / 104 s (`clocksource: Long readout interval`).
Skutki: PLEG kubeleta nieaktywny 5 min → węzeł NotReady, containerd DeadlineExceeded,
gNB `Aborted (core dumped)`, UE „Signal lost” → ping przestaje działać. Host ma
40 GB RAM / 16 wątków, więc to nie brak zasobów. Ping E2E przeszedł (4/4, 0% strat,
~38 ms), dopóki VM nie została zamrożona.

## Znane punkty uwagi

- **CNI a NetworkPolicy:** testbed-automator (commit 628abb8) instaluje czysty
  Flannel, który NIE egzekwuje NetworkPolicy → S3 "po" nie pokazałoby różnicy.
  `setup.sh` (funkcja `patch_testbed_cni`) przed `install.sh` podmienia w nim
  `install-cni()` na **Canal** (Calico v3.28.2: Flannel v0.24.3 do sieci + Calico
  do polityk). podSubnet bez zmian (10.244.0.0/16 w kubeadm-config i w canal.yaml),
  Multus nadal jest meta-CNI nad Canalem. Wynik weryfikuje `setup.sh npcheck`
  → `results/np-enforcement-check.txt`.
- **Multus (N2/N3/N4):** NetworkPolicy nie obejmuje interfejsów macvlan/Multus.
  Opisane jako ograniczenie w S3 i `results/summary.md`. Nie obchodzimy go.
- **Jądro ≥ 6.2 a gtp5g v0.8.2:** nie zbuduje się. Wtedy nowszy gtp5g z
  github.com/free5gc/gtp5g i weryfikacja z UPF v3.2.0, albo zgłoszenie człowiekowi.
- **Secure Boot:** jeśli włączony, niepodpisany gtp5g zostanie odrzucony → człowiek.

## Trade-offy hardeningu (Faza 4, 2026-11-30)

Przebieg `scripts/harden.sh` krok po kroku, ping UE po każdym kroku (maks. 3 próby):

| Krok | Próby | Co się zepsuło | Poprawka |
| --- | --- | --- | --- |
| net (01+02) | 2 | restart wszystkich NF naraz: NF zarejestrowały się w starym NRF, nowy ich nie znał → `AMF can not select an AUSF by NRF` (nie polityka: AUSF bez błędów, discovery 200) | `harden.sh`: restart NRF najpierw, potem reszta (`restart_nfs_ordered`), po każdym kroku |
| 03 | 2 | próba 1 to błąd synchronizacji repo w VM (stary harden.sh bez kolejności NRF) | `git pull` + ponowienie (idempotentne) |
| 04 | 2 | NF jako UID 65534: `/free5gc/log` w obrazie to root:root 755 → logger nie startuje → panic nil pointer, CrashLoop | `emptyDir` (64Mi) na `/free5gc/log` + `fsGroup` w patch_04 |
| 05 | 2 | `ResourceQuota limits.cpu=8`, potem `requests.cpu=3`: przy rolling update (surge) `FailedCreate exceeded quota` | quota `limits.cpu=16`, `limits.memory=20Gi`, `requests.cpu=4` (= vCPU węzła), `requests.memory=6Gi` + LimitRange. Po zmianie quota w trakcie ReplicaSet czekał w backoff → jednorazowy `kubectl rollout restart` 5 deploymentów |
| 06 | 1 | — | enableServiceLinks=false; Role read-mongodb-secret bez obiektu Secret (Mongo bez auth) |

- **02-allow z realnych par:** generator `scripts/gen-np-allow.py`; macierz z conntrack na węźle
  podczas restart-ran + rejestracji UE, łańcuchów initContainer `nc -z $DEPENDENCIES` i callbacków SBI.
  MongoDB tylko z NRF/PCF/UDR/WebUI. WebUI tylko z NodePort (ipBlock bez 10.244.0.0/16), więc
  przejęty pod nie dosięgnie API z `Token: admin`. Restart NF pod politykami (polityki nie zrywają
  już nawiązanych połączeń, więc bez restartu test byłby fałszywie pozytywny).
- **Sondy kubelet (host→pod)** przechodzą mimo default-deny: Calico domyślnie przepuszcza ruch
  z hosta do lokalnych podów.
- **UPF a PodSecurity:** dry-run `enforce=baseline` odrzuca UPF (NET_ADMIN, sysctl ip_forward),
  gNB i oba UE (NET_ADMIN). PSA nie ma wyjątków per pod → w wspólnym namespace tylko
  `warn/audit=restricted`. securityContext (non-root, drop ALL, seccomp, no-new-privs) nałożony
  patchem na NF płaszczyzny sterowania; UPF/gNB/UE bez zmian. Docelowo: UPF+UERANSIM do osobnego
  namespace z `enforce=privileged`, rdzeń z `enforce=restricted`.
- **initContainery wait-*** nie dostały securityContext (ostrzeżenia PSA restricted) — krótkotrwałe
  `nc`/`curl`; do zrobienia w manifestach upstream.
- **UPF egress dowolny** (N6: wyjście UE do internetu przez eth0 poda).
- **Multus N2/N3/N4** omija NetworkPolicy — ograniczenie, nie obchodzimy.
- **06 / MongoDB bez auth:** brak Secret do zabezpieczenia; realny efekt 06 to brak RBAC do secrets
  + `enableServiceLinks=false`. Zalecenie: auth w MongoDB + URI w Secret montowanym jako plik.

## restart-ran: AMF musi być w kolejce restartu (2026-12-09)

Po `multipass stop free5gc && multipass snapshot ... && multipass start free5gc` (IP się
zmienia → `pin-ip` wymagany) kolejka `UPF -> SMF -> gNB -> UE` z `setup.sh restart-ran`
nie wystarczała: AMF przeżywał restart UPF/SMF i trzymał w pamięci stary `SmContextRef`
do już martwej instancji SMF. Nowa rejestracja UE wisiała bez błędu NGAP: UE dostawał
RRC/NAS OK, ale PDU Session Establishment kończyło się pętlą:
- UE: `SM forwarding failure for message type[193] with cause[PAYLOAD_NOT_FORWARDED]`
- SMF: `Cause_REL_DUE_TO_DUPLICATE_SESSION_ID` → `PFCP Session Deletion` →
  `received unexpected SEID response ... SEID:0, expected: 1` → HTTP 500 na
  `/nsmf-pdusession/.../modify`, w kółko.
Naprawa: `kubectl rollout restart deploy/free5gc-amf`, potem ponowić całą kolejkę
UPF→SMF→gNB→UE. Poprawka trwała w `scripts/setup.sh` (`stage_restart_ran`): AMF jest
teraz pierwszym krokiem kolejki, nie tylko UPF/SMF/gNB/UE. Zweryfikowane: po poprawce
`restart-ran` jednym przebiegiem → UE ma `uesimtun0`, ping 0% strat ~35 ms.

## Łatki testbed-automator (jeśli Ubuntu 24.04)

Skopiuj repo do `~/src/testbed-automator`, zmiany rób tam, opisz każdą tutaj:
co się wysypało, co zmieniłeś, dlaczego (PEP 668 / klucze apt signed-by /
containerd SystemdCgroup / moduły jądra / wersja k8s w pkgs.k8s.io).

- 2026-11-30 (Ubuntu 22.04, nie 24.04): łatka CNI Flannel → Canal, opis wyżej
  w "Znane punkty uwagi". Robiona automatycznie przez `setup.sh`, idempotentna
  (znacznik `PATCH 5g-core-sec` w install.sh). testbed-automator przypięty do 628abb8.

## 07/MongoDB auth: dwie awarie znalezione na żywym klastrze (2026-12-09)

Pierwsze wdrożenie hardeningu 07 (uwierzytelnianie MongoDB) na żywym klastrze
ujawniło dwie niezależne, poważne usterki — obie teraz naprawione w
`scripts/harden.sh`, opisane tu dla przejrzystości (CLAUDE.md: "coś w tym pliku
jest sprzeczne z tym, co widzisz w systemie" — to dotyczyło nie CLAUDE.md, ale
własnych założeń co do działania `kubectl`, więc notatka tutaj):

**A. `kubectl apply/replace -f <manifest.yaml>` na tej konkretnej VM (kubectl
1.28.15, apiserver 1.28.15, etcd 3.5.15) bywa PRZYJMOWANE bez błędu
("created"/"configured"/"serverside-applied", exit 0), ale NIE trafia do etcd.**
Potwierdzone bezpośrednim `etcdctl get` tuż po "sukcesie" — klucz naprawdę nie
istniał. Reprodukowalne wielokrotnie, z różnymi nazwami configmap (w tym
zupełnie nowymi, nigdy wcześniej nie użytymi), więc to NIE problem konkretnej
nazwy/historii obiektu. `kubectl get --raw` (obchodzi watch-cache) dawał ten
sam wynik; restart apiservera (`kubectl delete pod` i, gdy to nie pomogło,
`kill` prawdziwego procesu PID na VM) NIE pomógł — awaria przeżyła oba. etcd
sam był zdrowy przez cały czas (`etcdctl endpoint health`, `endpoint status`:
brak alarmów, RAFT index = applied index, bez laga). Brak webhooków
(`kubectl get validating/mutatingwebhookconfigurations` — puste), brak
błędów w logach apiservera/etcd dla tych zapisów. `kubectl get -o
jsonpath='{.data.key\.yaml}'` (escaped dot) był RÓWNIE niewiarygodny w tej
samej sesji: raz zwracał treść, raz puste bez błędu — najpewniej warstwy
cytowania bash (Bash tool → git-bash/PowerShell → `multipass exec` →
zdalny `bash -c`) gubiły/duplikowały backslash niedeterministycznie.
**Przyczyna pozostaje niewyjaśniona** — nie jest to webhook, ResourceQuota,
alarm etcd (NOSPACE/COMPACT), replika apiservera (jest jedna) ani watch-cache
(raw/restart nie pomagały). Potraktowane jako cecha tego konkretnego wdrożenia
na tej VM, nie debugowane głębiej z powodu czasu.
**Działa niezmiennie:** `kubectl create configmap --from-file=<plik>` (budowa
obiektu po stronie klienta, nie parsowanie manifestu `-f` przez serwer) +
dla już-istniejącego obiektu `kubectl delete` → `kubectl create -f
<dry-run JSON>` (NIGDY `apply`/`replace` na obiekt tej nazwy, który już
istnieje) + `jq -r '.data[$k]'` do odczytu pola `.data` (NIE jsonpath).
Potwierdzone wielokrotnie, zero niespójności. `scripts/harden.sh` (`patch_07`/
`unpatch_07`) używa teraz wyłącznie tej metody.

**B. Connection string Mongo bez `authSource` łączy się jako auth przeciw
bazie `admin`** (domyślne zachowanie Go mongo-driver, którego używają
NRF/UDR/PCF), a `free5gc_app` istnieje tylko w bazie `free5gc` → `SCRAM-SHA-1
AuthenticationFailed` dla każdego żądania. Naprawa: dopisać `/?authSource=
free5gc` do URI — **slash przed `?` jest wymagany** nawet bez nazwy bazy w
ścieżce (bez niego: `error parsing uri: must have a / before the query ?`,
NRF nie wstawał, CrashLoopBackOff). Zweryfikowane bezpośrednio `mongo --eval`
z tym URI przed wpisaniem do configmap.

Po obu poprawkach: NRF/UDR/PCF rejestrują się poprawnie (HTTP 201 w logach
NRF), AMF tworzy PDU session, `restart-ran` + ping UE = 0% strat (~35-43 ms).
Przy restarcie WSZYSTKICH NF na raz (9 deploymentów jednocześnie) na tym
węźle (4 vCPU) obserwowano wtórny efekt: CPU requests chwilowo ~95-100%,
CoreDNS i NetworkPolicy-programming (Canal/Felix) stawały się na kilka minut
niewiarygodne (np. `nc -z amf-namf 8000` z już-stabilnego poda timeoutował) —
rozwiązanie: restartować deploymenty NF **pojedynczo/w małych grupach**, nie
wszystkie naraz, zwłaszcza po stanie z podwyższonym zużyciem CPU.

## Kampanie powtórzeń 2026-12-09/10: wyniki, anomalie, niepewności

Metodyka: `scripts/campaign.sh <stan> --yes [--only ping|iperf|s6|s9]` (ping 10x20 pkt, iperf3 UL/DL
10x10 s, S6/S9 5x90 s, każdy przebieg osobno w `results/<stan>/runs/`, przed serią 1 warmup),
`scripts/repeat_binary.sh <stan>` (S1-S5, S7, S8, X3 po 3x), `scripts/reg_baseline.sh` (kontrola
rejestracji UE bez obciążenia), `scripts/stats.py` (mediana [min-max], n; różnicę ogłaszamy tylko
przy rozłącznych zakresach). Przebiegi unieważnione zostają na dysku w podkatalogach
`runs/invalid_*`, `runs/iperf_attempt*`, `runs/s9_attempt1_*` (nic nie nadpisywano).

**Awaria hosta (Multipass, 2026-12-10).** Usługa Windows `Multipass` padała zaraz po starcie: próba
wznowienia VM z `SavedState.vmrs` kończyła się HCS `0x80048015` (daemon umierał, klient: "cannot
connect to the multipass socket"). Naprawa: zapis stanu przeniesiony do
`C:\ProgramData\Multipass\backup-resume-fail\`, `state` w `multipassd-vm-instances.json` 4 -> 1
(kopia `.orig` obok), zimny start. Profilaktyka: `multipass stop free5gc` przed wyłączeniem laptopa.

**Anomalia S6 run 1 (100% strat, "Radio link failure" przed obciążeniem).** Powtórzyła się w obu stanach:
4 z 4 przebiegów S6 run 1 wykonanych BEZPOŚREDNIO po serii iperf3 (przed: 3 próby, po: 1) miało 100% strat od
pierwszego pakietu; łącze wracało dopiero po `restart-ran`. Ten sam przebieg wykonany osobno (bez poprzedzającej
serii iperf3) dał 0% strat w obu stanach (n=2). Wniosek: **przyczyną nie jest obciążenie SMF ani hardening**
(łącze było martwe, zanim ruszył stress), skorelowana jest z poprzedzającą serią iperf3, w której klienty są
ubijane przez `timeout` po zawieszeniu. **Mechanizm niepotwierdzony** (n=4 po zawieszonym iperf3, n=2 bez).
Przebiegi z martwym łączem zarchiwizowane w `runs/invalid_link_down_*`; w statystykach S6: n=5 w obu stanach.

**"Max RTT 1.9 s po hardeningu".** Nie powtórzyło się: w S6+S9 po hardeningu (n=10 ważnych + 5 zarchiwizowanych) maks. RTT
to 317 ms, przed hardeningiem 126 ms; pojedyncze skoki (200-317 ms) występują w obu stanach. 1.9 s: **niepotwierdzone**.

**iperf3: zawieszanie strumienia.** Serwer iperf3 (jeden pod) potrafi zawiesić się na strumieniu 0 bit/s i blokuje
kolejne klienty (puste przebiegi). Poprawka w `campaign.sh`: świeży pod serwera przed każdym przebiegiem + `timeout 40`.
Wynik: po hardeningu 10/10 poprawnych (UL 103.3 [98.9-107.5], DL 104.6 [103.6-105.2] Mbit/s), przed hardeningiem
tylko UL n=2, DL n=1 poprawnych na 10 (trzy niezależne serie, zawsze zawieszenie od 2.-3. przebiegu).
**Przyczyna nieustalona**, więc porównanie przepustowości przed/po jest NIEWIARYGODNE i nie ogłaszamy różnicy
(stats.py oznacza to wprost). Pojedyncze przebiegi z 2026-11-30: przed UL 128.7 / DL 103.6, po UL 106.6 / DL 105.0 Mbit/s.

**S9, błąd pomiaru "nowej rejestracji" (naprawiony).** Pierwsza wersja mierzyła stary pod `ue2` (jeszcze z
`uesimtun0`), stąd "0 s, TAK" w 8/10 przebiegów. Teraz skrypt czeka na NOWY pod; stare pliki w
`runs/s9_attempt1_invalid_registration_measure/`. Wynik (n=5/stan): czas rejestracji dwumodalny, 3-4 s albo 33-34 s,
identycznie jak bez obciążenia (`reg_baseline`: przed 3-33 s, po 2-34 s) — DoS AMF przy limicie 250m/512Mi nie
jest rozróżnialny od braku ataku. Sukces rejestracji 5/5 w obu stanach. Werdykt S9 niestabilny przez 1 zgubiony ping
(BLOCKED 4/5 przed i po). Skąd 33 s (prawdopodobnie timer ponowienia w UERANSIM/AMF): niezbadane.

**07 po rollbacku (naprawiony błąd skryptu).** Ponowne `harden.sh` generowało nowe losowe hasła, a użytkownicy
Mongo z poprzedniego wdrożenia zostawali w wolumenie ("już istnieje") -> logowanie `free5gc_app` nie działało i
07 samo się cofało. Teraz istniejącym użytkownikom ustawiane jest nowe hasło (`changeUserPassword`).

**07 a wymaganie "URI w NF bez hasła w env".** free5GC czyta URI Mongo z pliku YAML (configmap), nie ze zmiennej
środowiskowej, więc hasło leży w configmapie NF używających bazy (UDR/NRF/PCF), a Secret `mongodb-cred` służy do
jego wytworzenia i weryfikacji. S4 po hardeningu: nadal POSSIBLE. Pełne rozwiązanie wymaga generowania configmapy
z Secretu (initContainer/CSI), poza zakresem.

**Krok 08.** Nie migrowaliśmy działającego UPF/gNB/UE (ryzyko opisane w nagłówku
`manifests/hardening/08-upf-uransim-ns.yaml`). Wykonano sondę `scripts/step08_probe.sh`
(`results/after/step08_psa_probe.txt`): pod o profilu UPF (NET_ADMIN, sysctl ip_forward) jest PRZYJĘTY w
`free5gc-dataplane` (enforce=privileged) i ODRZUCONY w ns z `enforce=baseline` (server-side dry-run). Rdzeń zostaje w
`free5gc` z `warn/audit=restricted` bez enforce. 1 próba, bez rollbacku (nic nie zmieniono poza pustym namespace).

**CVE (S5).** Jedna liczba w summary: 36 = suma CVE CRITICAL po 3 obrazach (ta sama CVE w dwóch obrazach liczona
dwa razy); 31 = unikalne identyfikatory CVE. `scripts/make_charts.py` nie istnieje, wykresów nie generowano.
