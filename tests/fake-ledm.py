#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""A fake HP LEDM printer for testing hpjbig-wifi without hardware.

It answers the requests HP's setup tools send to a LaserJet Pro P1102w
(GET /IoMgmt/Adapters, .../WifiNetworks, .../Profiles/Active, PUT ...),
with the namespaced XML those printers return, sometimes chunked, and a
"202 Accepted" before the first scan result.  Every PUT body is appended
to LOG.  After a profile PUT the printer "joins" and reports an address.

Like the P1102w's Marvell firmware, its scan calls a network "WPA2" but
a profile that says so gets "400 Bad Request" (with a reason in the body);
it takes "wpa".  The password "reject me please" is refused outright, and
"wrong password!" is accepted but the printer never gets an address.

Printers differ in where they report the address; PUT /Test/Layout with
"protocols" (the default), "profile" (Protocols says 0.0.0.0), "dyn"
(only /DevMgmt/IOConfigDyn.xml has it) or "first-empty" (Protocols lists
an empty entry before the real one) picks one.

usage: fake-ledm.py PORT LOG
"""
import binascii
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

NS = ('xmlns:io="http://www.hp.com/schemas/imaging/con/ledm/iomgmt/2008/11/30" '
      'xmlns:dd="http://www.hp.com/schemas/imaging/con/dictionaries/1.0/" '
      'xmlns:dd3="http://www.hp.com/schemas/imaging/con/dictionaries/2009/04/06" '
      'xmlns:wifi="http://www.hp.com/schemas/imaging/con/wifi/2009/06/26" '
      'xmlns:map="http://www.hp.com/schemas/imaging/con/ledm/map/2009/02/06"')

def hx(s):
    return binascii.hexlify(s.encode()).decode().upper()

STATE = {"power": "off", "ssid": "", "ip": "0.0.0.0", "scans": 0, "vsa": [], "layout": "protocols"}
LOCK = threading.Lock()

NETWORKS = [
    ("Home Network", "WPA2", 4, -48, 6),
    ("Neighbour 2.4", "wpa", 2, -71, 11),
    ("Cafe Free WiFi", "none", 1, -80, 1),
]

def adapters():
    return f'''<?xml version="1.0" encoding="UTF-8"?>
<io:Adapters {NS}>
 <io:Adapter>
  <map:ResourceNode><map:ResourceLink><dd:ResourceURI>/IoMgmt/Adapters/Eth0</dd:ResourceURI></map:ResourceLink></map:ResourceNode>
  <io:HardwareConfig><dd:Name>Eth0</dd:Name><dd:DeviceConnectivityPortType>Ethernet</dd:DeviceConnectivityPortType><dd:Power>on</dd:Power></io:HardwareConfig>
 </io:Adapter>
 <io:Adapter>
  <map:ResourceNode><map:ResourceLink><dd:ResourceURI>/IoMgmt/Adapters/Wifi0</dd:ResourceURI></map:ResourceLink></map:ResourceNode>
  <io:HardwareConfig><dd:Name>Wifi0</dd:Name><dd:DeviceConnectivityPortType>wifiEmbedded</dd:DeviceConnectivityPortType><dd:Power>{STATE["power"]}</dd:Power></io:HardwareConfig>
 </io:Adapter>
</io:Adapters>'''

def networks():
    items = "".join(f'''
 <io:WifiNetwork>
  <wifi:SSID>{hx(s)}</wifi:SSID><wifi:BSSID>{hx("00:11:22:33:44:%02x" % i)}</wifi:BSSID>
  <wifi:CommunicationMode>infrastructure</wifi:CommunicationMode>
  <wifi:Channel>{ch}</wifi:Channel><wifi:EncryptionType>{e}</wifi:EncryptionType>
  <io:SignalInfo><wifi:SignalStrength>{st}</wifi:SignalStrength><wifi:dBm>{db}</wifi:dBm></io:SignalInfo>
 </io:WifiNetwork>''' for i, (s, e, st, db, ch) in enumerate(NETWORKS))
    return f'<?xml version="1.0" encoding="UTF-8"?>\n<io:WifiNetworks {NS}>{items}\n</io:WifiNetworks>'

def profile():
    return f'''<?xml version="1.0" encoding="UTF-8"?>
<io:Profile {NS}>
 <io:AdapterProfile><io:WifiProfile><wifi:SSID>{hx(STATE["ssid"])}</wifi:SSID>
  <wifi:CommunicationMode>infrastructure</wifi:CommunicationMode><wifi:EncryptionType>wpa</wifi:EncryptionType><wifi:AuthenticationMode>wpa</wifi:AuthenticationMode>
  <io:KeyInfo><io:WpaPassPhraseInfo><wifi:PassPhrase>{hx("saved secret")}</wifi:PassPhrase></io:WpaPassPhraseInfo></io:KeyInfo>
 </io:WifiProfile></io:AdapterProfile>
 <io:NetworkProfile><io:IPv4Network><dd:IPAddress>{addr("profile")}</dd:IPAddress><dd:SubnetMask>255.255.255.0</dd:SubnetMask><dd:DefaultGateway>192.168.1.1</dd:DefaultGateway></io:IPv4Network></io:NetworkProfile>
</io:Profile>'''

def vsacodes():
    codes = "".join(f"<wifi:VsaCode><wifi:RuleNumber>{r}</wifi:RuleNumber><dd:Severity>{v}</dd:Severity></wifi:VsaCode>"
                    for r, v in STATE["vsa"])
    return f'''<?xml version="1.0" encoding="UTF-8"?>
<io:VsaCodes {NS}>{codes}</io:VsaCodes>'''

def addr(kind):
    """The address as the resource `kind` reports it under the layout."""
    lay = STATE["layout"]
    owner = {"protocols": "protocols", "first-empty": "protocols", "profile": "profile", "dyn": "dyn"}[lay]
    return STATE["ip"] if kind == owner else "0.0.0.0"

def iocfgdyn():
    return f'''<?xml version="1.0" encoding="UTF-8"?>
<iocfgdyn2:IOConfigDyn xmlns:iocfgdyn2="http://www.hp.com/schemas/imaging/con/ledm/iocfgdyn/2009/03/16" xmlns:dd="http://www.hp.com/schemas/imaging/con/dictionaries/1.0/" xmlns:dd3="http://www.hp.com/schemas/imaging/con/dictionaries/2009/04/06">
 <dd3:IOAdaptorConfig><dd3:NetworkAdaptorConfig><dd3:IPVersionConfig><dd3:IPConfig>
  <dd:IPAddress>{addr("dyn")}</dd:IPAddress><dd:SubnetMask>255.255.255.0</dd:SubnetMask>
  <dd:DefaultGateway>192.168.1.1</dd:DefaultGateway><dd:IPConfigMethod>DHCP</dd:IPConfigMethod>
 </dd3:IPConfig></dd3:IPVersionConfig></dd3:NetworkAdaptorConfig></dd3:IOAdaptorConfig>
</iocfgdyn2:IOConfigDyn>'''

def protocols():
    empty = ("<io:IPv4Address><dd:IPv4Address></dd:IPv4Address><dd:SubnetMask>0.0.0.0</dd:SubnetMask></io:IPv4Address>"
             if STATE["layout"] == "first-empty" else "")
    return f'''<?xml version="1.0" encoding="UTF-8"?>
<io:Protocols {NS}><io:Protocol><io:Addresses><io:IPv4Addresses>{empty}<io:IPv4Address>
 <dd:IPv4Address>{addr("protocols")}</dd:IPv4Address><dd:SubnetMask>255.255.255.0</dd:SubnetMask>
 <dd:DefaultGateway>192.168.1.1</dd:DefaultGateway><dd:ConfigMethod>DHCPv4</dd:ConfigMethod>
</io:IPv4Address></io:IPv4Addresses></io:Addresses></io:Protocol></io:Protocols>'''

def ioconfig():
    return f'<?xml version="1.0"?><io:IoConfig {NS}><io:IoDeviceConfig><dd3:Hostname>NPI1A2B3C</dd3:Hostname></io:IoDeviceConfig></io:IoConfig>'


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    chunk_next = False

    def log_message(self, *a):
        pass

    def send_xml(self, code, body, chunked=False):
        data = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", "text/xml")
        if chunked:
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            for i in range(0, len(data), 300):
                part = data[i:i + 300]
                self.wfile.write(b"%x\r\n%s\r\n" % (len(part), part))
            self.wfile.write(b"0\r\n\r\n")
        else:
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

    def do_GET(self):
        p = self.path
        with LOCK:
            if p == "/IoMgmt/Adapters":
                return self.send_xml(200, adapters(), chunked=True)
            if p == "/IoMgmt/Adapters/Wifi0/WifiNetworks":
                if STATE["power"] != "on":
                    return self.send_xml(503, "")
                STATE["scans"] += 1
                if STATE["scans"] == 1:
                    return self.send_xml(202, "")
                return self.send_xml(200, networks(), chunked=True)
            if p == "/IoMgmt/Adapters/Wifi0/Profiles/Active":
                return self.send_xml(200, profile())
            if p == "/IoMgmt/Adapters/Wifi0/VsaCodes.xml":
                return self.send_xml(200, vsacodes())
            if p == "/IoMgmt/Adapters/Wifi0/Protocols":
                if STATE["layout"] == "dyn":
                    return self.send_xml(404, "")
                return self.send_xml(200, protocols(), chunked=True)
            if p == "/DevMgmt/IOConfigDyn.xml" and STATE["layout"] == "dyn":
                return self.send_xml(200, iocfgdyn())
            if p == "/IoMgmt/IoConfig.xml":
                return self.send_xml(200, ioconfig())
        self.send_xml(404, "")

    def do_PUT(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n).decode()
        with open(LOG, "a") as f:
            f.write(f"PUT {self.path}\n{body}\n")
        with LOCK:
            if self.path == "/Test/Layout":
                STATE["layout"] = body.strip()
                return self.send_xml(204, "")
            if self.path == "/IoMgmt/Adapters/Wifi0" and "<dd:Power>on</dd:Power>" in body:
                STATE["power"] = "on"
                return self.send_xml(204, "")
            if self.path == "/IoMgmt/Adapters/Wifi0/Profiles/Active":
                import re
                e = re.search(r"<wifi:EncryptionType>([^<]*)<", body)
                e = e.group(1) if e else ""
                if e not in ("wpa", "wep", "none"):
                    return self.send_xml(400, "<html><body><h1>400 Bad Request</h1>"
                                         f"<p>Unsupported EncryptionType {e}</p></body></html>")
                if hx("reject me please").lower() in body.lower():
                    return self.send_xml(400, "<html><body><p>Invalid passphrase</p></body></html>")
                m = re.search(r"<wifi:SSID>([0-9a-fA-F]*)</wifi:SSID>", body)
                STATE["ssid"] = binascii.unhexlify(m.group(1)).decode() if m else ""
                wrong = hx("wrong password!").lower() in body.lower()
                STATE["ip"] = "0.0.0.0" if wrong else "192.168.1.57"
                STATE["vsa"] = [("603", "critical")] if wrong else []
                return self.send_xml(204, "")
        self.send_xml(404, "")


if __name__ == "__main__":
    PORT, LOG = int(sys.argv[1]), sys.argv[2]
    ThreadingHTTPServer(("127.0.0.1", PORT), H).serve_forever()
