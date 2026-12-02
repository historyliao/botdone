SWIFT ?= swift
APP := dist/Remote Codex.app
CODEX ?= codex

.PHONY: all build app test check smoke run clean
all: app
build:
	$(SWIFT) build -c release --product RemoteCodex
app: build
	mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources"
	cp .build/release/RemoteCodex "$(APP)/Contents/MacOS/RemoteCodex"
	cp scripts/Info.plist "$(APP)/Contents/Info.plist"
	codesign --force --sign - "$(APP)"
test:
	$(SWIFT) run CoreChecks
check: test app
smoke:
	python3 scripts/smoke.py "$(CODEX)"
run: app
	open "$(APP)"
clean:
	$(SWIFT) package clean
	rm -rf dist
