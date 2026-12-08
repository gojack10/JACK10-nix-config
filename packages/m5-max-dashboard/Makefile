BUILD ?= .build
CC ?= clang
SWIFTC ?= /Library/Developer/CommandLineTools/usr/bin/swiftc
SDKROOT ?= /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk
CFLAGS = -O2 -Wall -Wextra -isysroot $(SDKROOT)
FRAMEWORKS = -framework IOKit -framework CoreFoundation -framework Foundation
SWIFTFLAGS = -swift-version 5 -O -sdk $(SDKROOT) -import-objc-header native/metrics.h
SHARED = shared/Metrics.swift shared/CoreMetrics.swift shared/GPUBandwidth.swift shared/Layout.swift
MENU = $(wildcard menubar/*.swift)
NATIVE = $(BUILD)/metrics.o $(BUILD)/charge_limit.o $(BUILD)/process_state.o

.PHONY: all clean
all: $(BUILD)/m5-max-dashboard $(BUILD)/m5-max-dashboard-menu $(BUILD)/m5-max-dashboard-memory $(BUILD)/shader-decode

$(BUILD):
	mkdir -p $@

$(BUILD)/metrics.o: native/metrics.c native/metrics.h native/gpu_counters.h | $(BUILD)
	$(CC) $(CFLAGS) -c $< -o $@

$(BUILD)/charge_limit.o $(BUILD)/process_state.o: $(BUILD)/%.o: native/%.m native/metrics.h | $(BUILD)
	$(CC) $(CFLAGS) -fobjc-arc -c $< -o $@

$(BUILD)/m5-max-dashboard: $(SHARED) cli/main.swift $(NATIVE)
	$(SWIFTC) $(SWIFTFLAGS) $(SHARED) cli/main.swift $(NATIVE) $(FRAMEWORKS) -framework AppKit -o $@

$(BUILD)/m5-max-dashboard-menu: $(SHARED) $(MENU) $(NATIVE)
	$(SWIFTC) $(SWIFTFLAGS) $(SHARED) $(MENU) $(NATIVE) $(FRAMEWORKS) -framework AppKit -framework SwiftUI -o $@

$(BUILD)/m5-max-dashboard-memory: native/memory_reader.c | $(BUILD)
	$(CC) $(CFLAGS) $< -o $@

$(BUILD)/shader-decode: collector/shader-decode.m | $(BUILD)
	$(CC) $(CFLAGS) -fobjc-arc -fmodules -fmodules-cache-path=$(BUILD)/modules $< -framework Foundation -o $@

clean:
	rm -rf $(BUILD)
