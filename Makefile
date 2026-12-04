SWIFT ?= swift
APP := dist/bots.app
CODEX ?= codex

.PHONY: all build app test test-long check smoke smoke-dsh run clean test-supervisor install-supervisor
all: app
build:
	$(SWIFT) build -c release --product Bots
app: build
	mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources"
	cp .build/release/Bots "$(APP)/Contents/MacOS/Bots"
	cp scripts/Info.plist "$(APP)/Contents/Info.plist"
	codesign --force --sign - "$(APP)"
test:
	$(SWIFT) run CoreChecks
test-long:
	$(SWIFT) run CoreChecks --long-prompt
test-supervisor:
	python3 -m unittest discover -s supervisor -p 'test_*.py' -v
install-supervisor:
	sh supervisor/install.sh
check: test test-supervisor app
smoke:
	python3 scripts/smoke.py "$(CODEX)"
smoke-dsh:
	REMOTE_AGENT_DSH_HOST="$(DSH_HOST)" REMOTE_AGENT_DSH_PATH="$(DSH_PATH)" REMOTE_AGENT_DSH_CWD="$(DSH_CWD)" $(SWIFT) run CoreChecks --live-dsh
run: app
	open "$(APP)"
clean:
	$(SWIFT) package clean
	rm -rf dist
