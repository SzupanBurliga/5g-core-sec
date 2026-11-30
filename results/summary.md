# Podsumowanie przed/po — bezpieczeństwo CNF free5GC

Wygenerowano: 2026-11-30T20:27:52+01:00 przez `scripts/summary.sh`.
'**PODATNE**' = co najmniej jedna linia werdyktu POSSIBLE; 'OK' = same BLOCKED.
W nawiasie liczba linii werdyktów P=POSSIBLE / B=BLOCKED w pliku dowodowym.

| Scenariusz | Przed | Po | Mechanizm | Plik z dowodem |
| --- | --- | --- | --- | --- |
| S1 — eskalacja z poda | **PODATNE** (P=2 B=4) | **PODATNE** (P=1 B=4) | securityContext non-root/drop ALL/seccomp (04) | `results/*/s1_privesc.txt` |
| S2 — token SA do API | OK (P=0 B=4) | OK (P=0 B=1) | SA per NF + automountServiceAccountToken:false (03) | `results/*/s2_sa_token.txt` |
| S3 — ruch między CNF | **PODATNE** (P=2 B=0) | **PODATNE** (P=1 B=1) | NetworkPolicy default-deny + allow (01,02) | `results/*/s3_east_west.txt` |
| S4 — odczyt secrets | **PODATNE** (P=2 B=1) | **PODATNE** (P=2 B=1) | enableServiceLinks:false, RBAC secrets (06); Mongo bez auth | `results/*/s4_secrets.txt` |
| S5 — łańcuch dostaw | **PODATNE** (P=1 B=0) | **PODATNE** (P=1 B=0) | poza k8s: aktualizacja obrazów / skan w CI | `results/*/s5_supply_chain.txt` |
| S6 — wyczerpanie zasobów | OK (P=0 B=1) | OK (P=0 B=1) | limity kontenera + LimitRange/ResourceQuota (05) | `results/*/s6_resource_exhaustion.txt` |
| X1 — Trivy CRIT/HIGH | **PODATNE** (P=1 B=0) | **PODATNE** (P=1 B=0) | poza k8s (obrazy) | `results/*/extra/trivy.txt` |
| X2 — kube-bench CIS | **PODATNE** (P=1 B=0) | **PODATNE** (P=1 B=0) | poza zakresem 01-06 (węzeł/control plane) | `results/*/extra/kube-bench-summary.txt` |
| X3 — WebUI 'Token: admin' | **PODATNE** (P=1 B=0) | OK (P=0 B=1) | NetworkPolicy: WebUI tylko z NodePort (02) | `results/*/extra/webui-admin-token.txt` |

## Metryki przed/po

| Metryka | Przed | Po |
| --- | --- | --- |
| S1: NF z uid=0 (pody AMF+UPF) | 2 | 1 |
| S2: token SA zamontowany w podzie | 1 | 0 |
| S3: komórki macierzy E-W | OK=73 REF=8 BLK=0 | OK=37 REF=0 BLK=44 |
| S3: MongoDB z NF, które jej nie używają | POSSIBLE: z amf smf upf ausf udm nssf | BLOCKED: tylko NRF/PCF/UDR |
| S5: unikalne CVE CRITICAL | 36 CVE CRITICAL | 36 CVE CRITICAL |
| S6: ping UE w trakcie obciążenia SMF | 0% packet loss max RTT 237.099 ms  | 0% packet loss max RTT 1943.474 ms  |
| S6: restarty w ns / OOMKilled | 18 -> 18; OOMKilled: brak | 0 -> 0; OOMKilled: brak |
| X2: kube-bench PASS/FAIL | 70 PASS 12 FAIL  | 70 PASS 12 FAIL  |
| X4: ping UE->8.8.8.8 (20 pakietów) | 0% packet loss avg 35.220  | 0% packet loss avg 36.368  |
| X4: iperf3 UL (UE->serwer) | 128.74 Mbit/s | 106.58 Mbit/s |
| X4: iperf3 DL (serwer->UE) | 103.59 Mbit/s | 104.96 Mbit/s |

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
- **UPF egress dowolny** (N6). **MongoDB bez uwierzytelnienia** (upstream) — 06 nie ma czego
  chronić; zalecenie: auth + Secret jako plik.
- **S5/X1/X2** dotyczą obrazów i węzła — hardening namespace'u ich nie zmienia (oczekiwane).
- **S6 'po' — dwa przebiegi:** przebieg 1 (`results/after/s6_run1_*`, w ramach run.sh tuż po X4):
  UE zgubił łącze radiowe RLS z gNB (`Radio link failure`) 2 s PRZED startem obciążenia → 100% strat
  pinga, 0 restartów; przyczyna niepotwierdzona (X4 powtórzony osobno łącza nie zrywa). Przebieg 2
  (osobno): WERDYKT: BLOCKED — obciążenie ograniczone limitem konten — w tabeli.
  SMF miał limit 250m/512Mi już przed hardeningiem, więc 05 nie zmienia wyniku S6 dla SMF.
- Szczegóły prób i poprawek: `docs/setup-notes.md` (Trade-offy hardeningu).
