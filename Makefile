APP := build/Manager.app
BIN := .build/release/Manager

.PHONY: build debug run test bundle clean selftest bench eval

build:
	swift build -c release

debug:
	swift build

test:
	swift test

# Assemble a runnable, ad-hoc signed .app bundle.
# Binaries are stripped (about half the size: debug, Swift and local symbols removed);
# dSYMs are kept next to the bundle so crash reports can still be symbolicated.
# Strip must precede codesign: modifying a signed binary invalidates the signature.
# Build flags were measured in bench/BASELINE.md: -Osize, aggressive CMO and LTO are
# deliberately not used.
bundle: build
	rm -rf $(APP) build/Manager.dSYM build/mgr.dSYM
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	dsymutil $(BIN) -o build/Manager.dSYM
	dsymutil .build/release/mgr -o build/mgr.dSYM
	cp $(BIN) $(APP)/Contents/MacOS/Manager
	cp .build/release/mgr $(APP)/Contents/MacOS/mgr
	strip -rSTx $(APP)/Contents/MacOS/Manager $(APP)/Contents/MacOS/mgr
	cp Resources/Info.plist $(APP)/Contents/Info.plist
	cp Resources/AppIcon.icns $(APP)/Contents/Resources/AppIcon.icns
	codesign --force --sign - $(APP) >/dev/null

run: bundle
	open $(APP)

clean:
	rm -rf .build build

# In-process UI smoke test against the live window (no Accessibility permission needed).
selftest: debug
	.build/debug/Manager --selftest

# Resource benchmark against the release bundle; compare with bench/BASELINE.md.
bench: bundle
	$(APP)/Contents/MacOS/Manager --bench | grep '^BENCH'

# Token-usage evaluation (bench/eval/README.md): measures Manager against ground truth and
# writes build/eval/$(LABEL)/<suite>.json. Run once before and once after a change, then
# open bench/eval/index.html and load both folders' files to compare.
LABEL ?= $(shell git rev-parse --short HEAD)
eval:
	rm -rf build/eval/$(LABEL)
	MANAGER_EVAL_OUT="$(CURDIR)/build/eval/$(LABEL)" MANAGER_EVAL_LABEL="$(LABEL)" \
	MANAGER_EVAL_COMMIT="$(shell git rev-parse --short HEAD)" swift test --filter 'EvalTests'
