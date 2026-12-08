#!/usr/bin/env python3
"""Scripted DNS responder for the golden suite (UDP, one address).

Usage: dnsstub.py <listen-ip> <zone-file>

Each zone line is "<name> <A|AAAA|ANY> <answer>", the answer one of
  nodata          NOERROR, no answer records
  nxdomain        NXDOMAIN
  servfail        SERVFAIL
  refused         REFUSED
  silent          no reply at all
  cname           NOERROR with only a CNAME (to cname-target.invalid)
  cname:<address> a CNAME to cname-target.invalid plus its A/AAAA record
  <address>       NOERROR with that A/AAAA record
Lines may repeat a name and type to add more addresses. A question with no
line gets NXDOMAIN. Names match case-insensitively, without a trailing dot.
Runs until killed; only for test namespaces.
"""

import socket
import struct
import sys


def load(path):
    zone = {}
    with open(path) as f:
        for line in f:
            parts = line.split()
            if len(parts) != 3 or parts[0].startswith("#"):
                continue
            zone.setdefault((parts[0].lower(), parts[1].upper()), []).append(parts[2])
    return zone


def read_name(packet, i):
    labels = []
    while packet[i] != 0:
        n = packet[i]
        labels.append(packet[i + 1:i + 1 + n].decode("ascii", "replace"))
        i += 1 + n
    return ".".join(labels), i + 1


def encode_name(name):
    out = b""
    for label in name.split("."):
        out += bytes([len(label)]) + label.encode()
    return out + b"\x00"


def answer(packet, zone):
    if len(packet) < 12:
        return None
    qid, _, qdcount = struct.unpack(">HHH", packet[:6])
    if qdcount != 1:
        return None
    name, i = read_name(packet, 12)
    qtype, _ = struct.unpack(">HH", packet[i:i + 4])
    question = packet[12:i + 4]
    tname = {1: "A", 28: "AAAA"}.get(qtype, "OTHER")
    entries = zone.get((name.lower(), tname)) or zone.get((name.lower(), "ANY")) or ["nxdomain"]
    rcode, records = 0, []
    for e in entries:
        if e == "nxdomain":
            rcode = 3
        elif e == "servfail":
            rcode = 2
        elif e == "refused":
            rcode = 5
        elif e == "silent":
            return None
        elif e == "nodata":
            pass
        elif e == "cname" or e.startswith("cname:"):
            target = encode_name("cname-target.invalid")
            records.append(b"\xc0\x0c" + struct.pack(">HHIH", 5, 1, 60, len(target)) + target)
            addr = e[len("cname:"):]
            if tname == "A" and addr and ":" not in addr:
                records.append(target + struct.pack(">HHIH", 1, 1, 60, 4) + socket.inet_pton(socket.AF_INET, addr))
            elif tname == "AAAA" and ":" in addr:
                records.append(target + struct.pack(">HHIH", 28, 1, 60, 16) + socket.inet_pton(socket.AF_INET6, addr))
        elif tname == "A" and ":" not in e:
            records.append(b"\xc0\x0c" + struct.pack(">HHIH", 1, 1, 60, 4) + socket.inet_pton(socket.AF_INET, e))
        elif tname == "AAAA" and ":" in e:
            records.append(b"\xc0\x0c" + struct.pack(">HHIH", 28, 1, 60, 16) + socket.inet_pton(socket.AF_INET6, e))
    flags = 0x8180 | rcode  # QR RD RA
    header = struct.pack(">HHHHHH", qid, flags, 1, len(records), 0, 0)
    return header + question + b"".join(records)


def main():
    listen, zone_path = sys.argv[1], sys.argv[2]
    zone = load(zone_path)
    family = socket.AF_INET6 if ":" in listen else socket.AF_INET
    sock = socket.socket(family, socket.SOCK_DGRAM)
    sock.bind((listen, 53))
    print("ready", flush=True)
    while True:
        packet, peer = sock.recvfrom(4096)
        reply = answer(packet, zone)
        if reply is not None:
            sock.sendto(reply, peer)


if __name__ == "__main__":
    main()
