#
# SPDX-FileCopyrightText: Paranoid Android
# SPDX-License-Identifier: Apache-2.0
#

ifeq (aospa_dada,$(TARGET_PRODUCT))

# Inherit from those products. Most specific first.
$(call inherit-product, $(SRC_TARGET_DIR)/product/core_64_bit_only.mk)
$(call inherit-product, $(SRC_TARGET_DIR)/product/full_base_telephony.mk)

# Inherit from the device configuration.
$(call inherit-product, device/xiaomi/dada/device.mk)

# Inherit from the AOSPA configuration.
$(call inherit-product, vendor/aospa/target/product/aospa-target.mk)

# Inherit from the MiuiCamera setup if present.
$(call inherit-product-if-exists, device/xiaomi/dada-miuicamera/device.mk)

PRODUCT_BRAND := Xiaomi
PRODUCT_DEVICE := dada
PRODUCT_MANUFACTURER := Xiaomi
PRODUCT_MODEL := 24129PN74G
PRODUCT_NAME := aospa_dada

PRODUCT_SYSTEM_NAME := dada_eea
PRODUCT_SYSTEM_DEVICE := dada

PRODUCT_BUILD_PROP_OVERRIDES += \
    BuildDesc="dada_eea-user 17 CP2A.260605.016 OS4.0.8.0.XOCEUXM release-keys" \
    BuildFingerprint=Xiaomi/dada_eea/dada:17/CP2A.260605.016/OS4.0.8.0.XOCEUXM:user/release-keys \
    DeviceName=$(PRODUCT_SYSTEM_DEVICE) \
    DeviceProduct=$(PRODUCT_SYSTEM_NAME)

PRODUCT_GMS_CLIENTID_BASE := android-xiaomi

# Boot Animation
TARGET_BOOT_ANIMATION_RES := 1080
TARGET_USES_BLUR := true

PREDATOR_MAINTAINER := FPA
PREDATOR_BUILD_TYPE := OFFICIAL

endif
