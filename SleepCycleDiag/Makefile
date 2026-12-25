TARGET := iphone:clang:13.7:13.0
ARCHS = arm64
INSTALL_TARGET_PROCESSES = SleepCycle

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = SleepCycleDiag

SleepCycleDiag_FILES = Tweak.xm
SleepCycleDiag_CFLAGS = -fobjc-arc
SleepCycleDiag_FRAMEWORKS = Foundation UIKit AVFoundation UserNotifications
SleepCycleDiag_LDFLAGS = -Wl,-undefined,dynamic_lookup

include $(THEOS_MAKE_PATH)/tweak.mk
