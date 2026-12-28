SHELL := /bin/bash
export MACOSX_DEPLOYMENT_TARGET := 26.0
ARCH := $(shell uname -m)
SWIFT := xcrun swiftc -parse-as-library -target $(ARCH)-apple-macos26.0
GUI := $(filter-out macos/App.swift macos/Speech.swift,$(wildcard macos/*.swift))
APP := dist/AgentListen.app
BIN := $(APP)/Contents/MacOS
RES := $(APP)/Contents/Resources
IDENTITY ?= -
PROFILE ?= debug
INSTALL_DIR ?= /Applications
ifeq ($(PROFILE),release)
OPT := -O
export RUSTFLAGS := $(RUSTFLAGS) --remap-path-prefix=$(HOME)=/builder
export CFLAGS := $(CFLAGS) -ffile-prefix-map=$(HOME)=/builder
CARGO_FLAGS := --release
endif

.PHONY: build check sign release install
build:
	cargo build --locked $(CARGO_FLAGS)
	mkdir -p "$(BIN)" "$(RES)"
	cp macos/Info.plist "$(APP)/Contents/"
	cp target/$(PROFILE)/agent-listen "$(BIN)/"
	$(SWIFT) $(OPT) macos/App.swift $(GUI) -o "$(BIN)/AgentListen"
	$(SWIFT) $(OPT) macos/Speech.swift -o "$(BIN)/agent-listen-speech"
	ditto skills "$(RES)/skills"
	cp LICENSE "$(RES)/"
	python3 scripts/notices.py "$(RES)/THIRD_PARTY_NOTICES.txt"
	xcrun swift scripts/icon.swift target/AppIcon.iconset
	iconutil --convert icns -o "$(RES)/AppIcon.icns" target/AppIcon.iconset
	$(MAKE) sign

sign:
	codesign --force --options runtime --sign "$(IDENTITY)" "$(BIN)/agent-listen-speech"
	codesign --force --options runtime --entitlements macos/entitlements.plist --sign "$(IDENTITY)" "$(BIN)/agent-listen"
	codesign --force --options runtime --entitlements macos/entitlements.plist --sign "$(IDENTITY)" "$(APP)"
	codesign --verify --deep --strict "$(APP)"

check:
	cargo fmt --check
	cargo clippy --locked --all-targets -- -D warnings
	cargo test --locked
	$(SWIFT) -typecheck macos/App.swift $(GUI)
	$(SWIFT) $(GUI) tests/ViewerChecks.swift -o target/viewer-checks
	target/viewer-checks
	$(SWIFT) -module-name LocalSpeech -typecheck macos/Speech.swift
	xcrun swiftc -typecheck scripts/install.swift

release:
	$(MAKE) PROFILE=release build

# A supplied bundle is installed as-is. For a build from this checkout,
# prefer the installed Developer ID team so macOS keeps its permission grants.
install:
ifneq ($(origin APP),command line)
	@identity="$(IDENTITY)"; \
	if [[ "$$identity" = - && -d "$(INSTALL_DIR)/AgentListen.app" ]]; then \
		team=$$(/usr/bin/codesign -dv "$(INSTALL_DIR)/AgentListen.app" 2>&1 | /usr/bin/sed -n 's/^TeamIdentifier=\([A-Z0-9]*\)$$/\1/p'); \
		if [[ -n "$$team" ]]; then \
			identity=$$(/usr/bin/security find-identity -v -p codesigning | /usr/bin/awk -v team="($$team)" '/Developer ID Application:/ && index($$0, team) { print $$2; exit }'); \
			[[ -n "$$identity" ]] || { echo "Matching Developer ID unavailable. Use make install APP=/path/to/AgentListen.app with a signed release." >&2; exit 1; }; \
		fi; \
	fi; \
	$(MAKE) release IDENTITY="$$identity"
endif
	xcrun swift scripts/install.swift "$(APP)" "$(INSTALL_DIR)"

.PHONY: preview
preview:
	mkdir -p target
	$(SWIFT) $(GUI) tests/ViewerPreview.swift -o target/viewer-preview
	target/viewer-preview
