"""In-memory S3 for tests only. Checks every signature with its own SigV4 code. usage: test_s3_server.py PORT"""
import base64, calendar, hashlib, hmac, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qsl, quote, quote_plus, unquote
from xml.sax.saxutils import escape
SECRET, objects, uploads = "topsecret/+key", {}, {}
H = lambda k, m: hmac.new(k, m.encode(), hashlib.sha256).digest()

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
class S3(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def reply(self, code, body="", headers={}):
        body = body if isinstance(body, bytes) else body.encode()
        self.send_response(code); self.send_header("Content-Length", str(len(body)))
        for k, v in headers.items(): self.send_header(k, v)
        self.end_headers(); self.wfile.write(body)
    def error(self, code, name): self.reply(code, f"<?xml version='1.0'?><Error><Code>{name}</Code><Message>{name} happened</Message></Error>")
    def good(self, path, query):
        q = dict(parse_qsl(query, True))
        if "X-Amz-Signature" in q:   # a link: signed in the address, only for reading, only for a while
            if self.command != "GET" or q["X-Amz-SignedHeaders"] != "host" or not 1 <= int(q["X-Amz-Expires"]) <= 604800: return False
            if time.time() > calendar.timegm(time.strptime(q["X-Amz-Date"], "%Y%m%dT%H%M%SZ")) + int(q["X-Amz-Expires"]): return False
            ak, day, region, svc, _ = q["X-Amz-Credential"].split("/"); sig = q.pop("X-Amz-Signature")
            c = "\n".join(["GET", quote(unquote(path), safe="/-_.~"), "&".join(sorted(f"{quote(k, safe='-_.~')}={quote(v, safe='-_.~')}" for k, v in q.items())), f"host:{self.headers['host']}\n", "host", "UNSIGNED-PAYLOAD"])
            s = "\n".join(["AWS4-HMAC-SHA256", q["X-Amz-Date"], f"{day}/{region}/{svc}/aws4_request", hashlib.sha256(c.encode()).hexdigest()])
            return hmac.compare_digest(H(H(H(H(H(("AWS4" + SECRET).encode(), day), region), svc), "aws4_request"), s).hex(), sig)
        a = dict(p.strip().split("=", 1) for p in self.headers["Authorization"].removeprefix("AWS4-HMAC-SHA256 ").split(","))
        ak, day, region, svc, _ = a["Credential"].split("/"); names = a["SignedHeaders"].split(";")
        if any(h.lower().startswith("x-amz-") and h.lower() not in names for h in self.headers): return False
        q = "&".join(sorted(f"{quote(k, safe='-_.~')}={quote(v, safe='-_.~')}" for k, v in parse_qsl(query, True)))
        c = "\n".join([self.command, quote(unquote(path), safe="/-_.~"), q, "".join(f"{n}:{self.headers[n].strip()}\n" for n in names), ";".join(names), self.headers["x-amz-content-sha256"]])
        s = "\n".join(["AWS4-HMAC-SHA256", self.headers["x-amz-date"], f"{day}/{region}/{svc}/aws4_request", hashlib.sha256(c.encode()).hexdigest()])
        k = H(H(H(H(("AWS4" + SECRET).encode(), day), region), svc), "aws4_request")
        return hmac.compare_digest(H(k, s).hex(), a["Signature"])
    def go(self):
        body = damage(self.rfile.read(int(self.headers.get("Content-Length") or 0)))
        path, _, query = self.path.partition("?"); q = dict(parse_qsl(query, True))
        if not self.good(path, query): return self.error(403, "SignatureDoesNotMatch")
        if self.command in ("PUT", "POST") and body and self.headers.get("Content-MD5") != base64.b64encode(hashlib.md5(body).digest()).decode(): return self.error(400, "BadDigest")
        _, bucket, *key = unquote(path).split("/", 2); key = key[0] if key else ""
        m = self.command
        if not bucket: return self.reply(200, "<R><Buckets><Bucket><Name>box</Name></Bucket></Buckets></R>")
        if bucket != "box": return self.error(404, "NoSuchBucket")
        if not key:
            p, d, start = q.get("prefix", ""), q.get("delimiter"), q.get("continuation-token", ""); items = {}
            for k in sorted(objects):
                if k.startswith(p):
                    i = k.find(d, len(p)) if d else -1
                    items[k[:i + 1] if i >= 0 else k] = i >= 0
            names = [n for n in sorted(items) if n > start]; page = names[:2]   # tiny pages, to test paging
            x = "".join(f"<CommonPrefixes><Prefix>{quote_plus(n, safe='/')}</Prefix></CommonPrefixes>" if items[n] else
                f"<Contents><Key>{quote_plus(n, safe='/')}</Key><Size>{len(objects[n])}</Size><LastModified>{time.strftime('%Y-%m-%dT%H:%M:%S.000Z', when(n, objects[n]))}</LastModified></Contents>" for n in page)
            more = len(names) > 2
            return self.reply(200, f"<ListBucketResult xmlns='x'><IsTruncated>{str(more).lower()}</IsTruncated>{f'<NextContinuationToken>{escape(page[-1])}</NextContinuationToken>' if more else ''}{x}</ListBucketResult>")
        if m == "POST" and "uploads" in q: uploads["id&1"] = {}; return self.reply(200, "<R><UploadId>id&amp;1</UploadId></R>")
        if m == "PUT" and "partNumber" in q: uploads[q["uploadId"]][int(q["partNumber"])] = body; return self.reply(200, headers={"ETag": '"e"'})
        if m == "POST": parts = uploads.pop(q["uploadId"]); objects[key] = b"".join(parts[i] for i in sorted(parts)); return self.reply(200, "<R/>")
        if m == "DELETE" and "uploadId" in q: uploads.pop(q["uploadId"], None); return self.reply(204)
        if m == "PUT" and "x-amz-copy-source" in self.headers:
            src = unquote(self.headers["x-amz-copy-source"]).split("/", 2)[2]
            if src not in objects: return self.error(404, "NoSuchKey")
            objects[key] = objects[src]; return self.reply(200, "<CopyObjectResult/>")
        if m == "PUT": objects[key] = body; return self.reply(200)
        if m == "DELETE": objects.pop(key, None); return self.reply(204)
        return self.reply(200, objects[key]) if key in objects else self.error(404, "NoSuchKey")
    do_GET = do_PUT = do_POST = do_DELETE = go
ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), S3).serve_forever()
