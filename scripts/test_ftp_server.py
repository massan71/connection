"""Tiny FTP server for tests only: localhost, stdlib only.
usage: test_ftp_server.py PORT ROOT CERT KEY MODE   MODE: plain | explicit | implicit; add "-list" to disable MLSD
"""
import os, shutil, socket, socketserver, ssl, sys, time

port, root, cert, key, mode = int(sys.argv[1]), os.path.realpath(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5]
no_mlsd = mode.endswith("-list"); mode = mode.removesuffix("-list")
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); ctx.load_cert_chain(cert, key)

class Handler(socketserver.BaseRequestHandler):
    def say(self, t): self.request.sendall((t + "\r\n").encode())
    def real(self, p):
        v = os.path.normpath(os.path.join(self.cwd, p)); v = "/" + v.lstrip("/")
        return v, root + v
    def data(self):
        c, _ = self.pasv.accept(); self.pasv.close()
        return ctx.wrap_socket(c, server_side=True) if self.prot else c
    def finish_data(self, c):
        if self.prot:
            try: c.unwrap()
            except (OSError, ssl.SSLError): pass
        c.close(); self.say("226 Done")
    def handle(self):
        self.cwd, self.prot, self.user, self.auth, self.rnfr, self.pasv = "/", mode == "implicit", None, False, None, None
        if mode == "implicit": self.request = ctx.wrap_socket(self.request, server_side=True)
        self.say("220 test"); buf = b""
        while True:
            while b"\r\n" not in buf:
                try: d = self.request.recv(4096)
                except OSError: return
                if not d: return
                buf += d
            line, buf = buf.split(b"\r\n", 1)
            cmd, _, arg = line.decode().partition(" "); cmd = cmd.upper()
            try:
                if self.run(cmd, arg): return
            except FileNotFoundError: self.say("550 No such file or directory")
            except OSError as e: self.say("550 " + e.strerror)
    def run(self, cmd, a):
        if cmd == "AUTH":
            if mode != "explicit": return self.say("502 No TLS here")
            self.say("234 Go"); self.request = ctx.wrap_socket(self.request, server_side=True); return
        if cmd == "QUIT": self.say("221 Bye"); return True
        if cmd == "USER": self.user = a; return self.say("331 Password?")
        if cmd == "PASS":
            self.auth = self.user == "anonymous" or (self.user, a) == ("tester", "s3cret pä:ss@"); return self.say("230 Hi" if self.auth else "530 Login incorrect")
        if cmd == "PBSZ": return self.say("200 ok")
        if cmd == "PROT": self.prot = a == "P"; return self.say("200 ok")
        if not self.auth: return self.say("530 Log in first")
        v, r = self.real(a)
        if cmd == "PWD": self.say('257 "%s"' % self.cwd)
        elif cmd == "TYPE": self.say("200 ok")
        elif cmd == "CWD":
            if os.path.isdir(r): self.cwd = v; self.say("250 ok")
            else: self.say("550 No such directory")
        elif cmd in ("EPSV", "PASV"):
            self.pasv = socket.create_server(("127.0.0.1", 0)); p = self.pasv.getsockname()[1]
            self.say(f"229 ok (|||{p}|)" if cmd == "EPSV" else f"227 ok (127,0,0,1,{p >> 8},{p & 255})")
        elif cmd == "MLSD" and not no_mlsd or cmd == "LIST":
            out = "type=cdir; .\r\ntype=file;size=1; ../evil\r\n" if cmd == "MLSD" else "total 1\r\n"
            for n in sorted(os.listdir(r)):
                s = os.lstat(os.path.join(r, n)); d = os.path.isdir(os.path.join(r, n)); g = time.gmtime(s.st_mtime)
                if cmd == "MLSD": out += "type=%s;size=%d;modify=%s; %s\r\n" % ("dir" if d else "file", s.st_size, time.strftime("%Y%m%d%H%M%S", g), n)
                else: out += "%s 1 u g %d %s %s\r\n" % ("drwxr-xr-x" if d else "-rw-r--r--", s.st_size, time.strftime("%b %d %H:%M", g), n)
            self.say("150 ok"); c = self.data(); c.sendall(out.encode()); self.finish_data(c)
        elif cmd == "SIZE": self.say("213 %d" % os.path.getsize(r))
        elif cmd == "RETR":
            with open(r, "rb") as f:
                self.say("150 ok"); c = self.data(); c.sendall(f.read()); self.finish_data(c)
        elif cmd == "STOR":
            with open(r, "wb") as f:
                self.say("150 ok"); c = self.data()
                while d := c.recv(65536): f.write(d)
            self.finish_data(c)
        elif cmd == "MKD": os.mkdir(r); self.say("257 ok")
        elif cmd == "RMD": os.rmdir(r); self.say("250 ok")
        elif cmd == "DELE": os.remove(r); self.say("250 ok")
        elif cmd == "RNFR": os.lstat(r); self.rnfr = r; self.say("350 to?")
        elif cmd == "RNTO": os.rename(self.rnfr, r); self.say("250 ok")
        else: self.say("502 Not implemented")

class Server(socketserver.ThreadingTCPServer): allow_reuse_address = True; daemon_threads = True
Server(("127.0.0.1", port), Handler).serve_forever()
