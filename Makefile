APP := build/Manager.app
BIN := .build/release/Manager

.PHONY: build debug run test bundle clean selftest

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
	cp .build/release/mgr $(APP)/Contents/MacOS/mgr
	cp Resources/Info.plist $(APP)/Contents/Info.plist
	codesign --force --sign - $(APP) >/dev/null

run: bundle
	open $(APP)

clean:
	rm -rf .build build

# In-process UI smoke test against the live window (no Accessibility permission needed).
selftest: debug
	.build/debug/Manager --selftest
