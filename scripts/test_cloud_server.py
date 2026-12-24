"""In-memory stand-ins for the Dropbox, OneDrive and Google Drive APIs, for tests only.
They follow the providers' documented behaviour but are not the real thing. usage: test_cloud_server.py PORT"""
import base64, hashlib, itertools, json, posixpath, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qsl, unquote
PORT = int(sys.argv[1]); BASE = f"http://127.0.0.1:{PORT}"
seen = {}
def when(key, data):
    """When this version of a file was first listed, in seconds. Real services keep a file's date until it's replaced."""
    if key not in seen or seen[key][0] is not data: seen[key] = (data, time.time())
    return time.gmtime(seen[key][1])
date = lambda key, data: time.strftime("%Y-%m-%dT%H:%M:%SZ", when(key, data))
tree = {"/dbx": {}, "/od": {}}      # path -> None (folder) or bytes
sessions, tokens, count = {}, {"n": 0, "refresh": "r0", "valid": None}, itertools.count(1)
gfiles = {"root": dict(name="", mimeType="application/vnd.google-apps.folder", parents=[], data=None)}
bfiles = {}
links = {}
G = "application/vnd.google-apps."

hurt = set()
def damage(body):
    """The first time a sizeable upload arrives, one byte is wrong: uploads must notice and send it again."""
    k = hashlib.md5(body[500:-100]).digest()
    if len(body) < 2000 or k in hurt: return body
    hurt.add(k); m = len(body) // 2; return body[:m] + bytes([body[m] ^ 1]) + body[m + 1:]
def quickxor(d):
    n = 0
    for i, b in enumerate(d): k = i * 11 % 160; v = b << k; n ^= (v & ((1 << 160) - 1)) | (v >> 160)
    return base64.b64encode((n ^ (len(d) << 96)).to_bytes(20, "little")).decode()
