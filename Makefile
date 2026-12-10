# SPDX-License-Identifier: MIT
#
# luci-app-benchmark: stress-ng stability test, iperf3 LAN speed test server, and live CPU / memory /
# temperature / fan / power readings for OpenWrt LuCI.
#
# Build it from an OpenWrt buildroot or SDK, with this directory as package/luci-app-benchmark (or in a feed):
#   make package/luci-app-benchmark/compile
# luci.mk compiles po/<lang>/benchmark.po and splits the translations into luci-i18n-benchmark-<lang>.

include $(TOPDIR)/rules.mk

LUCI_TITLE:=Benchmark: stress test, iperf3 server and hardware monitor
LUCI_DESCRIPTION:=A LuCI page that switches a stress-ng CPU/memory stability test and an iperf3 server \
	on and off, and shows live CPU load and frequency, memory, temperatures (CPU, board, disks, radio), \
	fan speeds, throttling and power (RAPL, hwmon, Energy Model estimate, battery). Neither tool starts at boot.
LUCI_DEPENDS:=+luci-base +rpcd +rpcd-mod-ucode +ucode-mod-fs +ucode-mod-uci +stress-ng +iperf3
LUCI_PKGARCH:=all

PKG_VERSION:=1.0.0
PKG_RELEASE:=1
PKG_LICENSE:=MIT
PKG_MAINTAINER:=luci-app-benchmark contributors

define Package/luci-app-benchmark/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	rm -f /tmp/luci-indexcache* /tmp/luci-modulecache/* 2>/dev/null
	/etc/init.d/rpcd reload 2>/dev/null || true
}
exit 0
endef

# a running test or server ends with the package
define Package/luci-app-benchmark/prerm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	ubus call benchmark stress_stop >/dev/null 2>&1
	ubus call benchmark iperf_stop >/dev/null 2>&1
}
exit 0
endef

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
