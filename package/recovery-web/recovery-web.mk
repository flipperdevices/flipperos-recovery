################################################################################
#
# recovery-web
#
################################################################################
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Flipper FZCO

# The source is recovery-web/ in this tree. The server has no crates to vendor,
# which a local package could not do, so cargo builds it offline as it is.
RECOVERY_WEB_VERSION = local
RECOVERY_WEB_SITE = $(BR2_EXTERNAL_FLIPPEROS_RECOVERY_PATH)/recovery-web
RECOVERY_WEB_SITE_METHOD = local
RECOVERY_WEB_OVERRIDE_SRCDIR_RSYNC_EXCLUSIONS = --exclude target --exclude __pycache__

RECOVERY_WEB_LICENSE = \
	MIT (server, page and scripts), \
	MIT (xterm.js), \
	Apache-2.0 (Swagger UI)
RECOVERY_WEB_LICENSE_FILES = \
	www/vendor/LICENSE.xterm \
	www/vendor/swagger-ui/LICENSE \
	www/vendor/swagger-ui/NOTICE

# openapi.py writes the API description from actions.json at build time.
RECOVERY_WEB_DEPENDENCIES = $(BR2_PYTHON3_HOST_DEPENDENCY)
ifeq ($(BR2_PACKAGE_LIBXCRYPT),y)
RECOVERY_WEB_DEPENDENCIES += libxcrypt
endif

# The generic step runs `cargo install`, which compiles the whole binary a
# second time; install what the build step made instead. The build's own files
# stay behind.
RECOVERY_WEB_PROFILE_DIR = $(if $(BR2_ENABLE_DEBUG),debug,release)
RECOVERY_WEB_SHARE = $(TARGET_DIR)/usr/share/recovery-web
define RECOVERY_WEB_INSTALL_TARGET_CMDS
	$(INSTALL) -D -m 0755 $(@D)/target/$(RUSTC_TARGET_NAME)/$(RECOVERY_WEB_PROFILE_DIR)/recovery-web \
		$(TARGET_DIR)/usr/bin/recovery-web
	$(INSTALL) -D -m 0644 $(@D)/actions.json $(RECOVERY_WEB_SHARE)/actions.json
	$(INSTALL) -m 0755 $(@D)/bootloader.sh $(@D)/firmware.sh $(@D)/installer.sh \
		$(@D)/support-bundle.sh $(RECOVERY_WEB_SHARE)/
	$(INSTALL) -m 0644 $(@D)/mask.awk $(RECOVERY_WEB_SHARE)/
	$(HOST_MAKE_ENV) python3 $(@D)/openapi.py > $(RECOVERY_WEB_SHARE)/openapi.json
	mkdir -p $(RECOVERY_WEB_SHARE)/www
	cp -a $(@D)/www/. $(RECOVERY_WEB_SHARE)/www/
	$(INSTALL) -D -m 0644 $(RECOVERY_WEB_PKGDIR)/recovery-web.service \
		$(TARGET_DIR)/usr/lib/systemd/system/recovery-web.service
endef

$(eval $(cargo-package))
