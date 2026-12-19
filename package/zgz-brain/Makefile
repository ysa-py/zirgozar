# SPDX-License-Identifier: AGPL-3.0-or-later
include $(TOPDIR)/rules.mk

PKG_NAME:=zgz-brain
PKG_VERSION:=5.9.19
PKG_RELEASE:=2
PKG_LICENSE:=AGPL-3.0-or-later

include $(INCLUDE_DIR)/package.mk

define Package/zgz-brain
  SECTION:=net
  CATEGORY:=Network
  TITLE:=Optional bounded offline statistics for Zirgozar
  DEPENDS:=+zirgozar
endef

define Package/zgz-brain/description
 Optional Rust helper for deterministic route statistics, doctor checks and
 LKG timing. It performs no network I/O and is disabled by default in UCI.
endef

define Build/Compile
endef

define Package/zgz-brain/install
	$(INSTALL_DIR) $(1)/usr/libexec/zirgozar $(1)/usr/share/doc/zgz-brain
	$(INSTALL_BIN) ./../../prebuilt/$(ARCH_PACKAGES)/zgz-brain $(1)/usr/libexec/zirgozar/zgz-brain
	$(INSTALL_DATA) ./../../LICENSE $(1)/usr/share/doc/zgz-brain/LICENSE
endef

$(eval $(call BuildPackage,zgz-brain))
