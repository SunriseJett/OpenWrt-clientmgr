#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
VM_DIR="$ROOT/.vm"
IMG_RAW="$VM_DIR/openwrt-25.12.6-armsr-armv8.img"
PID_FILE="$VM_DIR/qemu.pid"
LOG_FILE="$VM_DIR/console.log"
BIOS="/opt/homebrew/share/qemu/edk2-aarch64-code.fd"

if [[ ! -f "$IMG_RAW" ]]; then
	echo "ERROR: VM image not found at $IMG_RAW (run tests/vm/fetch.sh first)" >&2
	exit 1
fi

if [[ ! -f "$BIOS" ]]; then
	echo "ERROR: UEFI firmware not found at $BIOS" >&2
	exit 1
fi

if [[ -f "$PID_FILE" ]]; then
	OLD_PID="$(cat "$PID_FILE")"
	if [[ -n "$OLD_PID" ]] && kill -0 "$OLD_PID" 2>/dev/null; then
		echo "==> VM is already running (pid $OLD_PID)"
		exit 0
	fi
	rm -f "$PID_FILE"
fi

: > "$LOG_FILE"

QEMU_ARGS=(
	-M virt -accel hvf -cpu host -m 512 -smp 2
	-bios "$BIOS"
	-drive "file=$IMG_RAW,format=raw,if=virtio"
	-netdev user,id=lan,net=192.168.1.0/24,host=192.168.1.2,hostfwd=tcp:127.0.0.1:2222-192.168.1.1:22,hostfwd=tcp:127.0.0.1:8080-192.168.1.1:80
	-device virtio-net-pci,netdev=lan
	-netdev user,id=wan
	-device virtio-net-pci,netdev=wan
	-display none
	-serial "file:$LOG_FILE"
	-monitor none
)

if [[ "${1:-}" == "--foreground" ]]; then
	echo "$$" > "$PID_FILE"
	trap 'rm -f "$PID_FILE"' EXIT
	exec qemu-system-aarch64 "${QEMU_ARGS[@]}"
fi

nohup qemu-system-aarch64 "${QEMU_ARGS[@]}" </dev/null >/dev/null 2>&1 &

QEMU_PID=$!
echo "$QEMU_PID" > "$PID_FILE"

sleep 1
if ! kill -0 "$QEMU_PID" 2>/dev/null; then
	echo "ERROR: qemu-system-aarch64 exited immediately; see $LOG_FILE" >&2
	rm -f "$PID_FILE"
	exit 1
fi

echo "==> VM started (pid $QEMU_PID), console log: $LOG_FILE"
