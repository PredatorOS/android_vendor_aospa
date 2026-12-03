#
# Copyright (C) 2026 The PredatorOS Project
# SPDX-License-Identifier: Apache-2.0
#

# PredatorOS versioning & branding
PREDATOR_VERSION_MAJOR := 1
PREDATOR_VERSION_MINOR := 0
PREDATOR_VERSION_BASE := $(PREDATOR_VERSION_MAJOR).$(PREDATOR_VERSION_MINOR)
PREDATOR_ANDROID_VERSION := 17

PREDATOR_CODENAME ?= Apex
PREDATOR_BUILD_TYPE ?= $(shell echo $(AOSPA_BUILD_VARIANT) | tr '[:lower:]' '[:upper:]')
PREDATOR_MAINTAINER ?= Community

ifeq ($(filter OFFICIAL UNOFFICIAL BETA ALPHA STABLE NIGHTLY RELEASE,$(PREDATOR_BUILD_TYPE)),)
    PREDATOR_BUILD_TYPE := UNOFFICIAL
endif

_predator_empty :=
_predator_space := $(_predator_empty) $(_predator_empty)
PREDATOR_CODENAME_PROP := $(subst $(_predator_space),_,$(strip $(PREDATOR_CODENAME)))
PREDATOR_MAINTAINER_PROP := $(subst $(_predator_space),_,$(strip $(PREDATOR_MAINTAINER)))

PREDATOR_DEVICE := $(subst aospa_,,$(TARGET_PRODUCT))
PREDATOR_VERSION := PredatorOS-v$(PREDATOR_VERSION_BASE)-$(PREDATOR_ANDROID_VERSION)-$(PREDATOR_CODENAME_PROP)-$(BUILD_DATE)-$(PREDATOR_BUILD_TYPE)
PREDATOR_DISPLAY_VERSION := v$(PREDATOR_VERSION_BASE)-$(PREDATOR_CODENAME_PROP)-$(PREDATOR_BUILD_TYPE)

PRODUCT_PRODUCT_PROPERTIES += \
    ro.predator.version=$(PREDATOR_VERSION) \
    ro.predator.display.version=$(PREDATOR_DISPLAY_VERSION) \
    ro.predator.build.version=$(PREDATOR_VERSION_BASE) \
    ro.predator.android.version=$(PREDATOR_ANDROID_VERSION) \
    ro.predator.codename=$(PREDATOR_CODENAME_PROP) \
    ro.predator.build.type=$(PREDATOR_BUILD_TYPE) \
    ro.predator.build.date=$(BUILD_DATE) \
    ro.predator.maintainer=$(PREDATOR_MAINTAINER_PROP) \
    ro.predator.device=$(PREDATOR_DEVICE)