def dbxhash(d): return hashlib.sha256(b"".join(hashlib.sha256(d[i:i + (4 << 20)]).digest() for i in range(0, len(d), 4 << 20))).hexdigest()
class API(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def reply(self, code, body=b"", headers={}):
        if not isinstance(body, bytes): body = json.dumps(body).encode()
        self.send_response(code); self.send_header("Content-Length", str(len(body)))
        for k, v in headers.items(): self.send_header(k, v)
        self.end_headers(); self.wfile.write(body)
    def go(self):
        self.body = damage(self.rfile.read(int(self.headers.get("Content-Length") or 0)))
        path, _, query = self.path.partition("?"); self.q = dict(parse_qsl(query, True))
        self.path_ = unquote(path); auth = self.headers.get("Authorization")
        if path.startswith("/dbx-link/"): return self.reply(400 if auth else 200, links[path[10:]])
        if path == "/token": return self.token(dict(parse_qsl(self.body.decode(), True)))
        if path.startswith("/od-upload/") or path.startswith("/blob/"):
            if auth: return self.reply(400, {"error": {"message": "token leaked to upload link"}})
        elif auth != f"Bearer {tokens['valid']}": return self.reply(401, {"error": {"message": "expired"}, "error_summary": "expired_access_token/"})
        # every token dies after 7 requests, to test renewal
        tokens["left"] = tokens.get("left", 7) - 1
        if tokens["left"] <= 0: tokens["valid"] = None
        for p in ("boxup", "box", "sp", "dbx", "od-upload", "od", "g", "gup", "gput"):
            if path.startswith(f"/{p}/"): return getattr(self, p.replace("-", "_"))(self.path_[len(p) + 1:])
        self.reply(404, {})
    def token(self, f):
        if f["grant_type"] == "authorization_code":
            want = base64.urlsafe_b64encode(hashlib.sha256(f["code_verifier"].encode()).digest()).decode().rstrip("=")
            ok = f["code"] == "code-" + want; return self.reply(200, {"access_token": "x", "refresh_token": "signed-in"}) if ok else self.reply(400, {"error": "invalid_grant"})
        if f["refresh_token"] != tokens["refresh"]: return self.reply(400, {"error": "invalid_grant"})
        tokens["n"] += 1; tokens.update(valid=f"t{tokens['n']}", refresh=f"r{tokens['n']}", left=7)   # old refresh token dies too
        self.reply(200, {"access_token": tokens["valid"], "refresh_token": tokens["refresh"], "expires_in": 3600})
    # --- helpers for path-based services
    def kids(self, t, d): return sorted(k for k in t if posixpath.dirname(k) == (d or "/"))
    def drop(self, t, p): [t.pop(k) for k in list(t) if k == p or k.startswith(p + "/")]
    def move(self, t, a, b):
        for k in [k for k in t if k == a or k.startswith(a + "/")]: t[b + k[len(a):]] = t.pop(k)
    # --- Dropbox
    def dbx(self, r):
        t = tree["/dbx"]; arg = self.headers.get("Dropbox-API-Arg"); a = json.loads(arg if arg else self.body or b"{}")
        bad = lambda s: self.reply(409, {"error_summary": s}); p = a.get("path")
        ent = lambda k: {".tag": "folder", "name": posixpath.basename(k)} if t[k] is None else {".tag": "file", "name": posixpath.basename(k), "size": len(t[k]), "server_modified": date("dbx" + k, t[k])}
        if p == "/": return self.reply(400, b"path must be empty for root")
        if r.startswith("/files/list_folder"):
            if r.endswith("continue"): p, n = json.loads(a["cursor"])
            else: n = 0
            if p and p not in t: return bad("path/not_found/..")
            k = self.kids(t, p); return self.reply(200, {"entries": [ent(x) for x in k[n:n + 2]], "has_more": len(k) > n + 2, "cursor": json.dumps([p, n + 2])})
        if r == "/files/get_temporary_link":
            if t.get(p) is None: return bad("path/not_found/..")
            links[f"l{len(links)}"] = t[p]; return self.reply(200, {"metadata": ent(p), "link": f"{BASE}/dbx-link/l{len(links) - 1}"})
        if r == "/files/create_folder_v2":
            if p in t: return bad("path/conflict/folder/")
            t[p] = None; return self.reply(200, {})
        if r == "/files/move_v2": self.move(t, a["from_path"], a["to_path"]); return self.reply(200, {})
        if r == "/files/delete_v2": self.drop(t, p); return self.reply(200, {})
        if r == "/files/download": return self.reply(200, t[p]) if p in t else bad("path/not_found/..")
        if r == "/files/upload": t[p] = self.body; return self.reply(200, {"content_hash": dbxhash(t[p])})
        if r.endswith("start"): sessions["s"] = self.body; return self.reply(200, {"session_id": "s"})
        if a["cursor"]["offset"] != len(sessions["s"]): return bad("incorrect_offset")
        sessions["s"] += self.body
        if r.endswith("finish"): t[a["commit"]["path"]] = d = sessions.pop("s"); return self.reply(200, {"content_hash": dbxhash(d)})
        self.reply(200, {})
    # --- SharePoint: site lookup, then the same calls as OneDrive
    def sp(self, r):
        if r == "/sites/contoso.sharepoint.com:/sites/Team": return self.reply(200, {"id": "contoso,1,2"})
        if r == "/sites/contoso,1,2/drives": return self.reply(200, {"value": [{"id": "b!D", "name": "Documents"}]})
        if r.startswith("/drives/b!D/"): return self.od(r[len("/drives/b!D"):])
        self.reply(404, {"error": {"message": "itemNotFound"}})
    # --- Box
    def box(self, r):
        m = self.command; j = json.loads(self.body or b"{}"); _, kind, *i = r.split("/")
        bad = lambda c, s: self.reply(c, {"message": s})
        taken = lambda n, p, me=None: any(f["name"] == n and f["parent"] == p and k != me for k, f in bfiles.items())
        if m == "POST":
            if taken(j["name"], j["parent"]["id"]): return bad(409, "Item with the same name already exists")
            k = f"9{next(count)}"; bfiles[k] = dict(name=j["name"], parent=j["parent"]["id"], data=None); return self.reply(201, {"id": k})
        if len(i) == 2 and i[1] == "items":
            ids = [k for k, f in bfiles.items() if f["parent"] == i[0]]; n = int(self.q.get("marker") or 0)
            out = [dict(id=k, name=bfiles[k]["name"], modified_at=date("box" + k, bfiles[k]["data"]).replace("Z", "-00:00"), **({"type": "folder"} if bfiles[k]["data"] is None else {"type": "file", "size": len(bfiles[k]["data"])})) for k in ids[n:n + 2]]
            return self.reply(200, {"entries": out, "next_marker": str(n + 2) if len(ids) > n + 2 else ""})
        if i[0] not in bfiles: return bad(404, "Not Found")
        if (bfiles[i[0]]["data"] is None) != (kind == "folders"): return bad(404, "wrong kind")
        if m == "PUT":
            bfiles[i[0]]["name"] = j["name"]
            if "parent" in j: bfiles[i[0]]["parent"] = j["parent"]["id"]
            return self.reply(200, {})
        if m == "DELETE":
            gone = {i[0]}
            while more := {k for k, f in bfiles.items() if f["parent"] in gone} - gone: gone |= more
            for k in gone: del bfiles[k]
            return self.reply(204)
        sessions["blob"] = bfiles[i[0]]["data"]; self.reply(302, headers={"Location": f"http://localhost:{PORT}/blob/x"})
    def boxup(self, r):
        sha = lambda d: "sha=" + base64.b64encode(hashlib.sha1(d).digest()).decode()
        def store(i, name, parent, d):
            if i: bfiles[i]["data"] = d
            elif any(f["name"] == name and f["parent"] == parent for f in bfiles.values()): return self.reply(409, {})
            else: bfiles[f"9{next(count)}"] = dict(name=name, parent=parent, data=d)
            self.reply(201, {"entries": [{"sha1": hashlib.sha1(d).hexdigest()}]})
        if r.startswith("/s/"):
            s = sessions["box"]
            if r.endswith("commit"):
                d = b"".join(p for p in s["parts"]); assert self.headers["Digest"] == sha(d) and len(d) == s["size"]
                if not s.get("waited"): s["waited"] = 1; return self.reply(202, headers={"Retry-After": "0.1"})
                return store(s["id"], s["name"], s["parent"], d)
            if self.headers["Digest"] != sha(self.body): return self.reply(412, {"message": "digest mismatch"})
            s["parts"].append(self.body)
            return self.reply(200, {"part": {"part_id": str(len(s["parts"])), "size": len(self.body)}})
        parts = r.split("/")[2:]; i = parts[0] if len(parts) == 2 else None
        if r.endswith("upload_sessions"):
            j = json.loads(self.body); sessions["box"] = dict(id=i, name=j["file_name"], parent=j.get("folder_id"), size=j["file_size"], parts=[])
            u = f"{BASE}/boxup/s/1"; return self.reply(201, {"part_size": 1_000_000, "session_endpoints": {"upload_part": u, "commit": u + "/commit", "abort": u}})
        b = b"--" + self.headers["Content-Type"].split("boundary=")[1].encode()
        a, f = [p.split(b"\r\n\r\n", 1)[1][:-2] for p in self.body.split(b)[1:3]]; a = json.loads(a)
        store(i, a["name"], a["parent"]["id"], f)
    # --- OneDrive
    def od(self, r):
        t = tree["/od"]; bad = lambda c, s: self.reply(c, {"error": {"message": s}}); m = self.command
        item = lambda d: {"size": len(d), "file": {"hashes": {"quickXorHash": quickxor(d)}}}
        if r.startswith("/root:"): p, _, act = r[6:].partition(":/")
        else: p, act = "", r[6:]
        if p and p not in t and not (act == "createUploadSession" or m == "PUT"): return bad(404, "Item does not exist")
        j = json.loads(self.body) if self.body and act != "content" else {}
        if act == "children" and m == "GET":
            n = int(self.q.get("skip", 0)); k = self.kids(t, p)
            v = [dict(name=posixpath.basename(x), lastModifiedDateTime=date("od" + x, t[x]), **({"folder": {}} if t[x] is None else {"size": len(t[x])})) for x in k[n:n + 2]]
            more = {"@odata.nextLink": f"{BASE}{self.path.partition('?')[0]}?skip={n + 2}"} if len(k) > n + 2 else {}
            return self.reply(200, {"value": v, **more})
        if act == "children":
            if f"{p}/{j['name']}" in t: return bad(409, "Name already exists")
            t[f"{p}/{j['name']}"] = None; return self.reply(201, {})
        if act == "createUploadSession": sessions["od"] = (p, b""); return self.reply(200, {"uploadUrl": f"{BASE}/od-upload/x?sig=1"})
        if act == "content" and m == "PUT": t[p] = self.body; return self.reply(201, item(t[p]))
        if act == "content": sessions["blob"] = t[p]; return self.reply(302, headers={"Location": f"http://localhost:{PORT}/blob/x"})
        if m == "GET" and not act: return self.reply(200, item(t[p]))
        if m == "PATCH": self.move(t, p, posixpath.join(posixpath.dirname(p), j["name"])); return self.reply(200, {})
        if m == "DELETE": self.drop(t, p); return self.reply(204)
    def od_upload(self, r):
        p, d = sessions["od"]; rng, total = self.headers["Content-Range"].removeprefix("bytes ").split("/")
        a, b = map(int, rng.split("-")); assert a == len(d) and b - a + 1 == len(self.body); d += self.body; sessions["od"] = (p, d)
        if len(d) == int(total): tree["/od"][p] = d; return self.reply(201, {})   # no checksum here: the app has to ask
        assert len(self.body) % 327680 == 0; self.reply(202, {})
    # --- Google Drive
    def g(self, r):
        m = self.command; j = json.loads(self.body or b"{}"); parts = r.split("/")[2:]
        if not parts and m == "GET":
            parent = self.q["q"].split("'")[1]; ids = [i for i, f in gfiles.items() if parent in f["parents"] and not f.get("trashed")]
            n = int(self.q.get("pageToken", 0)); out = []
            for i in ids[n:n + 2]:
                f = gfiles[i]; o = dict(id=i, name=f["name"], mimeType=f["mimeType"], modifiedTime=date("g" + i, f["data"]))
                if f["data"] is not None and not f["mimeType"].startswith(G): o["size"] = str(len(f["data"]))
                out.append(o)
            return self.reply(200, {"files": out, **({"nextPageToken": str(n + 2)} if len(ids) > n + 2 else {})})
        if not parts: i = f"id{next(count)}"; gfiles[i] = dict(name=j["name"], mimeType=j["mimeType"], parents=j["parents"], data=None); return self.reply(200, {"id": i})
        f = gfiles[parts[0]]
        if m == "PATCH": f.update(j); return self.reply(200, {})
        if len(parts) == 2: return self.reply(200, b"exported as " + self.q["mimeType"].encode())
        if f["mimeType"].startswith(G): return self.reply(403, {"error": {"message": "Only files with binary content can be downloaded"}})
        self.reply(200, f["data"])
    def gup(self, r):
        j = json.loads(self.body or b"{}"); parts = r.split("/")[2:]; k = str(next(count)); sessions[k] = (parts[0] if parts else None, j)
        self.reply(200, headers={"Location": f"{BASE}/gput/{k}"})
    def gput(self, r):
        i, j = sessions.pop(r[1:])
        if i: gfiles[i]["data"] = self.body
        else: gfiles[f"id{next(count)}"] = dict(name=j["name"], mimeType="application/octet-stream", parents=j["parents"], data=self.body)
        self.reply(200, {"md5Checksum": hashlib.md5(self.body).hexdigest()})
    def do_GET(self):
        if self.path.startswith("/blob/"):
            if self.headers.get("Authorization"): return self.reply(400, {"error": {"message": "token leaked on redirect"}})
            return self.reply(200, sessions["blob"])
        if self.path == "/seed":
            for n, t in (("Plan", G + "document"), ("twin.txt", "text/plain"), ("twin.txt", "text/plain"), ("a/b", "text/plain")):
                gfiles[f"id{next(count)}"] = dict(name=n, mimeType=t, parents=["root"], data=n.encode())
            return self.reply(200)
        self.go()
    do_PUT = do_POST = do_DELETE = do_PATCH = go
ThreadingHTTPServer(("127.0.0.1", PORT), API).serve_forever()
