#!/bin/bash
# Runs the FTP/FTPS checks against scripts/test_ftp_server.py on localhost. The parts don't share anything, so they run side by side.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build --product ftpcheck
BIN="$(swift build --show-bin-path)/ftpcheck"; T=$(mktemp -d); PORT=${PORT:-22121}
trap 'for P in "$T"/*.pid; do [ -f "$P" ] && kill "$(cat "$P")" 2>/dev/null; done; rm -rf "$T"' EXIT
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=127.0.0.1 -keyout "$T/key" -out "$T/cert" 2>/dev/null
server() {   # mode port
  mkdir -p "$T/$1"
  python3 scripts/test_ftp_server.py $2 "$T/$1" "$T/cert" "$T/key" $1 2>"$T/$1.log" & echo $! >"$T/$1.pid"
  sleep 1
  "$BIN" ftp $2 $1 || { cat "$T/$1.log"; return 1; }
}
NAMES=() JOBS=()
part() { local N=$1; shift; "$@" >"$T/$N.out" 2>&1 & NAMES+=("$N") JOBS+=($!); }
for C in parse local vault antitamper screen; do part $C "$BIN" $C; done
for MODE in plain plain-list explicit implicit; do part $MODE server $MODE $PORT; PORT=$((PORT + 1)); done
FAILED=0
for I in "${!JOBS[@]}"; do
  wait ${JOBS[$I]} && C=0 || C=$?
  echo "== ${NAMES[$I]}"; cat "$T/${NAMES[$I]}.out"; [ $C = 0 ] || { echo "== ${NAMES[$I]} FAILED ($C)"; FAILED=1; }
done
exit $FAILED
