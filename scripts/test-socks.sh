#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build --product ftpcheck
T=$(mktemp -d); PIDS=(); trap 'kill "${PIDS[@]}" 2>/dev/null || true; rm -rf "$T"' EXIT
mkdir "$T/ftp" "$T/dav" "$T/files"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=x -keyout "$T/key" -out "$T/cert" 2>/dev/null
ssh-keygen -q -t ed25519 -N '' -f "$T/host"; ssh-keygen -q -t ed25519 -N '' -f "$T/user"; cp "$T/user.pub" "$T/ok"
printf 'Port 22964\nListenAddress 127.0.0.1\nHostKey "%s"\nAuthorizedKeysFile "%s"\nStrictModes no\nUsePAM no\nPasswordAuthentication no\nPidFile none\nSubsystem sftp /usr/libexec/sftp-server\n' "$T/host" "$T/ok" > "$T/config"
/usr/sbin/sshd -D -e -f "$T/config" 2>/dev/null & PIDS+=($!)
python3 scripts/test_socks_server.py 22961 & PIDS+=($!)
python3 scripts/test_ftp_server.py 22962 "$T/ftp" "$T/cert" "$T/key" plain 2>/dev/null & PIDS+=($!)
python3 scripts/test_dav_server.py 22963 "$T/dav" & PIDS+=($!)
sleep 1
"$(swift build --show-bin-path)/ftpcheck" socks 22961 22962 22963 22964 "$T/user" "$T/known" "$T/files"
