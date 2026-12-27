ifeq ($(ROOTLESS),1)
THEOS_PACKAGE_SCHEME = rootless
else ifeq ($(ROOTHIDE),1)
THEOS_PACKAGE_SCHEME = roothide
endif

ARCHS = arm64
INSTALL_TARGET_PROCESSES = YouTubeMusic
TARGET = iphone:clang:16.5:13.0
PACKAGE_VERSION = 2.4.1
# CI passes the workflow run number; the Settings footer shows it as the
# FOURTH segment of "9.26.2.<build>" (app version + tweak build) so a device
# screenshot alone identifies exactly which release is installed. Local
# builds fall back to 0.
BUILD_NUMBER ?= 0
GIT_COMMIT = $(shell git rev-parse --verify --short=12 HEAD 2>/dev/null || echo unknown)

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = YTMusicUltimate
$(TWEAK_NAME)_FILES = $(filter-out Source/Sideloading.x, $(shell find Source \( -name '*.x' -o -name '*.xm' -o -name '*.m' -o -name '*.mm' -o -name '*.c' \)))
# The -Wno-* set is what vendored FLEX (Source/FLEX, AutoFLEX-style) needs
# to compile under Theos -Werror; it also covers our own files.
$(TWEAK_NAME)_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-strict-prototypes -Wno-unsupported-availability-guard -Wno-unused-but-set-variable -Wno-gnu-folding-constant -DTWEAK_VERSION=$(PACKAGE_VERSION) -DTWEAK_BUILD=$(BUILD_NUMBER) -DTWEAK_GIT_COMMIT=\"$(GIT_COMMIT)\"
$(TWEAK_NAME)_FRAMEWORKS = UIKit Foundation AVFoundation MediaToolbox CoreMedia AudioToolbox VideoToolbox MediaPlayer CoreHaptics MediaAccessibility CoreML QuartzCore ImageIO WebKit Security SceneKit UserNotifications
$(TWEAK_NAME)_OBJ_FILES = $(shell find Source/Utils/lib -name '*.a')
$(TWEAK_NAME)_LIBRARIES = bz2 c++ iconv z sqlite3
ifeq ($(SIDELOADING),1)
$(TWEAK_NAME)_FILES += Source/Sideloading.x
endif

include $(THEOS_MAKE_PATH)/tweak.mk
