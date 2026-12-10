#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
UCODE="$ROOT/tools/ucode/bin/ucode"

if [[ ! -x "$UCODE" ]]; then
	echo "ERROR: ucode binary not found at $UCODE" >&2
	exit 1
fi

if [[ $# -gt 0 ]]; then
	TESTS=("$@")
else
	shopt -s nullglob
	TESTS=("$ROOT"/tests/unit/test_*.uc)
fi

if [[ ${#TESTS[@]} -eq 0 ]]; then
	echo "ERROR: no unit tests found" >&2
	exit 1
fi

STATUS=0
for t in "${TESTS[@]}"; do
	echo "==> $(basename "$t")"
	if ! "$UCODE" \
		-L "$ROOT/applications/luci-app-clientmgr/root/usr/share/ucode/*.uc" \
		-L "$ROOT/tests/lib/*.uc" \
		"$t"; then
		STATUS=1
	fi
done

exit "$STATUS"
