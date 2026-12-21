export THEOS_PACKAGE_SCHEME = rootless
export ARCHS = arm64
export TARGET = iphone:clang:latest:15.0

INSTALL_TARGET_PROCESSES = callservicesd mediaserverd

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = SimRelayHook
SimRelayHook_FILES = ControlHook.xm AudioHook.xm
SimRelayHook_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-function -Wno-error=arc-performSelector-leaks
SimRelayHook_FRAMEWORKS = Foundation AudioToolbox
SimRelayHook_LIBRARIES = substrate

include $(THEOS_MAKE_PATH)/tweak.mk

TOOL_NAME = simrelay-helper
simrelay-helper_FILES = ../helper/simrelay_helper.m
simrelay-helper_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
simrelay-helper_FRAMEWORKS = Foundation
simrelay-helper_INSTALL_PATH = /usr/libexec

include $(THEOS_MAKE_PATH)/tool.mk
