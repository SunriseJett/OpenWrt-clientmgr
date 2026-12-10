#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
VM_DIR="$ROOT/.vm"
BASE_URL="https://downloads.openwrt.org/releases/25.12.6/targets/armsr/armv8"
IMG_GZ="openwrt-25.12.6-armsr-armv8-generic-ext4-combined-efi.img.gz"
IMG_RAW="openwrt-25.12.6-armsr-armv8.img"

mkdir -p "$VM_DIR"

echo "==> Fetching sha256sums..."
curl -fsSL -o "$VM_DIR/sha256sums" "$BASE_URL/sha256sums"

EXPECTED_LINE="$(grep " \*${IMG_GZ}\$" "$VM_DIR/sha256sums" || true)"
if [[ -z "$EXPECTED_LINE" ]]; then
	echo "ERROR: ${IMG_GZ} not found in sha256sums" >&2
	exit 1
fi
EXPECTED_HASH="${EXPECTED_LINE%% *}"

need_download=1
if [[ -f "$VM_DIR/$IMG_GZ" ]]; then
	ACTUAL_HASH="$(shasum -a 256 "$VM_DIR/$IMG_GZ" | awk '{print $1}')"
	if [[ "$ACTUAL_HASH" == "$EXPECTED_HASH" ]]; then
		echo "==> Cached $IMG_GZ verified (sha256 matches)"
		need_download=0
	else
		echo "==> Cached $IMG_GZ hash mismatch; re-downloading"
	fi
fi

if [[ "$need_download" -eq 1 ]]; then
	echo "==> Downloading $IMG_GZ..."
	curl -fL --progress-bar -o "$VM_DIR/$IMG_GZ" "$BASE_URL/$IMG_GZ"
	ACTUAL_HASH="$(shasum -a 256 "$VM_DIR/$IMG_GZ" | awk '{print $1}')"
	if [[ "$ACTUAL_HASH" != "$EXPECTED_HASH" ]]; then
		echo "ERROR: sha256 mismatch for $IMG_GZ" >&2
		echo "  expected: $EXPECTED_HASH" >&2
		echo "  actual:   $ACTUAL_HASH" >&2
		exit 1
	fi
	echo "==> Verified sha256: $ACTUAL_HASH"
fi

if [[ ! -f "$VM_DIR/$IMG_RAW" ]] || [[ "$need_download" -eq 1 ]]; then
	echo "==> Decompressing $IMG_GZ -> $IMG_RAW..."
	gunzip -c "$VM_DIR/$IMG_GZ" > "$VM_DIR/$IMG_RAW"
fi

echo "==> Image ready: $VM_DIR/$IMG_RAW"
