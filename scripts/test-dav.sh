#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build --product ftpcheck
T=$(mktemp -d); PORT=${PORT:-22942}
python3 scripts/test_dav_server.py $PORT "$T" & PID=$!
trap 'rm -rf "$T"; kill $PID 2>/dev/null || true' EXIT
sleep 1
"$(swift build --show-bin-path)/ftpcheck" webdav $PORT
