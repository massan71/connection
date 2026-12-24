#!/bin/bash
# Runs the FTP/FTPS checks against scripts/test_ftp_server.py on localhost.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build --product ftpcheck
BIN="$(swift build --show-bin-path)/ftpcheck"; T=$(mktemp -d); PORT=${PORT:-22121}; PID=
trap '[ -n "$PID" ] && kill $PID 2>/dev/null; rm -rf "$T"' EXIT
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=127.0.0.1 -keyout "$T/key" -out "$T/cert" 2>/dev/null
"$BIN" parse; echo "== local"; "$BIN" local; echo "== encrypted folder"; "$BIN" vault; echo "== Anti-Tamper"; "$BIN" antitamper; echo "== terminal screen"; "$BIN" screen
for MODE in plain plain-list explicit implicit; do
  echo "== $MODE"; mkdir -p "$T/$MODE"
  python3 scripts/test_ftp_server.py $PORT "$T/$MODE" "$T/cert" "$T/key" $MODE 2>"$T/log" & PID=$!
  sleep 1
  "$BIN" ftp $PORT $MODE || { cat "$T/log"; exit 1; }
  kill $PID; wait $PID 2>/dev/null || true; PID=; PORT=$((PORT + 1))
done
