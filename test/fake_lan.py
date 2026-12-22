#!/usr/bin/env python3
"""Fake Hubitat Maker API + fake JetDirect printers for e2e.sh. Not for production.

  fake_lan.py HUB_PORT APP_ID TOKEN OUT PLUG:PRINTER_PORT:BOOT_DELAY [PLUG:PRINTER_PORT:BOOT_DELAY ...]

One Maker API instance (APP_ID, TOKEN) shared by every plug, as on the real hub. Each plug powers
one printer whose port only opens BOOT_DELAY seconds after the plug is switched on, like a laser
printer on a smart plug. Each print connection is saved to OUT/<plug>/job-<n>.bin. The instance starts
out exposing the first plug only. Control endpoints:
  /_ctl/state             -> JSON counters, per plug under "plugs"
  /_ctl/devices/<a,b|->   -> the instance now exposes devices a,b (any ids, "-" for none)
  /_ctl/off               -> every plug off, printer ports close
  /_ctl/slow_on/<s>       -> "on" switches the plug at once but answers only after s seconds,
                             like a hub that is still busy after a reboot
"on" for a device the instance does not expose, or that is not a plug, is refused (404) and
counted in "rejected_on".
"""
import json
import os
import socket
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

HUB_PORT, APP_ID, TOKEN, OUT = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
plugs = {}
for spec in sys.argv[5:]:
    pid, port, boot_delay = spec.split(":")
    plugs[pid] = {"port": int(port), "boot_delay": float(boot_delay), "power": False,
                  "on_calls": 0, "jobs": 0}
    os.makedirs(f"{OUT}/{pid}", exist_ok=True)
state = {"list_calls": 0, "bad_token": 0, "rejected_on": 0, "slow_on": 0.0,
         "devices": list(plugs)[:1]}
listeners = {}
lock = threading.Lock()


def snapshot():
    with lock:
        s = dict(state, devices=list(state["devices"]))
        s["plugs"] = {pid: {k: p[k] for k in ("on_calls", "jobs", "power")} for pid, p in plugs.items()}
    return s


def printer_loop(pid, sock):
    while True:
        try:
            conn, _ = sock.accept()
        except OSError:
            return
        data = b""
        conn.settimeout(10)
        try:
            while True:
                chunk = conn.recv(65536)
                if not chunk:
                    break
                data += chunk
        except OSError:
            pass
        conn.close()
        if data:  # the backend's reachability probe connects and closes with no data
            with lock:
                plugs[pid]["jobs"] += 1
                n = plugs[pid]["jobs"]
            with open(f"{OUT}/{pid}/job-{n}.bin", "wb") as f:
                f.write(data)


def boot(pid):
    p = plugs[pid]
    time.sleep(p["boot_delay"])
    with lock:
        if not p["power"] or pid in listeners:
            return
        s = socket.socket()
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind(("127.0.0.1", p["port"]))
        s.listen(4)
        listeners[pid] = s
    threading.Thread(target=printer_loop, args=(pid, s), daemon=True).start()


class Hub(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def reply(self, code, body):
        raw = json.dumps(body).encode()
        try:
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)
        except (BrokenPipeError, ConnectionResetError):
            # A slow_on reply outlives curl's timeout: the client is gone, as intended.
            pass

    def do_GET(self):
        u = urlparse(self.path)
        parts = u.path.strip("/").split("/")
        if parts[0] == "_ctl":
            if parts[1] == "devices":
                with lock:
                    state["devices"] = [] if parts[2] == "-" else parts[2].split(",")
            elif parts[1] == "slow_on":
                with lock:
                    state["slow_on"] = float(parts[2])
            elif parts[1] == "off":
                with lock:
                    for pid, p in plugs.items():
                        p["power"] = False
                        s = listeners.pop(pid, None)
                        if s:
                            # shutdown() first: close() alone leaves a socket that is blocked in
                            # accept() listening on Linux. macOS refuses it (ENOTCONN), and
                            # close() alone is enough there.
                            try:
                                s.shutdown(socket.SHUT_RDWR)
                            except OSError:
                                pass
                            s.close()
            return self.reply(200, snapshot())
        prefix = ["apps", "api", APP_ID, "devices"]
        if parts[:4] != prefix:
            return self.reply(404, {"error": "no such path"})
        if parse_qs(u.query).get("access_token") != [TOKEN]:
            with lock:
                state["bad_token"] += 1
            return self.reply(401, {"error": "bad token"})
        if len(parts) == 4:
            with lock:
                state["list_calls"] += 1
                devs = [{"id": i, "name": "Plug", "label": f"plug {i}"} for i in state["devices"]]
            return self.reply(200, devs)
        if len(parts) == 6 and parts[5] == "on":
            pid = parts[4]
            with lock:
                if pid not in state["devices"] or pid not in plugs:
                    state["rejected_on"] += 1
                    pid = None
                else:
                    plugs[pid]["on_calls"] += 1
                    was = plugs[pid]["power"]
                    plugs[pid]["power"] = True
                slow = state["slow_on"]
            if pid is None:
                return self.reply(404, {"error": "device not found"})
            if not was:
                threading.Thread(target=boot, args=(pid,), daemon=True).start()
            time.sleep(slow)
            return self.reply(200, {"id": pid, "switch": "on"})
        return self.reply(404, {"error": "no such command"})


ThreadingHTTPServer(("127.0.0.1", HUB_PORT), Hub).serve_forever()
