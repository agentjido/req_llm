#!/usr/bin/env python3
"""Tiny DNS sink: logs every queried name and answers NXDOMAIN.

Used inside an isolated network namespace (see netlog.sh) to record which
hostnames the test suite tries to reach. Nothing leaves the namespace.

Usage: dns_logger.py <log file> <ready file>
The ready file is created once the socket is bound, so the caller can tell that
the sink is listening before it starts the command under test.
"""
import socket
import sys

log_path = sys.argv[1]
ready_path = sys.argv[2]
sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sock.bind(("127.0.0.1", 53))
open(ready_path, "w").close()

with open(log_path, "a", buffering=1) as log:
    while True:
        data, addr = sock.recvfrom(4096)
        if len(data) < 12:
            continue
        i = 12
        labels = []
        while i < len(data) and data[i] != 0:
            n = data[i]
            labels.append(data[i + 1 : i + 1 + n].decode("ascii", "replace"))
            i += 1 + n
        qtype = int.from_bytes(data[i + 1 : i + 3], "big") if i + 3 <= len(data) else 0
        log.write(f"{'.'.join(labels)} type={qtype}\n")
        qend = i + 5
        flags = (data[2] | 0x80).to_bytes(1, "big") + b"\x83"
        resp = data[:2] + flags + data[4:6] + b"\x00\x00\x00\x00\x00\x00" + data[12:qend]
        sock.sendto(resp, addr)
