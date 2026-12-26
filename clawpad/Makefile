# ClawPad.kext (MSI Claw XInput controller -> Xbox 360 HID) and the clawpad mode tool, on macOS (x86_64):
#   git clone https://github.com/acidanthera/MacKernelSDK
#   make -C clawpad SDK=$PWD/MacKernelSDK      -> clawpad/build/ClawPad.kext, clawpad/build/clawpad
SDK      ?= ../MacKernelSDK
OUT      := build/ClawPad.kext
ARCH     := -arch x86_64 -mmacosx-version-min=11.0
KFLAGS   := $(ARCH) -mkernel -nostdinc -nostdlib -fno-builtin -fno-common -fno-stack-protector \
            -DKERNEL -DKERNEL_PRIVATE -DDRIVER_PRIVATE -DAPPLE -DNeXT \
            -I$(SDK)/Headers -Wall -Wextra -Wno-unused-parameter -Wno-deprecated-declarations -O2
CXXFLAGS := $(KFLAGS) -std=c++17 -fno-rtti -fno-exceptions -fapple-kext
CFLAGS   := $(KFLAGS) -std=c11

all: $(OUT) build/clawpad build/clawbright build/clawpower

build/ClawPad.o: kext/ClawPad.cpp kext/ClawPad.hpp kext/X360Descriptor.h
	@mkdir -p build
	clang++ $(CXXFLAGS) -c $< -o $@

build/kmod_info.o: kext/kmod_info.c
	@mkdir -p build
	clang $(CFLAGS) -c $< -o $@

$(OUT): build/ClawPad.o build/kmod_info.o kext/Info.plist
	@mkdir -p $(OUT)/Contents/MacOS
	clang++ $(ARCH) -mkernel -nostdlib -Xlinker -kext -L$(SDK)/Library/x86_64 \
	    -lkmod -lkmodc++ -lcc_kext build/ClawPad.o build/kmod_info.o -o $(OUT)/Contents/MacOS/ClawPad
	cp kext/Info.plist $(OUT)/Contents/Info.plist
	plutil -lint $(OUT)/Contents/Info.plist

build/clawpad: tool/clawpad.c
	@mkdir -p build
	clang -arch x86_64 -mmacosx-version-min=11.0 -O2 -Wall -Wextra -Wno-unused-parameter $< -o $@ \
	    -framework IOKit -framework CoreFoundation

clean:
	rm -rf build

.PHONY: all clean

build/clawbright: tool/clawbright.c
	@mkdir -p build
	clang -arch x86_64 -mmacosx-version-min=11.0 -O2 -Wall -Wextra $< -o $@ -framework IOKit -framework CoreFoundation

build/clawpower: tool/clawpower.c
	@mkdir -p build
	clang -arch x86_64 -mmacosx-version-min=12.0 -O2 -Wall -Wextra $< -o $@ -framework IOKit -framework CoreFoundation
