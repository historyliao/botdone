SWIFT ?= swift
APP := dist/remote-agent.app
CODEX ?= codex

.PHONY: all build app test test-long check smoke smoke-dsh run clean
all: app
build:
	$(SWIFT) build -c release --product RemoteAgent
app: build
	mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources"
	cp .build/release/RemoteAgent "$(APP)/Contents/MacOS/RemoteAgent"
	cp scripts/Info.plist "$(APP)/Contents/Info.plist"
	codesign --force --sign - "$(APP)"
test:
	$(SWIFT) run CoreChecks
test-long:
	$(SWIFT) run CoreChecks --long-prompt
check: test app
smoke:
	python3 scripts/smoke.py "$(CODEX)"
smoke-dsh:
	REMOTE_AGENT_DSH_HOST="$(DSH_HOST)" REMOTE_AGENT_DSH_PATH="$(DSH_PATH)" REMOTE_AGENT_DSH_CWD="$(DSH_CWD)" $(SWIFT) run CoreChecks --live-dsh
run: app
	open "$(APP)"
clean:
	$(SWIFT) package clean
	rm -rf dist
