# PROGRESS — dziennik postępu

Odhaczaj zadania, dopisuj datę, wynik i problemy. Cel: następna sesja / druga
osoba podejmuje pracę bez pytania. Każda osoba ma własną VM — stan klastra się
nie współdzieli, współdzielone jest tylko to repo.

Format wpisu: `- [x] <zadanie> — RRRR-MM-DD — wynik / problem`

---

## Stan kodu repozytorium

- [x] Szkielet repo (scripts/, manifests/, results/, docs/) — 2026-11-02
- [x] scripts/lib.sh, preflight.sh, setup.sh, baseline.sh — 2026-11-02
- [x] scripts/scenarios/s1..s6 — 2026-11-02
- [x] manifests/hardening/01..06 + scripts/harden.sh — 2026-11-02
- [x] scripts/run.sh, summary.sh — 2026-11-02
- [x] shellcheck + walidacja YAML — 2026-11-02

## Faza 0 — Preflight
- [x] `scripts/preflight.sh` uruchomiony w VM → `results/preflight.txt` — 2026-11-02 — OK
- [x] Ocena względem CLAUDE.md sek. 3 — 2026-11-02 — Ubuntu 22.04.5, jądro
      5.15.0-202-generic, 4 vCPU, 15 GB RAM, 58 GB dysk, Secure Boot off, SCTP ok,
      openvswitch ok, nie WSL. Brak helm/kubectl (instaluje je Faza 1).
- [ ] Wersja OS/jądra zapisana w `docs/setup-notes.md`

## Faza 1 — Klaster + rdzeń 5G
- [x] testbed-automator: `kubectl get nodes` Ready, pody Running — 2026-11-30 — k8s v1.28.15
- [x] CNI ustalone i zapisane; test egzekwowania NetworkPolicy — 2026-11-30 — Canal
      (Calico v3.28.2 + Flannel v0.24.3) zamiast czystego Flannela; `results/np-enforcement-check.txt`:
      200 przed default-deny, zablokowane po → EGZEKWOWANA
- [x] gtp5g załadowany (`lsmod | grep gtp5g`) — 2026-11-30 — v0.8.2 na 5.15.0-202
- [x] free5GC v3.2.0 (mongodb, networks5g, free5gc, webui) — pody Running — 2026-11-30 — 2 slice'y
      (smf/upf + smf2/upf2); poprawki upstreamu w docs/setup-notes.md
- [x] Abonent dodany (`setup.sh subscriber`) — 2026-11-30 — imsi-001010000000001/2, PLMN 00101
- [x] UERANSIM gNB (NGAP w logach AMF) + UE — 2026-11-30 — rejestracja + sesja PDU OK, uesimtun0
- [x] Test E2E ping → `results/e2e-ping.txt` — 2026-11-30 — 4/4, 0% strat, ~35 ms; potem
      3×10 pakietów co 30 s bez strat, 0 soft lockupów, 0 restartów podów.
      Na pierwszej VM (VirtualBox na Hyper-V) VM się zamrażała → nowa VM na sterowniku **HCS**
      (Windows 11 Home, Virtual Machine Platform), 4 vCPU / 12 GB / 60 GB, jądro 5.15.0-203.
      `setup.sh all` przeszedł od zera do pinga bez ręcznych poprawek (~25 min).
- [x] **Snapshot VM przed Fazą 3** — 2026-11-30 — `faza1-ok` (człowiek). Po starcie VM: nowe IP
      z DHCP + nowe jądro 5.15.0-204 → rdzeń leżał. Naprawione etapami `pin-ip`, `gtp5g`
      (przebudowa + apt-mark hold jądra), `restart-ran`; ping znów 4/4. Procedura po restarcie
      w docs/setup-notes.md. Uwaga: snapshot `faza1-ok` wymaga tej procedury po przywróceniu.

## Faza 2 — Baseline (przed)
- [x] `scripts/run.sh before` — 2026-11-30 — `results/before/` (baseline: inventory, net-matrix,
      rbac, secrets, securitycontext, resources). Pierwszy przebieg miał błędy pomiaru (S1 raportował
      root jako nie-root, fałszywe „mount dostępny”; S3 wyciek stderr, brak werdyktu) — poprawione
      w 2836ed4, pomiar powtórzony.

