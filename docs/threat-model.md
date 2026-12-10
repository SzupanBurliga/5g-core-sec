# Model zagrożeń — free5GC na Kubernetes

Model napastnika (CLAUDE.md §1): atakujący przejął **jeden** pod CNF (np. przez lukę
w aplikacji lub w zależności obrazu). Wszystkie scenariusze symulują to przez
`kubectl exec`/`kubectl debug` do wnętrza istniejącego poda — nie atakujemy klastra
z zewnątrz i nie zakładamy dostępu do węzła ani do `kubectl` spoza poda, poza S2
(token ServiceAccount — to jest właśnie to, co pod ma "za darmo").

Kolumny: **Cel w rdzeniu** — który komponent jest punktem wejścia/celem; **Scenariusz**
— skrypt dowodowy; **Co daje atakującemu w 5G** — konsekwencja w domenie telco, nie
tylko k8s; **Co ryzykujemy bez zabezpieczenia** — najgorszy realistyczny skutek;
**Mechanizm k8s** — co go zamyka; **Stan** — `ZMIERZONE` (ma plik dowodowy w
`results/`) albo `WNIOSEK` (ocena architektoniczna, np. ograniczenie Multus, którego
nie obchodzimy); **Ryzyko** — 1 (niskie) – 3 (wysokie), subiektywna ocena zespołu do
dyskusji na prezentacji, nie formalny CVSS.

