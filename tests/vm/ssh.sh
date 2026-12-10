#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
KEY="$ROOT/.vm/id_ed25519"

SSH_OPTS=(
	-o StrictHostKeyChecking=no
	-o UserKnownHostsFile=/dev/null
	-o LogLevel=ERROR
	-o ConnectTimeout=10
	-p 2222
)

if [[ -f "$KEY" ]]; then
	SSH_OPTS+=(-i "$KEY" -o BatchMode=yes)
fi

exec ssh "${SSH_OPTS[@]}" root@127.0.0.1 "$@"
