#!/bin/bash
# Really mounts a drive (in a temporary folder) and uses it through the file system.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build --product ftpcheck
B="$(swift build --show-bin-path)/ftpcheck"
T=$(cd "$(mktemp -d)" && pwd -P); PIDS=(); trap 'kill "${PIDS[@]}" 2>/dev/null || true; rm -rf "$T"' EXIT
mkdir "$T/ftp" "$T/files"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=x -keyout "$T/key" -out "$T/cert" 2>/dev/null
ssh-keygen -q -t ed25519 -N '' -f "$T/host"; ssh-keygen -q -t ed25519 -N '' -f "$T/user"; cp "$T/user.pub" "$T/ok"
printf 'Port 22984\nListenAddress 127.0.0.1\nHostKey "%s"\nAuthorizedKeysFile "%s"\nStrictModes no\nUsePAM no\nPasswordAuthentication no\nPidFile none\nSubsystem sftp /usr/libexec/sftp-server\n' "$T/host" "$T/ok" > "$T/config"
/usr/sbin/sshd -D -e -f "$T/config" 2>/dev/null & PIDS+=($!)
python3 scripts/test_ftp_server.py 22982 "$T/ftp" "$T/cert" "$T/key" plain 2>/dev/null & PIDS+=($!)
sleep 1
echo "== SFTP drive"; "$B" mount sftp 22984 "$T/files" "$T/user" "$T/known"
echo "== FTP drive"; "$B" mount ftp 22982 "$T/ftp"