| Cel w rdzeniu | Scenariusz | Co daje atakującemu w 5G | Co ryzykujemy bez zabezpieczenia | Mechanizm k8s | Stan | Ryzyko |
| --- | --- | --- | --- | --- | --- | --- |
| Dowolna CNF (kontener) | S1 — eskalacja z poda | Punkt startowy do ruchu lateralnego / ucieczki z kontenera | Root w kontenerze na hoście współdzielącym jądro z innymi CNF -> potencjalny dostęp do runtime/hosta | securityContext (non-root, drop ALL, no-new-privs, seccomp) — 04 | ZMIERZONE | 3 |
| Dowolna CNF (SA token) | S2 — token SA do API | Dostęp do API k8s jako "legalny" klient -> odczyt/modyfikacja całego rdzenia jako obiektów k8s | Odczyt wszystkich secretów/podów w namespace, ewentualnie szerzej | SA per NF + `automountServiceAccountToken: false` — 03 | ZMIERZONE | 3 |
| Wszystkie NF (sieć) | S3 — ruch wschód-zachód | Przejęta CNF jako przyczółek do ataku na AMF/SMF/UDM/... i MongoDB bezpośrednio po SBI | Jedna dziurawa CNF = dostęp do WSZYSTKICH innych NF i bazy abonentów | NetworkPolicy default-deny + allow (01, 02) | ZMIERZONE | 3 |
| UDR / MongoDB | S4 — odczyt secrets | URI/hasło do bazy abonentów -> pełny dostęp do S8 niezależnie od sieci | Poświadczenia bazy w env/plikach konfiguracyjnych każdego poda, który je ma | enableServiceLinks:false, RBAC do secrets (06); auth w Mongo (07) | ZMIERZONE (po 07: POSSIBLE nadal — URI z hasłem leży w configmapie NF, które go używają (UDR/NRF/PCF), bo free5GC czyta URI z YAML; to słabsze niż "hasło tylko w Secret-pliku", patrz setup-notes) | 2 |
| Obrazy kontenerów | S5 — łańcuch dostaw | RCE przez znaną CVE w zależności obrazu NF -> przejęcie kontenera bez 0-day | Stare obrazy base (np. v3.2.0) z dziesiątkami CVE CRITICAL/HIGH nigdy nieaktualizowanych | poza k8s: polityka aktualizacji obrazów / skan w CI (Trivy) | ZMIERZONE | 2 |
| SMF (zasoby) | S6 — wyczerpanie zasobów | Odcięcie nowych sesji PDU (brak nowych połączeń danych) przy przeciążeniu SMF | Jedna przejęta/zepsuta CNF zjadająca CPU/RAM węzła -> DoS dla reszty rdzenia | LimitRange + ResourceQuota + requests/limits (05) | ZMIERZONE (n=5 w obu stanach: BLOCKED 5/5 przed i po; 0% strat pinga UE, 0 restartów; SMF miał limit 250m/512Mi już przed hardeningiem, więc 05 nie zmienia wyniku — chroni limit upstream) | 2 |
| NRF | S7 — zatrucie NRF | Fałszywy wpis w discovery -> inna NF (np. AMF szukająca UDM) kierowana do atakującego (MITM na SBI, przechwycenie/modyfikacja komunikacji sterowania) | NRF bez OAuth2 przyjmuje rejestrację/discovery od każdego, kto ma sieciowy dostęp do portu 8000 | brak w 01-06 (poza zakresem NetworkPolicy/RBAC namespace'u); poprawka: OAuth2 w konfiguracji free5GC NRF (poza tym projektem — zmiana w kodzie/configu NF, nie w k8s) | ZMIERZONE | 3 |
| MongoDB (dane abonentów) | S8 — dane abonentów | Odczyt K/OPc wszystkich abonentów -> klonowanie SIM/USIM, podsłuch i podszywanie się pod abonenta w sieci operatora | Baza bez uwierzytelniania, osiągalna z każdej CNF, która dosięgnie portu 27017 | Uwierzytelnianie MongoDB + Secret (07); S3/NetworkPolicy ogranicza KTO dosięgnie portu | ZMIERZONE | 3 |
| AMF (zasoby) | S9 — DoS płaszczyzny sterowania | Zablokowanie rejestracji/mobilności WSZYSTKICH UE w sieci (AMF to jedyny punkt NGAP) — poważniejsze niż S6, bo dotyka całej populacji abonentów, nie tylko nowych sesji danych | Przejęta/zepsuta AMF zjadająca zasoby węzła -> odcięcie sygnalizacji 5G dla całej obsługiwanej populacji | LimitRange + ResourceQuota + requests/limits (05) — ten sam mechanizm jak S6, ale skutek dotyczy całej płaszczyzny sterowania, nie jednej funkcji | ZMIERZONE (n=5: BLOCKED 4/5 przed i 4/5 po; jedyne POSSIBLE to 1 zgubiony pakiet z 90 w pingu — szum; nowa rejestracja UE w trakcie DoS udaje się 5/5 w obu stanach, czas 3-4 s lub 33 s — identycznie jak BEZ obciążenia (kontrola reg_baseline: 2-6 s lub 33-34 s), więc DoS AMF przy limicie 250m nie jest rozróżnialny od braku ataku) | 2 |
| Multus (N2/N3/N4) | S10 — Multus a NetworkPolicy | Ruch PFCP/NGAP/GTP-U na sieciach Multus niewidoczny dla polityk namespace'u -> hardening 01-02/07 nie chroni tych interfejsów w ogóle | SMF/UPF/gNB komunikują się przez interfejsy POZA Calico; przejęta CNF z dostępem do takiego interfejsu nie podlega żadnej NetworkPolicy k8s | brak — ograniczenie architektoniczne CNI (Calico operuje tylko na eth0/sieci podów); osobne polityki na poziomie OVS/VLAN po stronie Multus, poza zakresem tego projektu | WNIOSEK + ZMIERZONE (trasa) | 2 |
| WebUI | X3 — "Token: admin" | Pełny dostęp administracyjny (CRUD abonentów, K/OPc) bez logowania -> to samo co S8, ale przez wygodne REST API | webconsole v1.1.0 (free5GC v3.2.0) przyjmuje nagłówek `Token: admin` jako pełne uwierzytelnienie | NetworkPolicy: WebUI tylko z NodePort, nie z sieci podów (02) | ZMIERZONE | 3 |
| Węzeł / control plane | X2 — kube-bench CIS | Słaba konfiguracja kubelet/etcd/API server -> eskalacja POZA namespace free5gc, dotyka też innych projektów na tym węźle | Klaster single-node bez przeglądu CIS -> otwarte wektory niezależne od hardeningu namespace'u | poza zakresem 01-08 (wymaga zmian na poziomie klastra/kubeadm) | ZMIERZONE | 1 |

## Rozdzielenie pomiaru od wniosku architektonicznego

- **ZMIERZONE** = ma plik dowodowy w `results/before/` i `results/after/` (oraz,
  dla metryk liczbowych, serię w `results/*/runs/` + `scripts/stats.py`). Werdykt
  POSSIBLE/BLOCKED potwierdzony co najmniej 3x w tym samym stanie (patrz
  `results/summary.md`, kolumna "stabilność" jeśli wynik się różnił między
  przebiegami).
- **WNIOSEK** = ocena wynikająca z architektury CNI/Multus (S10), potwierdzona
  TYLKO wyborem trasy w jądrze (`ip route get`), nie aktywnym atakiem — zgodnie z
  CLAUDE.md ("udokumentuj jako ograniczenie, nie próbuj obchodzić").
- Ryzyko 1-3 to ocena zespołu do obrony na prezentacji (impact × realizm w tym
  wdrożeniu), nie formalny CVSS — tak zaznaczono, żeby nie sugerować fałszywej
  precyzji.

## Najważniejszy wniosek całego projektu

Hardening namespace'u (01-07) zamyka dużą część dróg ataku wewnątrz
`free5gc`: zmierzona zmiana PODATNE -> OK dla S2 (token SA), S8 (dane abonentów po auth Mongo) i X3 (WebUI),
częściowa dla S3 (ruch E-W: 81 par -> 37 dozwolonych, MongoDB tylko z NRF/PCF/UDR) i S1 (NF sterowania non-root; UPF nadal root).
BEZ rozróżnialnej zmiany: S6 i S9 (limity zasobów istniały już przed hardeningiem; DoS wyczerpaniem CPU
był BLOCKED w obu stanach), S4 (URI z hasłem nadal czytelne w configmapie NF), S5 (obrazy). **Nie zamyka** dwóch klas problemów:
1. **Ruchu poza siecią podów** (S10: N2/N3/N4 przez Multus) — wymaga kontroli na
   poziomie OVS/Multus/VLAN, nie NetworkPolicy namespace'u.
2. **Logiki samych NF free5GC** (S7: NRF bez OAuth2) — wymaga zmiany konfiguracji/
   kodu NF, nie obiektu k8s.

Teza projektu (CLAUDE.md §1) się potwierdza częściowo: standardowe mechanizmy k8s
zamykają większość dróg ataku **wewnątrz granic, które k8s kontroluje** (namespace,
sieć podów, API, zasoby) — ale 5G Core ma dwie klasy powierzchni ataku, które z
definicji leżą POZA tą granicą (Multus, logika SBI/NRF), i tam potrzebna jest
kontrola inna niż k8s-natywna.
