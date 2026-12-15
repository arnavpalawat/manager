APP := build/Manager.app
BIN := .build/release/Manager

.PHONY: build debug run test bundle clean

build:
	swift build -c release

debug:
	swift build

test:
	swift test

# Assemble a runnable, ad-hoc signed .app bundle.
bundle: build
	rm -rf $(APP)
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	cp $(BIN) $(APP)/Contents/MacOS/Manager
	cp Resources/Info.plist $(APP)/Contents/Info.plist
	codesign --force --sign - $(APP) >/dev/null

run: bundle
	open $(APP)

clean:
	rm -rf .build build
