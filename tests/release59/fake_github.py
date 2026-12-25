#!/usr/bin/env python3
"""Tiny fake of the GitHub releases API used by promote-to-stable.sh tests (stdlib only).
usage: fake_github.py <port-file> <state.json>   state: {"releases": {tag: {"id": n, "assets": [{"name","data"}]}}}
env FAIL_UPLOAD=<regex>: uploads whose name matches answer HTTP 500.   POST /sign/<tag> adds release-index.json(.sig).
GET /dump returns {tag: {name: size}} for assertions."""
import hashlib, itertools, json, os, re, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import urlparse, parse_qs
st = json.load(open(sys.argv[2])); rel = {}; nid = itertools.count(1000)
for tag, r in st["releases"].items():
    rel[tag] = {"id": r["id"], "assets": [{"id": next(nid), "name": a["name"], "data": a["data"].encode()} for a in r["assets"]]}
byid = {r["id"]: r for r in rel.values()}
fail = os.environ.get("FAIL_UPLOAD")
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def send(self, code, obj=None, raw=None):
        b = raw if raw is not None else json.dumps(obj if obj is not None else {}).encode()
        self.send_response(code); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def body(self):
        n = int(self.headers.get("Content-Length") or 0); return self.rfile.read(n) if n else b""
    def js(self, a, port):
        return {"id": a["id"], "name": a["name"], "size": len(a["data"]), "digest": "sha256:" + hashlib.sha256(a["data"]).hexdigest(),
                "url": "http://127.0.0.1:%d/dl/%d" % (port, a["id"])}
    def find(self, aid):
        for r in rel.values():
            for a in r["assets"]:
                if a["id"] == aid: return r, a
        return None, None
    def do_GET(self):
        u = urlparse(self.path); port = self.server.server_port; p = u.path
        m = re.match(r"/api/releases/tags/(.+)$", p)
        if m: return self.send(200, {"id": rel[m.group(1)]["id"]}) if m.group(1) in rel else self.send(404)
        m = re.match(r"/api/releases/(\d+)/assets$", p)
        if m:      # everything is on page 1
            if parse_qs(u.query).get("page", ["1"])[0] != "1": return self.send(200, [])
            return self.send(200, [self.js(a, port) for a in byid[int(m.group(1))]["assets"]])
        m = re.match(r"/dl/(\d+)$", p)
        if m:
            _, a = self.find(int(m.group(1))); return self.send(200, raw=a["data"]) if a else self.send(404)
        if p == "/dump": return self.send(200, {t: {a["name"]: len(a["data"]) for a in r["assets"]} for t, r in rel.items()})
        self.send(404)
    def do_DELETE(self):
        m = re.match(r"/api/releases/assets/(\d+)$", urlparse(self.path).path)
        r, a = self.find(int(m.group(1))) if m else (None, None)
        if a: r["assets"].remove(a); return self.send(204, raw=b"")
        self.send(404)
    def do_PATCH(self):
        m = re.match(r"/api/releases/assets/(\d+)$", urlparse(self.path).path)
        r, a = self.find(int(m.group(1))) if m else (None, None)
        if not a: return self.send(404)
        a["name"] = json.loads(self.body())["name"]; self.send(200, self.js(a, self.server.server_port))
    def do_POST(self):
        u = urlparse(self.path); data = self.body()
        m = re.match(r"/up/releases/(\d+)/assets$", u.path)
        if m:
            name = parse_qs(u.query)["name"][0]
            if fail and re.search(fail, name): return self.send(500, {"message": "injected failure"})
            r = byid[int(m.group(1))]
            if any(a["name"] == name for a in r["assets"]): return self.send(422, {"message": "already_exists"})
            a = {"id": next(nid), "name": name, "data": data}; r["assets"].append(a)
            return self.send(201, self.js(a, self.server.server_port))
        m = re.match(r"/sign/(.+)$", u.path)
        if m:
            r = rel[m.group(1)]
            for n in ("release-index.json", "release-index.json.sig"): r["assets"].append({"id": next(nid), "name": n, "data": b"signed-new"})
            return self.send(200, {})
        self.send(404)
srv = HTTPServer(("127.0.0.1", 0), H)
open(sys.argv[1], "w").write(str(srv.server_port)); srv.serve_forever()
