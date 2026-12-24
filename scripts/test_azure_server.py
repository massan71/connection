"""In-memory Azure Blob Storage for tests only; checks every signature with its own code. usage: test_azure_server.py PORT"""
import base64, calendar, hashlib, hmac, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qsl, unquote, urlparse
from xml.sax.saxutils import escape
KEY, blobs, blocks, copies = b"azure test key", {}, {}, {}   # name -> (bytes, is_folder)
seen = {}
def when(key, data):
    """When this version of a file was first listed, in seconds. Real services keep a file's date until it's replaced."""
    if key not in seen or seen[key][0] is not data: seen[key] = (data, time.time())
    return time.gmtime(seen[key][1])
hurt = set()
def damage(body):
    """The first time a sizeable upload arrives, one byte is wrong: uploads must notice and send it again."""
    k = hashlib.md5(body[500:-100]).digest()
    if len(body) < 2000 or k in hurt: return body
    hurt.add(k); m = len(body) // 2; return body[:m] + bytes([body[m] ^ 1]) + body[m + 1:]
class Azure(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def reply(self, code, body=b"", headers={}):
        body = body if isinstance(body, bytes) else body.encode()
        self.send_response(code); self.send_header("Content-Length", str(len(body)))
        for k, v in headers.items(): self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD": self.wfile.write(body)
    def error(self, code, name): self.reply(code, f"<?xml version='1.0'?><Error><Code>{name}</Code><Message>{name} happened\nRequestId:1</Message></Error>")
    def good(self, path, q):
        if "sig" in q:   # a link to one blob
            if self.command != "GET" or q["sp"] != "r" or q["sr"] != "b" or time.time() > calendar.timegm(time.strptime(q["se"], "%Y-%m-%dT%H:%M:%SZ")): return False
            s = "\n".join([q["sp"], q.get("st", ""), q["se"], "/blob/acct" + unquote(path), "", "", q["spr"], q["sv"], q["sr"]] + [""] * 7)
            return q["sig"] == base64.b64encode(hmac.new(KEY, s.encode(), hashlib.sha256).digest()).decode()
        h = self.headers; n = h.get("Content-Length", ""); n = "" if n == "0" else n
        s = "\n".join([self.command, "", "", n, h.get("Content-MD5", ""), h.get("Content-Type", ""), "", "", "", "", "", h.get("Range", "")]) + "\n"
        s += "".join(f"{k}:{v}\n" for k, v in sorted((k.lower(), v.strip()) for k, v in h.items() if k.lower().startswith("x-ms-")))
        s += "/acct" + path + "".join(f"\n{k.lower()}:{v}" for k, v in sorted(q.items()))
        return h.get("Authorization") == "SharedKey acct:" + base64.b64encode(hmac.new(KEY, s.encode(), hashlib.sha256).digest()).decode()
    def go(self):
        body = damage(self.rfile.read(int(self.headers.get("Content-Length") or 0)))
        path, _, query = self.path.partition("?"); q = dict(parse_qsl(query, True)); h = self.headers; m = self.command
        if not self.good(path, q): return self.error(403, "AuthenticationFailed")
        if self.command in ("PUT", "POST") and body and self.headers.get("Content-MD5") != base64.b64encode(hashlib.md5(body).digest()).decode(): return self.error(400, "Md5Mismatch")
        _, box, *name = unquote(path).split("/", 2); name = name[0] if name else ""
        date = lambda k: time.strftime("%a, %d %b %Y %H:%M:%S GMT", when(k, blobs[k]))
        if not box: return self.reply(200, "<EnumerationResults><Containers><Container><Name>box</Name></Container></Containers><NextMarker/></EnumerationResults>")
        if box != "box": return self.error(404, "ContainerNotFound")
        if not name:
            p, d = q.get("prefix", ""), q.get("delimiter"); items = {}
            for k in blobs:
                if k.startswith(p):
                    i = k.find(d, len(p)) if d else -1
                    if i >= 0: items[k[:i + 1]] = None
                    else: items[k] = blobs[k]
            left = sorted(k for k in items if k > q.get("marker", "")); x = ""
            for k in left[:2]:
                x += f"<BlobPrefix><Name>{escape(k)}</Name></BlobPrefix>" if items[k] is None else (f"<Blob><Name>{escape(k)}</Name><Properties><Last-Modified>{date(k)}</Last-Modified>"
                    f"<Content-Length>{len(items[k][0])}</Content-Length></Properties>{'<Metadata><hdi_isfolder>true</hdi_isfolder></Metadata>' if items[k][1] and 'metadata' in q.get('include', '') else ''}</Blob>")
            return self.reply(200, "\ufeff<?xml version='1.0' encoding='utf-8'?>" + f"<EnumerationResults><Blobs>{x}</Blobs><NextMarker>{escape(left[1]) if len(left) > 2 else ''}</NextMarker></EnumerationResults>")
        if m == "PUT" and q.get("comp") == "block": blocks.setdefault(name, {})[q["blockid"]] = body; return self.reply(201)
        if m == "PUT" and q.get("comp") == "blocklist":
            ids = [s.split("<")[0] for s in body.decode().split("<Uncommitted>")[1:]]; b = blocks.pop(name)
            blobs[name] = (b"".join(b[i] for i in ids), False); return self.reply(201)
        if m == "PUT" and "x-ms-copy-source" in h:
            src = unquote(urlparse(h["x-ms-copy-source"]).path).split("/", 2)[2]
            if src not in blobs: return self.error(404, "CannotVerifyCopySource")
            blobs[name] = tuple(list(blobs[src])); return self.reply(202, headers={"x-ms-copy-status": "pending"})
        if m == "PUT":
            if h.get("x-ms-blob-type") != "BlockBlob": return self.error(400, "MissingRequiredHeader")
            blobs[name] = (body, h.get("x-ms-meta-hdi_isfolder") == "true"); return self.reply(201)
        if name not in blobs: return self.error(404, "BlobNotFound")
        if m == "DELETE": del blobs[name]; return self.reply(202)
        if m == "HEAD": return self.reply(200, headers={"x-ms-copy-status": "success"})
        d = blobs[name][0]
        if r := h.get("x-ms-range"): a, b = map(int, r[6:].split("-")); return self.reply(206, d[a:b + 1])
        self.reply(200, d)
    do_GET = do_PUT = do_DELETE = do_HEAD = go
ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Azure).serve_forever()
