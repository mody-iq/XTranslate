TARGET := iphone:clang:latest:16.0
ARCHS = arm64 arm64e
INSTALL_TARGET_PROCESSES = Twitter

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = XTranslate
XTranslate_FILES = Tweak.xm
XTranslate_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
XTranslate_FRAMEWORKS = UIKit AVFoundation CoreMedia QuartzCore Security AudioToolbox

include $(THEOS_MAKE_PATH)/tweak.mk
