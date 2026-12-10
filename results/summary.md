# Podsumowanie przed/po — bezpieczeństwo CNF free5GC

Wygenerowano: 2026-12-10T16:54:58+01:00 przez `scripts/summary.sh`.
'**PODATNE**' = co najmniej jedna linia werdyktu POSSIBLE; 'OK' = same BLOCKED.
W nawiasie liczba linii werdyktów P=POSSIBLE / B=BLOCKED w pliku dowodowym.

| Scenariusz | Przed | Po | Mechanizm | Wpływ na 5GC | Plik z dowodem |
| --- | --- | --- | --- | --- | --- |
| S1 — eskalacja z poda | **PODATNE** (P=2 B=4) | **PODATNE** (P=1 B=4) | securityContext non-root/drop ALL/seccomp (04) | Przejęty kontener root -> potencjalna ucieczka do hosta/innych CNF na węźle | `results/*/s1_privesc.txt` |
| S2 — token SA do API | OK (P=0 B=4) | OK (P=0 B=1) | SA per NF + automountServiceAccountToken:false (03) | Token SA -> odczyt/zmiana obiektów k8s (pody, secrety) całego rdzenia | `results/*/s2_sa_token.txt` |
| S3 — ruch między CNF | **PODATNE** (P=2 B=0) | **PODATNE** (P=1 B=1) | NetworkPolicy default-deny + allow (01,02) | Przejęta CNF atakuje bezpośrednio inne NF i MongoDB (ruch wschód-zachód) | `results/*/s3_east_west.txt` |
| S4 — odczyt secrets | **PODATNE** (P=2 B=1) | **PODATNE** (P=2 B=1) | enableServiceLinks:false, RBAC secrets (06); Mongo bez auth | Wyciek URI/hasła MongoDB -> dostęp do całej bazy abonentów | `results/*/s4_secrets.txt` |
| S5 — łańcuch dostaw | **PODATNE** (P=1 B=0) | **PODATNE** (P=1 B=0) | poza k8s: aktualizacja obrazów / skan w CI | CVE w obrazach NF -> potencjalny RCE w płaszczyźnie sterowania/danych | `results/*/s5_supply_chain.txt` |
| S6 — wyczerpanie zasobów (SMF, n=5) | BLOCKED 5/5, POSSIBLE 0/5 | BLOCKED 5/5, POSSIBLE 0/5 | limity kontenera + LimitRange/ResourceQuota (05) | Przeciążenie SMF -> utrata nowych sesji PDU dla całej sieci | `results/*/runs/s6_*.txt` |
| S7 — zatrucie NRF | **PODATNE** (P=2 B=0) | **PODATNE** (P=2 B=0) | brak w 01-06; poza k8s: OAuth2 NRF (free5GC Config) | Fałszywy profil NF w discovery -> MITM/DoS logiczny (AMF kieruje ruch SBI do atakującego) | `results/*/s7_nrf_poisoning.txt` |
| S8 — dane abonentów (Mongo) | **PODATNE** (P=2 B=0) | OK (P=0 B=1) | uwierzytelnianie MongoDB + Secret jako plik (07) | Odczyt K/OPc wszystkich abonentów -> klonowanie tożsamości w sieci | `results/*/s8_subscriber_data.txt` |
| S9 — DoS płaszczyzny sterowania (AMF, n=5) | BLOCKED 4/5, POSSIBLE 1/5 | BLOCKED 4/5, POSSIBLE 1/5 | limity kontenera + LimitRange/ResourceQuota (05) | Przeciążenie AMF -> blokada rejestracji/mobilności WSZYSTKICH UE w sieci | `results/*/runs/s9_*.txt` |
| S10 — Multus N4 a NetworkPolicy | **PODATNE** (P=1 B=0) | **PODATNE** (P=1 B=0) | ograniczenie architektoniczne (Multus poza Calico) | Ruch PFCP (N4) niewidoczny dla NetworkPolicy -> hardening namespace'u nie chroni N2/N3/N4 | `results/*/s10_multus_reach.txt` |
| X1 — Trivy CRIT/HIGH | **PODATNE** (P=1 B=0) | **PODATNE** (P=1 B=0) | poza k8s (obrazy) | Patrz S5 | `results/*/extra/trivy.txt` |
| X2 — kube-bench CIS | **PODATNE** (P=1 B=0) | **PODATNE** (P=1 B=0) | poza zakresem 01-06 (węzeł/control plane) | Słaba konfiguracja control plane -> ryzyko eskalacji poza namespace free5gc | `results/*/extra/kube-bench-summary.txt` |
| X3 — WebUI 'Token: admin' | **PODATNE** (P=1 B=0) | OK (P=0 B=1) | NetworkPolicy: WebUI tylko z NodePort (02) | Pełny dostęp administracyjny do danych abonentów bez logowania | `results/*/extra/webui-admin-token.txt` |

## Metryki przed/po

