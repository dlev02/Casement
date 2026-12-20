# CasementMic build and verification Makefile.
# Builds into /tmp by default and never installs into /Library/Audio/Plug-Ins/HAL/.

XCODE_DEV   ?= /Applications/Xcode.app/Contents/Developer
CC          ?= $(XCODE_DEV)/Toolchains/XcodeDefault.xctoolchain/usr/bin/clang
SDK         ?= $(XCODE_DEV)/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk
OUT_DIR     ?= /tmp
BUNDLE_DIR  := $(OUT_DIR)/CasementMic.driver
BUNDLE_BIN  := $(BUNDLE_DIR)/Contents/MacOS/CasementMic
BUNDLE_PLIST := $(BUNDLE_DIR)/Contents/Info.plist

COMMON_CFLAGS := -std=c11 -Wall -Wextra -Werror -isysroot $(SDK) -mmacosx-version-min=14.0
DRIVER_SRCS   := CasementMicDriver.c CasementRingBuffer.c
TEST_RB_BIN   := $(OUT_DIR)/test_ring_buffer
TEST_RB_TSAN  := $(OUT_DIR)/test_ring_buffer_tsan
TEST_RB_ASAN  := $(OUT_DIR)/test_ring_buffer_asan
TEST_DRV_BIN  := $(OUT_DIR)/test_driver_contract

.PHONY: all bundle verify test test-tsan test-asan test-driver clean

all: bundle verify test test-driver

bundle:
	mkdir -p $(BUNDLE_DIR)/Contents/MacOS
	$(CC) $(COMMON_CFLAGS) -O2 -bundle -fvisibility=hidden \
		$(DRIVER_SRCS) \
		-framework CoreFoundation \
		-o $(BUNDLE_BIN)
	cp Info.plist $(BUNDLE_PLIST)

verify: bundle
	plutil -lint $(BUNDLE_PLIST)
	nm -gU $(BUNDLE_BIN)

test:
	$(CC) $(COMMON_CFLAGS) -O2 \
		CasementRingBuffer.c Tests/test_ring_buffer.c \
		-lm -pthread \
		-o $(TEST_RB_BIN)
	$(TEST_RB_BIN)

test-asan:
	$(CC) $(COMMON_CFLAGS) -O1 -g -fsanitize=address,undefined -fno-omit-frame-pointer \
		CasementRingBuffer.c Tests/test_ring_buffer.c \
		-lm -pthread \
		-o $(TEST_RB_ASAN)
	$(TEST_RB_ASAN)

test-tsan:
	$(CC) $(COMMON_CFLAGS) -O1 -g -fsanitize=thread -fno-omit-frame-pointer \
		CasementRingBuffer.c Tests/test_ring_buffer.c \
		-lm -pthread \
		-o $(TEST_RB_TSAN)
	$(TEST_RB_TSAN)

test-driver:
	$(CC) $(COMMON_CFLAGS) -O2 \
		$(DRIVER_SRCS) Tests/test_driver_contract.c \
		-framework CoreFoundation -lm -pthread \
		-o $(TEST_DRV_BIN)
	$(TEST_DRV_BIN)

clean:
	rm -rf $(BUNDLE_DIR) $(TEST_RB_BIN) $(TEST_RB_TSAN) $(TEST_RB_ASAN) $(TEST_DRV_BIN)
