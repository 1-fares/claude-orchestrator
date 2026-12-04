#!/usr/bin/env python3
"""Fake GitHub API for tests/github-app-token.test.sh. Usage: fake-github-api.py <dir> [<parent pid>].

Serves on 127.0.0.1, port written to <dir>/port. For each installation <id> it reads
<dir>/inst.<id> ("<app id> <public key file>") and <dir>/mode.<id> (ok | 500 | 401).
POST /app/installations/<id>/access_tokens checks the Bearer JWT (RS256 signature with that
public key, iss = app id, exp - iat <= 600, not expired) and answers 201 with a token
ghs_fake<id>n<count>...; a bad JWT gets 401. GET /installation/repositories accepts
"token ghs_fake...". Every request is logged to <dir>/log as "<id> <mode> <result>".
It exits when <parent pid> is gone, so a killed test leaves no server behind.
"""
import base64, json, os, subprocess, sys, tempfile, threading, time
from http.server import BaseHTTPRequestHandler, HTTPServer

D = sys.argv[1]
PARENT = int(sys.argv[2]) if len(sys.argv) > 2 else 0
COUNT = {}

def b64d(s):
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))

def log(line):
    with open(os.path.join(D, "log"), "a") as f:
        f.write(line + "\n")

def read(name, default=""):
    try:
        with open(os.path.join(D, name)) as f:
            return f.read().strip()
    except OSError:
        return default

def jwt_ok(jwt, app_id, pub):
    try:
        h, p, s = jwt.split(".")
        head, body = json.loads(b64d(h)), json.loads(b64d(p))
    except Exception:
        return "malformed"
    if head.get("alg") != "RS256":
        return "alg"
    if str(body.get("iss")) != app_id:
        return "iss"
    if body["exp"] - body["iat"] > 600 or body["exp"] < time.time():
        return "exp"
    with tempfile.TemporaryDirectory(dir=D) as t:
        open(os.path.join(t, "d"), "wb").write((h + "." + p).encode())
        open(os.path.join(t, "s"), "wb").write(b64d(s))
        r = subprocess.run(["openssl", "dgst", "-sha256", "-verify", pub, "-signature", os.path.join(t, "s"), os.path.join(t, "d")], capture_output=True)
    return "ok" if r.returncode == 0 else "signature"

class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def send(self, code, obj):
        b = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def do_POST(self):
        parts = self.path.strip("/").split("/")
        if len(parts) != 4 or parts[:2] != ["app", "installations"] or parts[3] != "access_tokens":
            return self.send(404, {"message": "Not Found"})
        inst = parts[2]
        mode = read("mode." + inst, "ok")
        cfg = read("inst." + inst).split()
        auth = self.headers.get("Authorization", "")
        if len(cfg) != 2:
            log(f"{inst} {mode} unknown-installation")
            return self.send(404, {"message": "Not Found"})
        if mode == "500":
            log(f"{inst} {mode} 500")
            return self.send(500, {"message": "Server Error"})
        if not auth.startswith("Bearer "):
            log(f"{inst} {mode} no-bearer")
            return self.send(401, {"message": "A JSON web token could not be decoded"})
        v = jwt_ok(auth[7:], cfg[0], cfg[1])
        if v != "ok" or mode == "401":
            log(f"{inst} {mode} 401-{v}")
            return self.send(401, {"message": "A JSON web token could not be decoded"})
        COUNT[inst] = COUNT.get(inst, 0) + 1
        # Installation tokens can be several hundred characters long and contain "." and "-".
        tok = f"ghs_fake{inst}n{COUNT[inst]}.Ab-" + "x" * 360
        exp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() + 3600))
        log(f"{inst} {mode} 201")
        self.send(201, {"token": tok, "expires_at": exp, "permissions": {}})

    def do_GET(self):
        auth = self.headers.get("Authorization", "")
        if self.path.startswith("/installation/repositories") and auth.startswith("token ghs_fake"):
            log("- check 200")
            return self.send(200, {"total_count": 1, "repositories": [{"full_name": "Example-Org/app-a"}]})
        log("- check 401")
        self.send(401, {"message": "Bad credentials"})

def watch_parent():
    while True:
        time.sleep(1)
        try:
            os.kill(PARENT, 0)
        except OSError:
            os._exit(0)

if PARENT:
    threading.Thread(target=watch_parent, daemon=True).start()
srv = HTTPServer(("127.0.0.1", 0), H)
with open(os.path.join(D, "port.tmp"), "w") as f:
    f.write(str(srv.server_address[1]))
os.replace(os.path.join(D, "port.tmp"), os.path.join(D, "port"))
srv.serve_forever()
