#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
VM_DIR="$ROOT/.vm"
KEY="$VM_DIR/id_ed25519"
SSH="$ROOT/tests/vm/ssh.sh"

mkdir -p "$VM_DIR"

if [[ ! -f "$KEY" ]]; then
	echo "==> Generating VM SSH key..."
	ssh-keygen -t ed25519 -N "" -f "$KEY" >/dev/null
fi

PUBKEY="$(cat "${KEY}.pub")"

echo "==> Waiting for VM SSH on 127.0.0.1:2222..."
ready=0
for i in $(seq 1 90); do
	if ssh -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=2 -p 2222 root@127.0.0.1 'true' 2>/dev/null; then
		ready=1
		break
	fi
	# Check if port 2222 is responding with SSH banner (fresh OpenWrt has empty root password)
	if nc -z -w 1 127.0.0.1 2222 2>/dev/null; then
		if expect -c "
			log_user 0
			set timeout 10
			spawn ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o PubkeyAuthentication=no -o ConnectTimeout=5 -p 2222 root@127.0.0.1 {mkdir -p /etc/dropbear && chmod 700 /etc/dropbear && echo '$PUBKEY' >> /etc/dropbear/authorized_keys && chmod 600 /etc/dropbear/authorized_keys && echo KEY_INSTALLED}
			expect {
				\"password:\" { send \"\r\"; exp_continue }
				\"KEY_INSTALLED\" { exit 0 }
				eof { exit 1 }
				timeout { exit 1 }
			}
		" >/dev/null 2>&1; then
			if ssh -i "$KEY" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=2 -p 2222 root@127.0.0.1 'true' 2>/dev/null; then
				echo "==> SSH key installed on VM"
				ready=1
				break
			fi
		fi
	fi
	sleep 1
done

if [[ "$ready" -ne 1 ]]; then
	echo "ERROR: Timed out waiting for VM SSH (see $VM_DIR/console.log)" >&2
	exit 1
fi

echo "==> VM online:"
"$SSH" 'cat /etc/openwrt_release | grep RELEASE'

echo "==> Updating apk repositories..."
apk_ok=0
for _ in $(seq 1 10); do
	if "$SSH" 'apk update'; then
		apk_ok=1
		break
	fi
	sleep 2
done
if [[ "$apk_ok" -ne 1 ]]; then
	echo "ERROR: apk update failed" >&2
	exit 1
fi

PKGS=(
	kmod-sched-core
	kmod-sched-flower
	kmod-ifb
	tc-tiny
	ip-tiny
	ip-bridge
	kmod-veth
	kmod-mac80211-hwsim
	wpad-basic-mbedtls
	iw
)

echo "==> Installing packages: ${PKGS[*]}"
"$SSH" "apk add ${PKGS[*]}"

echo "==> Reloading ubusd ACLs, wpad, and netifd..."
"$SSH" 'kill -HUP $(pidof ubusd) 2>/dev/null || true; /etc/init.d/wpad restart 2>/dev/null || true; /etc/init.d/network restart 2>/dev/null || true'

echo "==> Provision complete"
