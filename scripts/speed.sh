#!/bin/bash
# SFTP speed: one connection against the adaptive pool, over imitated networks.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release --product ftpcheck
BIN="$(swift build -c release --show-bin-path)/ftpcheck"; T=$(mktemp -d); PIDS=()
trap 'kill "${PIDS[@]}" 2>/dev/null || true; rm -rf "$T"' EXIT
ssh-keygen -q -t ed25519 -N '' -f "$T/host"; ssh-keygen -q -t ed25519 -N '' -f "$T/user"; cp "$T/user.pub" "$T/ok"; mkdir "$T/files"
printf 'Port 22950\nListenAddress 127.0.0.1\nHostKey "%s"\nAuthorizedKeysFile "%s"\nStrictModes no\nUsePAM no\nPasswordAuthentication no\nPidFile none\nMaxStartups 100\nSubsystem sftp /usr/libexec/sftp-server\n' "$T/host" "$T/ok" > "$T/config"
/usr/sbin/sshd -D -e -f "$T/config" 2>"$T/log" & PIDS+=($!)
PORT=22951
run() { python3 scripts/slow_proxy.py $PORT 22950 $2 $3 $4 $5 2>/dev/null & PIDS+=($!); sleep 1
  "$BIN" speed "[$1]" sftp $PORT "$T/user" "$T/known$PORT" "$T/files"; PORT=$((PORT+1)); }
run "40ms, 5 MB/s per connection" 40 5 0 0
run "40ms, 12 MB/s line shared by all" 40 0 12 0
run "40ms, 5 MB/s each, server allows 3" 40 5 0 3
echo "[no network limits]"; "$BIN" speed "[direct]" sftp 22950 "$T/user" "$T/known" "$T/files"
