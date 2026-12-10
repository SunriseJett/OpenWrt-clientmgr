#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
PID_FILE="$ROOT/.vm/qemu.pid"

if [[ ! -f "$PID_FILE" ]]; then
	echo "==> VM is not running (no pid file)"
	exit 0
fi

PID="$(cat "$PID_FILE")"
if [[ -z "$PID" ]] || ! kill -0 "$PID" 2>/dev/null; then
	echo "==> VM process $PID not running; cleaning pid file"
	rm -f "$PID_FILE"
	exit 0
fi

echo "==> Stopping VM (pid $PID)..."
kill "$PID" 2>/dev/null || true

for _ in $(seq 1 20); do
	if ! kill -0 "$PID" 2>/dev/null; then
		rm -f "$PID_FILE"
		echo "==> VM stopped"
		exit 0
	fi
	sleep 0.5
done

echo "==> Force killing VM (pid $PID)..."
kill -9 "$PID" 2>/dev/null || true
rm -f "$PID_FILE"
echo "==> VM stopped"
