# ClawUpdate.app ("Claw Update": updates the Claw's drive from macOS), on macOS:  make -C clawupdate
APP := build/ClawUpdate.app

all: $(APP)

$(APP): main.swift Info.plist
	@mkdir -p $(APP)/Contents/MacOS
	swiftc -O -target x86_64-apple-macos12 main.swift -o $(APP)/Contents/MacOS/ClawUpdate
	cp Info.plist $(APP)/Contents/Info.plist
	plutil -lint $(APP)/Contents/Info.plist
	codesign -f -s - -r='designated => identifier "io.github.mohamedt1996.clawupdate"' $(APP)

clean:
	rm -rf build

.PHONY: all clean