## Faza 3 — Scenariusze (przed)
- [x] S1/S2/S3/S4 — 2026-11-30 — wyniki „przed”:
      S1: root (uid 0) we wszystkich NF → POSSIBLE; brak SYS_ADMIN/hostPID/gniazd runtime → ucieczka
          BLOCKED; NET_RAW wszędzie, NET_ADMIN w UPF/gNB/UE.
      S2: token SA zamontowany we wszystkich 16 podach, ale SA `default` bez uprawnień → 4×403 BLOCKED.
      S3: 73 OK + 8 REF / 81 par, 0 BLK; MongoDB osiągalna z amf smf upf ausf udm nssf (nie używają jej).
      S4: brak obiektów Secret; MongoDB BEZ uwierzytelnienia (URI bez hasła w env i configu) → POSSIBLE.
- [x] S5 Trivy — 2026-11-30 — trivy v0.76.1 (x0_tools, SHA-256): 36 CVE CRITICAL (mongodb 20,
      ueransim 10, free5gc 6); 1. przebieg dał ERR dla free5gc (przerwane pobieranie) → 3 próby w S5.
- [x] Extra (results/before/extra/) — 2026-11-30 — kube-bench v0.16.0: 12 FAIL CIS; WebUI
      `Token: admin` z poda AMF → odczyt K/OPc (zamaskowane) POSSIBLE; RTT UE 35.2 ms, iperf3
      UL 128.7 / DL 103.6 Mbit/s. Żadne narzędzie nie zostało pominięte.
- [x] S6 wyczerpanie zasobów (zgoda człowieka) — 2026-11-30 — SMF 90 s, 2 workery + 192 MB:
      BLOCKED (upstream limit 250m/512Mi przycina; ping 0% strat, max RTT 237 ms; 0 restartów).

**Do poprawy przed Fazą 4 (ustalone na żywym klastrze) — ZROBIONE 2026-11-30 (02 z generatora, 06 opisane, PSA bez enforce):**
- `02-networkpolicy-allow.yaml`: MongoDB ma etykietę `app.kubernetes.io/name=mongodb` (nie
  `app: mongodb`); bazy używają NRF, PCF i UDR (nie tylko UDR); WebUI ma `nf=webui` (po
  fix_webui_selector), nie `app: webui`. Usługi NF to `<nf>-n<nf>` (np. `nrf-nnrf`).
- `06-secrets.yaml`: w namespace nie ma sekretu `mongodb` — MongoDB działa bez auth
  (ALLOW_EMPTY_PASSWORD). Trzeba zdecydować: włączyć auth w Mongo albo przeformułować 06.
- UPF: `net.ipv4.ip_forward` (unsafe sysctl) → PSA baseline go odrzuci; wyjątek dla UPF.

## Faza 4 — Hardening + pomiar po
- [x] `scripts/harden.sh` net(01+02), 03, 04 — 2026-11-30 — ping OK po każdym; próby i poprawki
      w setup-notes (kolejność restartu NRF, emptyDir na log dla non-root).
- [x] 05 — 2026-11-30 — próba 2 OK (quota limits.* 16/20Gi, requests.cpu 4: surge przy restarcie
      NF przekraczał quota → FailedCreate; po zmianie quota w trakcie jednorazowo trzeba było
      ponowić `rollout restart` 5 deploymentów, bo RS controller czekał w backoff).
- [x] 06 — 2026-11-30 — próba 1 OK: enableServiceLinks=false, 0 zmiennych MONGODB_* w env AMF.
- [x] Trade-offy zapisane w `docs/setup-notes.md` (UPF/PSA, Multus, Mongo bez auth, WebUI)
- [x] `scripts/run.sh after --yes-s6` — 2026-11-30 — `results/after/`. S1: NF sterowania uid 65534
      (UPF nadal root — wyjątek); S2: brak tokenu → BLOCKED; S3: OK=37 (dozwolone pary) / BLK=44,
      Mongo tylko NRF/PCF/UDR(+WebUI); S4: DB_URI w env deploymentu nadal (Mongo bez hasła);
      X3 WebUI z poda: BLOCKED (HTTP 000); S5/X1/X2 bez zmian (oczekiwane); X4: RTT 36.4 ms,
      UL 106.6 / DL 105.0 Mbit/s. S6: przebieg 1 — UE zgubił łącze RLS 2 s przed obciążeniem
      (100% strat, `s6_run1_*`, przyczyna niepotwierdzona), przebieg 2 osobno — BLOCKED (0% strat,
      max RTT 1.9 s). Potem restart-ran + verify: 4/4.
