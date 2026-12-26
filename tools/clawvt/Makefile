# clawvt: VideoToolbox decoders and test playback (unprotected streams), on macOS:  make -C tools/clawvt
all: build/clawvt

build/clawvt: main.swift
	@mkdir -p build
	swiftc -O -target x86_64-apple-macos12 main.swift -o build/clawvt
	codesign -f -s - build/clawvt

clean:
	rm -rf build

.PHONY: all clean
