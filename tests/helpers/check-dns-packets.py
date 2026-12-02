#!/usr/bin/env python3
"""Evaluate installed fixture rules against a matrix of DNS packets."""
import ipaddress
from pathlib import Path
import sys

state, mode = Path(sys.argv[1]), sys.argv[2]


def run(family, table, chain, packet):
    path = state / f"ipt{family}.{table}"
    for line in path.read_text().splitlines() if path.exists() else []:
        c, *words = line.split()
        if c != chain:
            continue
        opt = dict(zip(words[::2], words[1::2]))
        if "-o" in opt and opt["-o"] != packet["oif"]:
            continue
        if "-d" in opt and ipaddress.ip_address(packet["dest"]) not in ipaddress.ip_network(opt["-d"], strict=False):
            continue
        if "-p" in opt and opt["-p"] != packet["proto"]:
            continue
        if "--dport" in opt and int(opt["--dport"]) != packet["port"]:
            continue
        target = opt["-j"]
        if target == "DNAT":
            packet["dest"] = opt["--to-destination"]
            # Routing is re-evaluated after OUTPUT DNAT.
            packet["oif"] = "wg0"
            return "RETURN"
        if target in {"RETURN", "REJECT", "DROP", "ACCEPT"}:
            return target
        verdict = run(family, table, target, packet)
        if verdict != "RETURN":
            return verdict
    return "RETURN"


for family, configured, second, foreign, local in (
    (4, "10.10.10.1", "10.10.10.2", "8.8.8.8", "127.0.0.1"),
    (6, "fd42::1", "fd42::3", "2001:4860:4860::8888", "fe80::1"),
):
    for proto in ("udp", "tcp"):
        for dest in (configured, second, foreign, local):
            for original_oif in ("wg0", "wlan0"):
                p = dict(dest=dest, port=53, proto=proto, oif=original_oif)
                if mode == "nat":
                    run(family, "nat", "OUTPUT", p)
                result = run(family, "filter", "OUTPUT", p)
                expected = "RETURN" if p["dest"] in (configured, second) and p["oif"] == "wg0" else "REJECT"
                assert result == expected, (mode, family, p, result, expected)
        for port in (853, 5353, 5355):
            p = dict(dest=foreign, port=port, proto=proto, oif="wlan0")
            assert run(family, "filter", "OUTPUT", p) == "REJECT"
print(f"DNS packet matrix ({mode}) passed")
