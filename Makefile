SHELL := /bin/bash
export MACOSX_DEPLOYMENT_TARGET := 26.0
ARCH := $(shell uname -m)
SWIFT := xcrun swiftc -parse-as-library -target $(ARCH)-apple-macos26.0
APP := dist/AgentListen.app
BIN := $(APP)/Contents/MacOS
RES := $(APP)/Contents/Resources
IDENTITY ?= -
PROFILE ?= debug
ifeq ($(PROFILE),release)
OPT := -O
export RUSTFLAGS := $(RUSTFLAGS) --remap-path-prefix=$(HOME)=/builder
export CFLAGS := $(CFLAGS) -ffile-prefix-map=$(HOME)=/builder
CARGO_FLAGS := --release
endif

.PHONY: build check sign release
build:
	cargo build --locked $(CARGO_FLAGS)
	mkdir -p "$(BIN)" "$(RES)"
	cp macos/Info.plist "$(APP)/Contents/"
	cp target/$(PROFILE)/agent-listen "$(BIN)/"
	$(SWIFT) $(OPT) macos/App.swift macos/Preferences.swift -o "$(BIN)/AgentListen"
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
	$(SWIFT) -typecheck macos/App.swift macos/Preferences.swift
	$(SWIFT) -module-name LocalSpeech -typecheck macos/Speech.swift

release:
	$(MAKE) PROFILE=release build
