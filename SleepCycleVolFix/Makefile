TARGET := iphone:clang:13.7:13.0
ARCHS = arm64
INSTALL_TARGET_PROCESSES = SleepCycle

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = SleepCycleVolFix

SleepCycleVolFix_FILES = Tweak.xm
SleepCycleVolFix_CFLAGS = -fobjc-arc
SleepCycleVolFix_FRAMEWORKS = Foundation UIKit AVFoundation
SleepCycleVolFix_LDFLAGS = -Wl,-undefined,dynamic_lookup

include $(THEOS_MAKE_PATH)/tweak.mk
