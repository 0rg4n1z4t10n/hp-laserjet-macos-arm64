# SPDX-License-Identifier: Apache-2.0
"""Print the crashing thread's frames from a macOS crash report (.ips)."""
import json, sys
with open(sys.argv[1]) as f:
    head = f.readline()
    body = json.loads(f.read())
exc = body.get("exception", {})
print("-- crash report", sys.argv[1].rsplit("/", 1)[-1], exc.get("type"), exc.get("signal"), exc.get("subtype", ""))
images = body.get("usedImages", [])
for t in body.get("threads", []):
    if not t.get("triggered"):
        continue
    for fr in t.get("frames", [])[:25]:
        img = images[fr["imageIndex"]].get("name", "?") if fr.get("imageIndex", -1) < len(images) else "?"
        print("  %s %s+%s %s" % (img, fr.get("symbol", "?"), fr.get("symbolLocation", fr.get("imageOffset")),
                                fr.get("sourceFile", "") + (":%d" % fr["sourceLine"] if "sourceLine" in fr else "")))
