"""Minimal SOCKS5 proxy for tests; only it knows the name hidden.test. usage: test_socks_server.py PORT"""
import socket, socketserver, struct, sys, threading
class S(socketserver.BaseRequestHandler):
    def exact(self, n):
        d = b""
        while len(d) < n:
            p = self.request.recv(n - len(d))
            if not p: raise EOFError
            d += p
        return d
    def handle(self):
        c = self.request
        try:
            _, n = self.exact(2); self.exact(n); c.sendall(b"\5\0")
            _, _, _, kind = self.exact(4)
            host = socket.inet_ntoa(self.exact(4)) if kind == 1 else self.exact(self.exact(1)[0]).decode()
            port, = struct.unpack("!H", self.exact(2))
            if host != "hidden.test": print("LEAK or odd host", host, file=sys.stderr); c.sendall(b"\5\4\0\1" + bytes(6)); return
            u = socket.create_connection(("127.0.0.1", port)); c.sendall(b"\5\0\0\1" + bytes(6))
        except (EOFError, OSError): return
        def pump(a, b):
            try:
                while d := a.recv(65536): b.sendall(d)
                b.shutdown(socket.SHUT_WR)
            except OSError: pass
        t = threading.Thread(target=pump, args=(c, u)); t.start(); pump(u, c); t.join(); u.close()
class T(socketserver.ThreadingTCPServer): allow_reuse_address = daemon_threads = True
T(("127.0.0.1", int(sys.argv[1])), S).serve_forever()
