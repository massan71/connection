"""Small WebDAV server for tests only. usage: test_dav_server.py PORT ROOT"""
import base64, hashlib, os, shutil, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import quote, unquote, urlparse
ROOT, BASE = os.path.realpath(sys.argv[2]), "/remote.php/my files"
AUTH = "Basic " + base64.b64encode("tester:s3cret pä:ss@".encode()).decode()
hurt = set()
def damage(body):
    """The first time a sizeable upload arrives, one byte is wrong: uploads must notice and send it again."""
    k = hashlib.md5(body[500:-100]).digest()
    if len(body) < 2000 or k in hurt: return body
    hurt.add(k); m = len(body) // 2; return body[:m] + bytes([body[m] ^ 1]) + body[m + 1:]
class DAV(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def reply(self, code, body=b""):
        self.send_response(code); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def real(self, url):
        p = unquote(urlparse(url).path); assert p.startswith(BASE), p
        return os.path.normpath(ROOT + p[len(BASE):])
    def go(self):
        body = damage(self.rfile.read(int(self.headers.get("Content-Length") or 0)))
        if self.headers.get("Authorization") != AUTH: return self.reply(401)
        p, m = self.real(self.path), self.command
        if m == "PUT":
            if not os.path.isdir(os.path.dirname(p)): return self.reply(409)
            open(p, "wb").write(body); return self.reply(201)
        if m == "MKCOL":
            if os.path.exists(p): return self.reply(405)
            os.mkdir(p); return self.reply(201)
        if not os.path.exists(p): return self.reply(404)
        if m == "GET": return self.reply(200, open(p, "rb").read())
        if m == "DELETE": shutil.rmtree(p) if os.path.isdir(p) else os.remove(p); return self.reply(204)
        if m == "MOVE":
            d = self.real(self.headers["Destination"])
            if os.path.exists(d) and self.headers["Overwrite"] == "F": return self.reply(412)
            os.rename(p, d); return self.reply(201)
        if m == "PROPFIND":
            x = "<?xml version='1.0'?><D:multistatus xmlns:D='DAV:'>"
            for i, n in enumerate([""] + (sorted(os.listdir(p)) if os.path.isdir(p) else [])):
                f = os.path.join(p, n) if n else p; d = os.path.isdir(f); rel = os.path.relpath(f, ROOT)
                h = quote(BASE + ("" if rel == "." else "/" + rel)) + ("/" if d else "")
                if i % 2: h = f"http://{self.headers['Host']}{h}"      # both styles are allowed
                kind = "<D:resourcetype><D:collection/></D:resourcetype>" if d else f"<D:resourcetype/><D:getcontentlength>{os.path.getsize(f)}</D:getcontentlength>"
                x += f"<D:response><D:href>{h}</D:href><D:propstat><D:prop>{kind}<D:getlastmodified>{time.strftime('%a, %d %b %Y %H:%M:%S GMT', time.gmtime(os.path.getmtime(f)))}</D:getlastmodified></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
            return self.reply(207, (x + "</D:multistatus>").encode())
    do_GET = do_PUT = do_DELETE = do_MKCOL = do_MOVE = do_PROPFIND = go
ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), DAV).serve_forever()
