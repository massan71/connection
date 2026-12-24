#!/bin/bash
# Checks Mac-to-Mac connections: independent groups side by side, then the speed-sensitive one alone.
set -uo pipefail
cd "$(dirname "$0")/.."
swift build --product ftpcheck | tail -1
BIN="$(swift build --show-bin-path)/ftpcheck"; T=$(mktemp -d); PORT=${PORT:-22650}; PIDS=(); FAILED=0
trap 'kill ${PIDS[@]} 2>/dev/null; rm -rf "$T"' EXIT
python3 scripts/test_tor_server.py $PORT "$T/cookie" 2>"$T/tor.log" & PIDS+=($!)
# A small timestamp authority made with openssl
( cd "$T"; openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=Test TSA" -keyout tsa.key -out tsa.crt -addext extendedKeyUsage=critical,timeStamping 2>/dev/null
  echo 01 > serial
  printf '[tsa]\ndefault_tsa=t\n[t]\nserial=%s/serial\nsigner_digest=sha256\ndefault_policy=1.2.3.4\ndigests=sha256\naccuracy=secs:1\ness_cert_id_alg=sha256\n' "$T" > tsa.cnf )
cat > "$T/tsa.py" <<'P'
import http.server, os, subprocess, sys
t = sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        open(t + "/q", "wb").write(self.rfile.read(int(self.headers["Content-Length"])))
        subprocess.run([os.environ.get("OPENSSL", "openssl"), "ts", "-reply", "-config", "tsa.cnf", "-queryfile", "q", "-signer", "tsa.crt", "-inkey", "tsa.key", "-out", "r"], cwd=t, check=True)
        d = open(t + "/r", "rb").read(); self.send_response(200); self.send_header("Content-Length", str(len(d))); self.end_headers(); self.wfile.write(d)
http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
P
python3 "$T/tsa.py" $((PORT + 2)) "$T" 2>"$T/tsa.log" & PIDS+=($!)
sleep 0.5
run() { TSA_URL=http://127.0.0.1:$((PORT + 2)) TSA_OUT="$T/token" FAKE_TOR=$PORT perl -e 'alarm shift; exec @ARGV' 100 "$BIN" peer $1 >"$T/$1.log" 2>&1; echo $? >"$T/$1.code"; }
show() { for g in "$@"; do echo "== peer: $g"; cat "$T/$g.log"; [ "$(cat "$T/$g.code")" = 0 ] || { echo "FAILED: $g (code $(cat "$T/$g.code"))"; FAILED=1; }; done; }
run security & A=$!; run files & B=$!; run handover & C=$!; run mailbox & D=$!; wait $A $B $C $D
show security files handover mailbox
if [ -f "$T/token" ]; then openssl ts -verify -digest "$(cat "$T/token.digest")" -in "$T/token" -CAfile "$T/tsa.crt" 2>&1 | head -3; else cat "$T/tsa.log"; fi
# Speed needs an optimized build and a quiet Mac.
swift build -c release --product ftpcheck --scratch-path "${CHECKS_BUILD:-.build/checks}" -Xswiftc -enable-testing -Xswiftc -DCHECKS | tail -1
BIN="$(swift build -c release --scratch-path "${CHECKS_BUILD:-.build/checks}" --show-bin-path)/ftpcheck"
run direct; show direct
exit $FAILED
