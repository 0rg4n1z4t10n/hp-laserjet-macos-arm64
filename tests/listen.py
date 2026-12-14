#!/usr/bin/env python3
"""Stand-in for a network printer: accept connections on 127.0.0.1:PORT
and append everything received to OUT, for SECONDS seconds at most.

With a fourth argument "paperout" it also answers like a printer that is
out of paper: PJL status "load paper" when the job starts, then, a few
seconds after the end of the job arrives, "ready" and the job's end."""
import socket, sys, time
port, out, secs = int(sys.argv[1]), sys.argv[2], float(sys.argv[3])
paperout = len(sys.argv) > 4 and sys.argv[4] == "paperout"
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", port))
s.listen(4)
s.settimeout(1.0)
end = time.time() + secs
LOAD = b'@PJL USTATUS DEVICE\r\nCODE=41101\r\nDISPLAY="Load paper"\r\nONLINE=FALSE\r\n\x0c'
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
                    c.sendall(LOAD)
                    told = True
                if not done and b"@PJL EOJ" in got:
                    time.sleep(4)
                    c.sendall(READY + JOBEND)
                    done = True
        c.close()
