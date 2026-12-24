"""Stand-in for a tor service, tests only. usage: test_tor_server.py SOCKS_PORT COOKIE_FILE  (control port: SOCKS_PORT + 1)"""
import base64, os, socket, socketserver, struct, sys, threading
port, cookie = int(sys.argv[1]), sys.argv[2]
open(cookie, "wb").write(os.urandom(32)); onions = {}

class Control(socketserver.StreamRequestHandler):
    def handle(self):
        ok, mine = False, []
        for line in self.rfile:
            w = line.decode().split()
            if not w: continue
            if w[0] == "PROTOCOLINFO": r = f'250-PROTOCOLINFO 1\r\n250-AUTH METHODS=COOKIE,SAFECOOKIE COOKIEFILE="{cookie}"\r\n250-VERSION Tor="0.4"\r\n250 OK'
            elif w[0] == "AUTHENTICATE": ok = len(w) > 1 and w[1].lower() == open(cookie, "rb").read().hex(); r = "250 OK" if ok else "515 Bad"
            elif w[0] == "ADD_ONION" and ok:
                name = base64.b32encode(os.urandom(35)).decode().lower(); h, p = w[3].split(",")[1].split(":"); onions[name + ".onion"] = (h, int(p)); mine.append(name + ".onion"); r = f"250-ServiceID={name}\r\n250 OK"
            else: r = "510 no"
            self.wfile.write((r + "\r\n").encode())
        for m in mine: onions.pop(m, None)

def pump(a, b):
    try:
        while d := a.recv(65536): b.sendall(d)
    except OSError: pass
    for s in (a, b):
        try: s.shutdown(socket.SHUT_RDWR)
        except OSError: pass
class Socks(socketserver.BaseRequestHandler):
    def handle(self):
        r = self.request; n = r.recv(2)[1]; r.recv(n); r.sendall(b"\5\0")
        h = r.recv(4); assert h[3] == 3
        name = r.recv(r.recv(1)[0]).decode(); r.recv(2)
        if name not in onions: r.sendall(b"\5\4\0\1" + bytes(6)); return
        u = socket.create_connection(onions[name]); r.sendall(b"\5\0\0\1" + bytes(6))
        threading.Thread(target=pump, args=(r, u), daemon=True).start(); pump(u, r)
class S(socketserver.ThreadingTCPServer): allow_reuse_address = True; daemon_threads = True
threading.Thread(target=S(("127.0.0.1", port + 1), Control).serve_forever, daemon=True).start()
S(("127.0.0.1", port), Socks).serve_forever()
