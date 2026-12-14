#!/usr/bin/env python3
"""Stand-in for a network printer: accept connections on 127.0.0.1:PORT
and append everything received to OUT, for SECONDS seconds at most."""
import socket, sys, time
port, out, secs = int(sys.argv[1]), sys.argv[2], float(sys.argv[3])
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", port))
s.listen(4)
s.settimeout(1.0)
end = time.time() + secs
with open(out, "ab") as f:
    while time.time() < end:
        try:
            c, _ = s.accept()
        except socket.timeout:
            continue
        c.settimeout(30)
        while True:
            try:
                b = c.recv(65536)
            except socket.timeout:
                break
            if not b:
                break
            f.write(b)
            f.flush()
        c.close()
