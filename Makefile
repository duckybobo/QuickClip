TARGET := iphone:clang:16.5:14.0
ARCHS = arm64 arm64e
THEOS_PACKAGE_SCHEME = rootless
# ignore the old Settings files if they are still in the repo
THEOS_LAYOUT_DIR_NAME = nolayout

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = QuickClip
QuickClip_FILES = Tweak.x
QuickClip_CFLAGS = -fobjc-arc
QuickClip_FRAMEWORKS = UIKit ReplayKit AVFoundation CoreMedia CoreVideo Photos

include $(THEOS_MAKE_PATH)/tweak.mk
