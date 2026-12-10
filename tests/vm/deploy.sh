#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
PKG_DIR="$ROOT/applications/luci-app-clientmgr"
SSH="$ROOT/tests/vm/ssh.sh"

export COPYFILE_DISABLE=1

if [[ -d "$PKG_DIR/root" ]]; then
	echo "==> Deploying root/ -> / ..."
	tar --no-xattrs -C "$PKG_DIR/root" -cf - . | "$SSH" 'tar -C / -xf -'
fi

if [[ -d "$PKG_DIR/htdocs" ]]; then
	echo "==> Deploying htdocs/ -> /www/ ..."
	tar --no-xattrs -C "$PKG_DIR/htdocs" -cf - . | "$SSH" 'tar -C /www -xf -'
fi

echo "==> Fixing permissions, clearing LuCI cache, restarting rpcd..."
"$SSH" '
	[ -f /usr/sbin/clientmgr ] && chmod +x /usr/sbin/clientmgr
	[ -f /etc/init.d/clientmgr ] && chmod +x /etc/init.d/clientmgr
	[ -f /etc/hotplug.d/iface/50-clientmgr ] && chmod +x /etc/hotplug.d/iface/50-clientmgr
	[ -f /etc/hotplug.d/net/50-clientmgr ] && chmod +x /etc/hotplug.d/net/50-clientmgr
	[ -f /etc/uci-defaults/80-clientmgr ] && chmod +x /etc/uci-defaults/80-clientmgr
	rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache/
	service rpcd restart
'

echo "==> Deploy complete"
