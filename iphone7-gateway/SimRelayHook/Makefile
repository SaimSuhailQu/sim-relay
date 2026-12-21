export THEOS_PACKAGE_SCHEME = rootless
export ARCHS = arm64
export TARGET = iphone:clang:latest:15.0

INSTALL_TARGET_PROCESSES = callservicesd mediaserverd

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = SimRelayHook
SimRelayHook_FILES = ControlHook.xm AudioHook.xm
SimRelayHook_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-function
SimRelayHook_FRAMEWORKS = Foundation UIKit AudioToolbox
SimRelayHook_PRIVATE_FRAMEWORKS = TelephonyUtilities
SimRelayHook_LIBRARIES = substrate

include $(THEOS_MAKE_PATH)/tweak.mk
