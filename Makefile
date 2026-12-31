SDKROOT ?= $(shell \
	if [ -d /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk ]; then \
		echo /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk; \
	elif [ -d /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk ]; then \
		echo /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk; \
	else \
		xcrun --show-sdk-path; \
	fi)
export SDKROOT

SWIFT_FLAGS = -swift-version 5 -target arm64-apple-macosx14.0
CORE_FW = -framework IOKit -framework CoreGraphics -framework CoreAudio -framework SystemConfiguration
HAS_SWIFTPM := $(shell sh -c 'swift package --version >/dev/null 2>&1' 2>/dev/null && echo 1 || echo 0)

.PHONY: build release test app dmg install uninstall doctor clean

build:
ifeq ($(HAS_SWIFTPM),1)
	swift build
else
	mkdir -p .build/debug/obj
	swiftc $(SWIFT_FLAGS) -Onone -g -parse-as-library -emit-module -emit-object -whole-module-optimization -module-name PerceptorCore -o .build/debug/obj/PerceptorCore.o -emit-module-path .build/debug/obj/PerceptorCore.swiftmodule Sources/PerceptorCore/*.swift
	ar rcs .build/debug/obj/libPerceptorCore.a .build/debug/obj/PerceptorCore.o
	swiftc $(SWIFT_FLAGS) -Onone -g -I .build/debug/obj -L .build/debug/obj -lPerceptorCore $(CORE_FW) -framework AppKit -o .build/debug/PerceptorApp Sources/PerceptorApp/*.swift
	swiftc $(SWIFT_FLAGS) -Onone -g -I .build/debug/obj -L .build/debug/obj -lPerceptorCore $(CORE_FW) -o .build/debug/perceptor Sources/perceptor/*.swift
	swiftc $(SWIFT_FLAGS) -Onone -g -I .build/debug/obj -L .build/debug/obj -lPerceptorCore $(CORE_FW) -framework AVFoundation -framework Vision -framework CoreVideo -framework CoreMedia -o .build/debug/perceptor-vision Sources/perceptor-vision/*.swift
endif

release:
ifeq ($(HAS_SWIFTPM),1)
	swift build -c release
else
	mkdir -p .build/release/obj
	swiftc $(SWIFT_FLAGS) -O -parse-as-library -emit-module -emit-object -whole-module-optimization -module-name PerceptorCore -o .build/release/obj/PerceptorCore.o -emit-module-path .build/release/obj/PerceptorCore.swiftmodule Sources/PerceptorCore/*.swift
	ar rcs .build/release/obj/libPerceptorCore.a .build/release/obj/PerceptorCore.o
	swiftc $(SWIFT_FLAGS) -O -I .build/release/obj -L .build/release/obj -lPerceptorCore $(CORE_FW) -framework AppKit -o .build/release/PerceptorApp Sources/PerceptorApp/*.swift
	swiftc $(SWIFT_FLAGS) -O -I .build/release/obj -L .build/release/obj -lPerceptorCore $(CORE_FW) -o .build/release/perceptor Sources/perceptor/*.swift
	swiftc $(SWIFT_FLAGS) -O -I .build/release/obj -L .build/release/obj -lPerceptorCore $(CORE_FW) -framework AVFoundation -framework Vision -framework CoreVideo -framework CoreMedia -o .build/release/perceptor-vision Sources/perceptor-vision/*.swift
endif

test:
ifeq ($(HAS_SWIFTPM),1)
	swift test
else
	mkdir -p .build/test/obj
	swiftc $(SWIFT_FLAGS) -Onone -g -enable-testing -parse-as-library -emit-module -emit-object -whole-module-optimization -module-name PerceptorCore -o .build/test/obj/PerceptorCore.o -emit-module-path .build/test/obj/PerceptorCore.swiftmodule Sources/PerceptorCore/*.swift
	ar rcs .build/test/obj/libPerceptorCore.a .build/test/obj/PerceptorCore.o
	swiftc $(SWIFT_FLAGS) -Onone -g -parse-as-library -I .build/test/obj -L .build/test/obj -lPerceptorCore $(CORE_FW) -o .build/test/PerceptorCoreTests Tests/PerceptorCoreTests/*.swift
	./.build/test/PerceptorCoreTests
endif

app:
	./scripts/build-app.sh

dmg:
	./scripts/build-dmg.sh

install:
	./scripts/build-app.sh --install

uninstall:
	./scripts/uninstall.sh

doctor: app
	./build/Perceptor.app/Contents/MacOS/perceptor doctor

clean:
ifeq ($(HAS_SWIFTPM),1)
	swift package clean
endif
	rm -rf .build build