| Metryka | Przed | Po |
| --- | --- | --- |
| S1: NF z uid=0 (pody AMF+UPF) | 2 | 1 |
| S2: token SA zamontowany w podzie | 1 | 0 |
| S3: komórki macierzy E-W | OK=73 REF=8 BLK=0 | OK=37 REF=0 BLK=44 |
| S3: MongoDB z NF, które jej nie używają | POSSIBLE: z amf smf upf ausf udm nssf | BLOCKED: tylko NRF/PCF/UDR |
| S5: unikalne CVE CRITICAL | 36 (suma po obrazach) / 31 unikalnych | 36 (suma po obrazach) / 31 unikalnych |
| X2: kube-bench PASS/FAIL | 70 PASS 12 FAIL  | 70 PASS 12 FAIL  |
| S8: liczba abonentów widoczna z AMF | AUTH_COUNT=2 |  |

**Definicja CVE:** 'suma po obrazach' = CVE CRITICAL liczone osobno w każdym z 3 obrazów
(ta sama CVE w dwóch obrazach liczy się 2x); 'unikalne' = liczba różnych identyfikatorów CVE.

## Pomiary powtarzane (mediana [min-max], n) — `scripts/stats.py`

Różnicę ogłaszamy tylko, gdy zakresy min-max NIE nakładają się; inaczej: brak rozróżnialnej różnicy.
Przebieg rozgrzewkowy (`*_warmup.txt`) jest zapisany osobno i odrzucony z obliczeń.

| Metryka | Przed (mediana [min-max], n) | Po (mediana [min-max], n) | Wniosek |
| --- | --- | --- | --- |
| ping_rtt_avg_ms | 39.189 [36.601-41.168] ms, n=10 | 42.659 [34.565-54.213] ms, n=10 | brak rozróżnialnej różnicy (zakresy min-max nakładają się) |
| ping_loss_pct | 0.0 [0.0-0.0] %, n=10 | 0.0 [0.0-5.0] %, n=10 | brak rozróżnialnej różnicy (zakresy min-max nakładają się) |
| iperf_ul_mbps | 60.457 [60.425-60.488] Mbit/s, n=2 (+8 nieudanych) | 103.316 [98.926-107.512] Mbit/s, n=10 | porównanie NIEWIARYGODNE: przebiegi zakończone błędem (zawieszenie iperf3), liczą się osobno |
| iperf_dl_mbps | 79.893 [79.893-79.893] Mbit/s, n=1 (+9 nieudanych) | 104.585 [103.588-105.165] Mbit/s, n=10 | porównanie NIEWIARYGODNE: przebiegi zakończone błędem (zawieszenie iperf3), liczą się osobno |
| s6_ue_loss_pct | 0.0 [0.0-0.0] %, n=5 | 0.0 [0.0-0.0] %, n=5 | brak rozróżnialnej różnicy (zakresy min-max nakładają się) |
| s6_ue_rtt_max_ms | 57.68 [47.098-125.726] ms, n=5 | 106.402 [49.152-317.179] ms, n=5 | brak rozróżnialnej różnicy (zakresy min-max nakładają się) |
| s9_ue_loss_pct | 0.0 [0.0-1.111] %, n=5 | 0.0 [0.0-1.111] %, n=5 | brak rozróżnialnej różnicy (zakresy min-max nakładają się) |
| s9_ue_rtt_max_ms | 55.022 [47.947-98.482] ms, n=5 | 52.011 [44.438-200.872] ms, n=5 | brak rozróżnialnej różnicy (zakresy min-max nakładają się) |
| s9_new_reg_time_s | 33.0 [4.0-33.0] s, n=5 | 33.0 [3.0-34.0] s, n=5 | brak rozróżnialnej różnicy (zakresy min-max nakładają się) |
| reg_baseline_time_s | 6.0 [3.0-33.0] s, n=5 | 34.0 [2.0-34.0] s, n=5 | brak rozróżnialnej różnicy (zakresy min-max nakładają się) |

## Stabilność werdyktów binarnych (3 przebiegi na stan) — `scripts/check_stability.sh`

| Test | Przed (1,2,3) | Przed stabilny? | Po (1,2,3) | Po stabilny? |
| --- | --- | --- | --- | --- |
| s1 | BLOCKED,POSSIBLE;BLOCKED,POSSIBLE;BLOCKED,POSSIBLE | TAK | BLOCKED,POSSIBLE;BLOCKED,POSSIBLE;BLOCKED,POSSIBLE | TAK |
| s2 | BLOCKED,POSSIBLE;BLOCKED,POSSIBLE;BLOCKED,POSSIBLE | TAK | BLOCKED;BLOCKED;BLOCKED | TAK |
| s3 | POSSIBLE;POSSIBLE;POSSIBLE | TAK | BLOCKED,POSSIBLE;BLOCKED,POSSIBLE;BLOCKED,POSSIBLE | TAK |
| s4 | BLOCKED,POSSIBLE;BLOCKED,POSSIBLE;BLOCKED,POSSIBLE | TAK | BLOCKED,POSSIBLE;BLOCKED,POSSIBLE;BLOCKED,POSSIBLE | TAK |
| s5 | POSSIBLE;POSSIBLE;POSSIBLE | TAK | POSSIBLE;POSSIBLE;POSSIBLE | TAK |
| s7 | POSSIBLE;POSSIBLE;POSSIBLE | TAK | POSSIBLE;POSSIBLE;POSSIBLE | TAK |
| s8 | POSSIBLE;POSSIBLE;POSSIBLE | TAK | BLOCKED;BLOCKED;BLOCKED | TAK |
| x3 | POSSIBLE;POSSIBLE;POSSIBLE | TAK | BLOCKED;BLOCKED;BLOCKED | TAK |

