#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SSH="$ROOT/tests/vm/ssh.sh"

sync_helpers() {
	"$SSH" 'cat >/tmp/cm-topo.sh && chmod +x /tmp/cm-topo.sh' < "$ROOT/tests/vm/topo.sh"
	if [[ -f "$ROOT/tests/vm/wifi-setup.sh" ]]; then
		"$SSH" 'cat >/tmp/cm-wifi-setup.sh && chmod +x /tmp/cm-wifi-setup.sh' < "$ROOT/tests/vm/wifi-setup.sh"
	fi
}

# Deploy latest package files to VM
"$ROOT/tests/vm/deploy.sh"

# Copy helper scripts to VM /tmp/ and set up base topology
sync_helpers

echo "==> Running topo.sh in VM..."
"$SSH" '/tmp/cm-topo.sh'

TESTS=()
if [[ $# -gt 0 ]]; then
	for arg in "$@"; do
		if [[ -f "$arg" ]]; then
			TESTS+=("$arg")
		elif [[ -f "$ROOT/tests/integration/${arg}.sh" ]]; then
			TESTS+=("$ROOT/tests/integration/${arg}.sh")
		elif [[ -f "$ROOT/tests/integration/${arg}" ]]; then
			TESTS+=("$ROOT/tests/integration/${arg}")
		else
			echo "ERROR: integration test not found: $arg" >&2
			exit 1
		fi
	done
else
	shopt -s nullglob
	TESTS=("$ROOT"/tests/integration/test_*.sh)
fi

if [[ ${#TESTS[@]} -eq 0 ]]; then
	echo "ERROR: no integration tests found" >&2
	exit 1
fi

STATUS=0
for t in "${TESTS[@]}"; do
	name="$(basename "$t")"
	# Re-sync /tmp helpers before each test (e.g. after test_apply.sh reboots the VM and wipes tmpfs)
	sync_helpers
	echo "==> Running integration test: $name"
	if head -n 5 "$t" | grep -q '^# RUN_ON_HOST'; then
		if ! ROOT="$ROOT" SSH="$SSH" bash "$t"; then
			STATUS=1
		fi
	else
		if ! "$SSH" 'sh -s' < "$t"; then
			STATUS=1
		fi
	fi
done

exit "$STATUS"
