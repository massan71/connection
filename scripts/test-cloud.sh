#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build --product ftpcheck
PORT=${PORT:-22932}
python3 scripts/test_cloud_server.py $PORT & PID=$!
trap 'kill $PID 2>/dev/null || true' EXIT
sleep 1
"$(swift build --show-bin-path)/ftpcheck" cloud $PORT
