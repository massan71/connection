#!/bin/bash
# Runs the SFTP checks against a throwaway sshd on localhost.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build --product ftpcheck
T=$(mktemp -d); PORT=${PORT:-22882}
ssh-keygen -q -t ed25519 -N '' -f "$T/host"; ssh-keygen -q -t ed25519 -N '' -f "$T/user"
cp "$T/user.pub" "$T/authorized"; mkdir "$T/files"
cat > "$T/config" <<C
Port $PORT
ListenAddress 127.0.0.1
HostKey "$T/host"
AuthorizedKeysFile "$T/authorized"
StrictModes no
UsePAM no
PasswordAuthentication no
KbdInteractiveAuthentication no
PidFile none
Subsystem sftp /usr/libexec/sftp-server
C
/usr/sbin/sshd -D -e -f "$T/config" 2>"$T/log" & SSHD=$!
trap 'kill $SSHD 2>/dev/null || true; rm -rf "$T"' EXIT
sleep 1
"$(swift build --show-bin-path)/ftpcheck" sftp "$PORT" "$T/user" "$T/known" "$T/files" || { tail -20 "$T/log"; exit 1; }
"$(swift build --show-bin-path)/ftpcheck" shell "$PORT" "$T/user" "$T/known"