- [x] `scripts/summary.sh` → `results/summary.md` — 2026-11-30

## Faza 5 — Wyniki
- [x] `scripts/summary.sh` → `results/summary.md` — 2026-11-30 (patrz Faza 4)
- [ ] Skrypty demo + komendy asciinema

## Faza 6 — Rozszerzenie (CP attacks, powtórzenia, 07/08)
- [x] S7-S10, 07 (Mongo auth), stats.py, campaign.sh, threat-model.md — 2026-12-09 (commity 7df4f8e..68fbd7d)
- [x] Kampania `before` (ping 10x20, iperf3 UL/DL 10x10s, S6 5x90s, S9 5x90s, S1-S5/S7/S8/X3 3x) —
      2026-12-09 21:50, results/before/runs/ (zacommitowane 2026-12-10, 8fde524)
- [x] 2026-12-10: awaria hosta — usługa Windows `Multipass` padała zaraz po starcie: próba wznowienia VM z
      `SavedState.vmrs` kończyła się HCS 0x80048015. Naprawa: zapis stanu przeniesiony do
      `C:\ProgramData\Multipass\backup-resume-fail\`, `state` w multipassd-vm-instances.json 4->1 (kopia
      .orig obok), zimny start VM. Po starcie: `setup.sh pin-ip`, `gtp5g`, `restart-ran`, `verify` — 16/16 Running,
      ping UE 0% strat (RTT 33-47 ms). Klaster w stanie hardening 01-07.
- [x] Kampania `after` — 2026-12-10 (ping 10x20, iperf3 10x10 s UL+DL po poprawce, S6 5x90 s, S9 5x90 s po poprawce pomiaru rejestracji, S1-S5/S7/S8/X3 3x); results/after/runs/
- [x] Powtórki "przed" po cofnięciu hardeningu (01-07 rollback -> pomiar -> ponowne nałożenie, ping OK po każdym kroku): iperf3, S6 run 1, S9 5x, reg_baseline
- [x] Anomalia S6 run 1: artefakt (martwe łącze po serii iperf3, n=4; osobno 0% strat n=2); max RTT 1.9 s: niepotwierdzone (max 317 ms, n=10) — setup-notes
- [x] Krok 08: sonda PSA (`scripts/step08_probe.sh`, results/after/step08_psa_probe.txt), bez migracji UPF/gNB/UE (decyzja w nagłówku 08)
- [x] stats.py, summary.sh (CVE 36 suma / 31 unikalnych, "mediana [min-max], n", stabilność 3x), threat-model.md zaktualizowany o zmierzone n
- [ ] BRAK: iperf3 przed/po nieporównywalne (zawieszanie iperf3 w stanie przed: UL n=2, DL n=1 z 10, przyczyna nieustalona); make_charts.py nie istnieje (brak wykresów); snapshot VM do zrobienia przez człowieka; push przez człowieka

---

## Notatki / problemy

- 2026-11-30: SC2259 w baseline.sh był już naprawiony w 786861f; VM zsynchronizowana
  (git pull), `shellcheck -S warning` na VM: czysto. setup.sh: łatka CNI
  Flannel→Canal, etap `npcheck`, `need_kubectl` nie blokuje już etapu `cluster`
  na świeżej VM (kubectl instaluje dopiero testbed-automator).

- 2026-11-02: Kod napisany na podstawie CLAUDE.md. `setup.sh` NIE uruchamiany —
  czeka na przegląd człowieka. Etykiety/porty wzięte z opisu manifestów niloysh
  (ns free5gc; nf=amf|smf|upf|nrf|ausf|udm|udr|nssf|pcf; SBI 8000; mongo 27017;
  WebUI 30505). Przy pierwszym uruchomieniu zweryfikuj realne nazwy usług/secretów
  (`kubectl get svc,secret -n free5gc`) i w razie potrzeby popraw selektory w
  manifestach hardeningu (zwłaszcza `app=mongodb`, nazwa sekretu w 06).
