# SPDX-License-Identifier: Apache-2.0

include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-clientmgr
PKG_VERSION:=0.1.0
PKG_RELEASE:=1
PKG_LICENSE:=Apache-2.0

LUCI_TITLE:=Client device manager
LUCI_DEPENDS:=+luci-base +rpcd-mod-ucode +ucode-mod-uci +ucode-mod-ubus +ucode-mod-fs +firewall4 +flock +ip-tiny +ip-bridge +kmod-sched-core +kmod-sched-flower +kmod-ifb +tc-tiny
LUCI_PKGARCH:=all

define Package/luci-app-clientmgr/conffiles
/etc/config/clientmgr
endef

define Package/luci-app-clientmgr/prerm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] && exit 0
/etc/init.d/clientmgr stop >/dev/null 2>&1
/etc/init.d/clientmgr disable >/dev/null 2>&1
exit 0
endef

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
