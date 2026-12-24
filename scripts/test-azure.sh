#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build --product ftpcheck
T=$(mktemp -d); PORT=${PORT:-22943}
python3 scripts/test_azure_server.py $PORT & PID=$!
trap 'rm -rf "$T"; kill $PID 2>/dev/null || true' EXIT
sleep 1
"$(swift build --show-bin-path)/ftpcheck" azure $PORT
