#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Stand-in for a network printer: accept connections on 127.0.0.1:PORT
and append everything received to OUT, for SECONDS seconds at most.

With a fourth argument "states" it also answers like a printer that
needs help: when the job starts it reports, a few seconds apart, the codes
in STATES below (out of paper, cover open, paper jam, manual feed), then,
a few seconds after the end of the job arrives, "ready" and the job's end."""
import socket, sys, time
port, out, secs = int(sys.argv[1]), sys.argv[2], float(sys.argv[3])
paperout = len(sys.argv) > 4 and sys.argv[4] == "states"
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", port))
s.listen(4)
s.settimeout(1.0)
end = time.time() + secs
def device(code, display, online="FALSE"):
    return b'@PJL USTATUS DEVICE\r\nCODE=%d\r\nDISPLAY="%s"\r\nONLINE=%s\r\n\x0c' % (code, display, online.encode())
STATES = [device(41002, b"Load paper"), device(40021, b"Close door"),
          device(42000, b"Paper jam"), device(41101, b"Manual feed")]
READY = b'@PJL USTATUS DEVICE\r\nCODE=10023\r\nDISPLAY="Printing"\r\nONLINE=TRUE\r\n\x0c'
JOBEND = b'@PJL USTATUS JOB\r\nEND\r\nNAME=""\r\nPAGES=2\r\n\x0c'
with open(out, "ab") as f:
    while time.time() < end:
        try:
            c, _ = s.accept()
        except socket.timeout:
            continue
        c.settimeout(1)
        got = b""
        told = done = False
        idle = 0
        while True:
            try:
                b = c.recv(65536)
            except socket.timeout:
                idle += 1
                if idle > 30:
                    break
                continue
            idle = 0
            if not b:
                break
            f.write(b)
            f.flush()
            if paperout:
                got = (got + b)[-64:]
                if not told:
                    for st in STATES:
                        c.sendall(st)
                        time.sleep(3)
                    told = True
                if not done and b"@PJL EOJ" in got:
                    time.sleep(4)
                    c.sendall(READY + JOBEND)
                    done = True
        c.close()
