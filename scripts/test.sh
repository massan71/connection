#!/bin/bash
# All engine checks. Everything runs on localhost. Independent suites run side by side, the speed-sensitive Mac-to-Mac ones last.
cd "$(dirname "$0")"; T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; FAILED=0
swift build --package-path .. --product ftpcheck | tail -1
for t in ${SUITES:-ftp sftp s3 azure dav cloud socks mount}; do (./test-$t.sh >"$T/$t" 2>&1 </dev/null; echo $? >"$T/$t.code") & done; wait
for t in ${SUITES:-ftp sftp s3 azure dav cloud socks mount}; do
  c=$(cat "$T/$t.code"); echo "=== $t: $(grep -c '^ *ok' "$T/$t") checks, $([ $c = 0 ] && echo passed || echo "FAILED ($c)")"
  [ $c = 0 ] || { tail -25 "$T/$t"; FAILED=1; }
done
[ -n "${SUITES:-}" ] || { echo "=== peer"; ./test-peer.sh || FAILED=1; }
[ $FAILED = 0 ] && echo "ALL PASSED" || { echo "SOMETHING FAILED"; exit 1; }
