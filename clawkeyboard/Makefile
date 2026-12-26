# ClawKeyboard.app (on-screen keyboard), on macOS:  make -C clawkeyboard  -> clawkeyboard/build/ClawKeyboard.app
APP := build/ClawKeyboard.app

all: $(APP)

$(APP): main.swift Info.plist
	@mkdir -p $(APP)/Contents/MacOS
	swiftc -O -target x86_64-apple-macos12 main.swift -o $(APP)/Contents/MacOS/ClawKeyboard
	cp Info.plist $(APP)/Contents/Info.plist
	plutil -lint $(APP)/Contents/Info.plist
	codesign -f -s - -r='designated => identifier "io.github.mohamedt1996.clawkeyboard"' $(APP)   # same on every build: the Accessibility permission survives updates

clean:
	rm -rf build

.PHONY: all clean
