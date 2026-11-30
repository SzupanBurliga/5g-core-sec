#!/usr/bin/env python3
"""Generuje manifests/hardening/02-networkpolicy-allow.yaml z jednej macierzy par.

Macierz = przepływy zmierzone conntrackiem podczas restart-ran + rejestracji UE (2026-11-30)
+ łańcuchy initContainer wait-* (nc -z $DEPENDENCIES) + callbacki SBI free5GC v3.2.0
(NRF NFStatusNotify, PCF/UDM -> AMF, SMF -> AMF N1N2). Dla każdej pary powstaje reguła
egress u źródła i ingress u celu (default-deny z 01 blokuje oba kierunki).
Użycie: python3 scripts/gen-np-allow.py > manifests/hardening/02-networkpolicy-allow.yaml
"""
import json

SBI = 8000
MONGO = 27017
NFS = ["nrf", "amf", "ausf", "smf", "udm", "udr", "pcf", "nssf"]

# źródło -> [(cel, port, protokół, pochodzenie)]
PAIRS = {
    "amf":  [("nrf", SBI, "obs+init"), ("ausf", SBI, "obs"), ("udm", SBI, "obs"), ("smf", SBI, "obs"),
             ("nssf", SBI, "obs"), ("pcf", SBI, "obs")],
    "ausf": [("nrf", SBI, "obs"), ("udm", SBI, "obs"), ("amf", SBI, "init")],
    "smf":  [("nrf", SBI, "obs"), ("amf", SBI, "obs"), ("ausf", SBI, "obs+init"), ("pcf", SBI, "obs"),
             ("udm", SBI, "obs")],
    "udm":  [("nrf", SBI, "reg"), ("udr", SBI, "obs"), ("pcf", SBI, "init"), ("amf", SBI, "callback")],
    "udr":  [("nrf", SBI, "reg"), ("udm", SBI, "init"), ("mongodb", MONGO, "obs")],
    "pcf":  [("nrf", SBI, "reg"), ("udr", SBI, "obs"), ("smf", SBI, "init+callback"), ("amf", SBI, "callback"),
             ("mongodb", MONGO, "obs")],
    "nssf": [("nrf", SBI, "reg"), ("udr", SBI, "init")],
    "nrf":  [("mongodb", MONGO, "obs+init")] + [(n, SBI, "NFStatusNotify") for n in NFS if n != "nrf"],
    "upf":  [("nrf", SBI, "obs+init")],
    "webui": [("mongodb", MONGO, "obs+init"), ("nrf", SBI, "ue-context"), ("amf", SBI, "ue-context")],
}

SEL = {n: {"app": "free5gc", "nf": n} for n in NFS + ["upf", "webui"]}
SEL["mongodb"] = {"app.kubernetes.io/name": "mongodb"}

docs = []


def np(name, selector, types, ingress=None, egress=None):
    spec = {"podSelector": {"matchLabels": selector}, "policyTypes": types}
    if ingress is not None:
        spec["ingress"] = ingress
    if egress is not None:
        spec["egress"] = egress
    docs.append({"apiVersion": "networking.k8s.io/v1", "kind": "NetworkPolicy",
                 "metadata": {"name": name, "namespace": "free5gc",
                              "labels": {"app": "free5gc", "hardening": "02"}},
                 "spec": spec})


# DNS dla wszystkich podów namespace'u.
docs.append({"apiVersion": "networking.k8s.io/v1", "kind": "NetworkPolicy",
             "metadata": {"name": "allow-dns-egress", "namespace": "free5gc",
                          "labels": {"app": "free5gc", "hardening": "02"}},
             "spec": {"podSelector": {}, "policyTypes": ["Egress"],
                      "egress": [{"to": [{"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "kube-system"}},
                                          "podSelector": {"matchLabels": {"k8s-app": "kube-dns"}}}],
                                  "ports": [{"protocol": "UDP", "port": 53}, {"protocol": "TCP", "port": 53}]}]}})