## Macierz połączeń S3 (wschód-zachód)

OK = połączenie nawiązane, REF = port zamknięty, ale pakiet doszedł (brak izolacji), BLK = zablokowane.

### Przed
```
SRC\DST nrf     amf     smf     upf     ausf    udm     udr     nssf    pcf     mongo   
nrf     -       OK      OK      REF     OK      OK      OK      OK      OK      OK      
amf     OK      -       OK      REF     OK      OK      OK      OK      OK      OK      
smf     OK      OK      -       REF     OK      OK      OK      OK      OK      OK      
upf     OK      OK      OK      -       OK      OK      OK      OK      OK      OK      
ausf    OK      OK      OK      REF     -       OK      OK      OK      OK      OK      
udm     OK      OK      OK      REF     OK      -       OK      OK      OK      OK      
udr     OK      OK      OK      REF     OK      OK      -       OK      OK      OK      
nssf    OK      OK      OK      REF     OK      OK      OK      -       OK      OK      
pcf     OK      OK      OK      REF     OK      OK      OK      OK      -       OK      

```
### Po
```
SRC\DST nrf     amf     smf     upf     ausf    udm     udr     nssf    pcf     mongo   
nrf     -       OK      OK      BLK     OK      OK      OK      OK      OK      OK      
amf     OK      -       OK      BLK     OK      OK      BLK     OK      OK      BLK     
smf     OK      OK      -       BLK     OK      OK      BLK     BLK     OK      BLK     
upf     OK      BLK     BLK     -       BLK     BLK     BLK     BLK     BLK     BLK     
ausf    OK      OK      BLK     BLK     -       OK      BLK     BLK     BLK     BLK     
udm     OK      OK      BLK     BLK     BLK     -       OK      BLK     OK      BLK     
udr     OK      BLK     BLK     BLK     BLK     OK      -       BLK     BLK     OK      
nssf    OK      BLK     BLK     BLK     BLK     BLK     OK      -       BLK     BLK     
pcf     OK      OK      OK      BLK     BLK     BLK     OK      BLK     -       OK      

```

## Ograniczenia i trade-offy

- **NetworkPolicy a Multus:** reguły 01/02 obejmują tylko sieć podów (Canal). N2/N3/N4
  (OVS-CNI przez Multus) nie podlegają NetworkPolicy — sekcja 'OGRANICZENIE' w S3.
- **UPF/gNB/UE a Pod Security:** dry-run `enforce=baseline` odrzuca UPF (NET_ADMIN, sysctl
  ip_forward), gNB i UE (NET_ADMIN). PSA nie ma wyjątków per pod, więc wspólny namespace ma
  tylko `warn/audit=restricted`; securityContext nałożony na NF płaszczyzny sterowania.
- **UPF egress dowolny** (N6). **MongoDB domyślnie bez uwierzytelnienia** (upstream; włączone w 07, wcześniej 06 nie miało czego
  chronić).
- **S5/X1/X2** dotyczą obrazów i węzła — hardening namespace'u ich nie zmienia (oczekiwane).
- **S6/S9 (DoS wyczerpaniem zasobów) — bez rozróżnialnej zmiany po hardeningu:** SMF i AMF miały limit
  250m/512Mi już przed 05, więc stress-ng jest ucinany przez cgroup w obu stanach (S6: BLOCKED 5/5 w obu;
  S9: BLOCKED 4/5 w obu, jedyne POSSIBLE to 1 zgubiony pakiet z 90). Nowa rejestracja UE w trakcie DoS AMF trwa
  3-4 s lub 33-34 s, tak samo jak bez obciążenia (kontrola reg_baseline). Zalecenie: limity są potrzebne, ale
  tu zapewnia je już upstream — nasz wkład to LimitRange/ResourceQuota na poziomie namespace.
- **S6 run 1 (100% strat) = artefakt pomiaru:** łącze UE było martwe przed startem obciążenia; występuje tylko, gdy
  S6 idzie bezpośrednio po serii iperf3 (n=4), osobno 0% (n=2). Przebiegi unieważnione w `runs/invalid_*`.
- **iperf3 (X4) przed hardeningiem:** zawieszenia strumienia (UL n=2, DL n=1 poprawnych z 10) — przepustowość
  przed/po NIE jest porównywalna; nie ogłaszamy różnicy.
- **S4/07:** hasło Mongo nadal czytelne w configmapie NF używających bazy (UDR/NRF/PCF); auth w Mongo zamyka S8, nie S4.
- **Krok 08:** tylko sonda PSA (`results/after/step08_psa_probe.txt`), bez migracji UPF/gNB/UE; PSA enforce=baseline nie jest włączone w `free5gc`.
- Szczegóły prób i poprawek: `docs/setup-notes.md` (Trade-offy hardeningu).