# Egress per źródło (grupowane po porcie).
for src, lst in PAIRS.items():
    by_port = {}
    for dst, port, _ in lst:
        by_port.setdefault(port, []).append(dst)
    rules = [{"to": [{"podSelector": {"matchLabels": SEL[d]}} for d in dsts],
              "ports": [{"protocol": "TCP", "port": port}]} for port, dsts in sorted(by_port.items())]
    np(f"egress-{src}", SEL[src], ["Egress"], egress=rules)

# Ingress per cel.
inbound = {}
for src, lst in PAIRS.items():
    for dst, port, _ in lst:
        inbound.setdefault((dst, port), []).append(src)
for (dst, port), srcs in sorted(inbound.items()):
    np(f"ingress-{dst}", SEL[dst], ["Ingress"],
       ingress=[{"from": [{"podSelector": {"matchLabels": SEL[s]}} for s in sorted(srcs)],
                 "ports": [{"protocol": "TCP", "port": port}]}])

# UPF: N6 (wyjście UE do internetu / serwer iperf3 w ns perf) idzie przez eth0 poda -> egress dowolny.
np("egress-upf-n6", SEL["upf"], ["Egress"], egress=[{"to": [{"ipBlock": {"cidr": "0.0.0.0/0"}}]}])

# UERANSIM: RLS UE <-> gNB po sieci podów (UDP 4997, zmierzone). N2/N3 idą przez Multus.
GNB = {"app": "ueransim", "component": "gnb"}
UE = {"app": "ueransim", "component": "ue"}
np("ueransim-ue-rls", UE, ["Ingress", "Egress"],
   ingress=[{"from": [{"podSelector": {"matchLabels": GNB}}], "ports": [{"protocol": "UDP"}]}],
   egress=[{"to": [{"podSelector": {"matchLabels": GNB}}], "ports": [{"protocol": "UDP", "port": 4997}]}])
np("ueransim-gnb-rls", GNB, ["Ingress", "Egress"],
   ingress=[{"from": [{"podSelector": {"matchLabels": UE}}], "ports": [{"protocol": "UDP", "port": 4997}]}],
   egress=[{"to": [{"podSelector": {"matchLabels": UE}}], "ports": [{"protocol": "UDP"}]}])

# WebUI: NodePort 30505 z hosta/sieci VM (SNAT na IP węzła), ale NIE z podów (X3: Token admin z poda).
np("ingress-webui-nodeport", SEL["webui"], ["Ingress"],
   ingress=[{"from": [{"ipBlock": {"cidr": "0.0.0.0/0", "except": ["10.244.0.0/16"]}}],
             "ports": [{"protocol": "TCP", "port": 5000}]}])

HEADER = """# Faza 4 / 02 — reguły allow po default-deny (01). WYGENEROWANE: scripts/gen-np-allow.py
# (nie edytuj ręcznie — zmień macierz PAIRS w generatorze i wygeneruj ponownie).
#
# Źródło par (2026-11-30, nie zgadywane):
#   obs      = przepływ zmierzony `conntrack -L` na węźle podczas restart-ran + rejestracji 2 UE
#   init     = initContainer wait-*: `nc -z $DEPENDENCIES` (np. ausf->amf, udm->pcf, nssf->udr)
#   reg      = rejestracja NF w NRF przy starcie; callback = notyfikacje SBI (NRF NFStatusNotify,
#              PCF/UDM -> AMF), ue-context = WebUI pyta o kontekst UE
# Etykiety realnego klastra: NF app=free5gc,nf=<nf> (smf2/upf2 też nf=smf/upf);
#   MongoDB app.kubernetes.io/name=mongodb (NIE app=mongodb); WebUI nf=webui; UERANSIM component=gnb|ue.
# SBI: TCP 8000 (targetPort), MongoDB 27017. RLS UE<->gNB: UDP 4997 po sieci podów.
# MongoDB: tylko NRF, PCF, UDR, WebUI (przed: osiągalna z każdego poda, S3).
# WebUI: tylko z hosta/NodePort (except 10.244.0.0/16) — przejęty pod nie dosięgnie API z 'Token: admin'.
# Ograniczenia: N2/N3/N4 (Multus/OVS) NIE podlegają NetworkPolicy; UPF ma egress dowolny (N6).
"""

print(HEADER, end="")
for d in docs:
    print("---")
    print(json.dumps(d))
