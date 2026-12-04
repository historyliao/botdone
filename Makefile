SWIFT ?= swift
APP := dist/botdone.app
CODEX ?= codex

.PHONY: all build app test test-long check smoke smoke-dsh run clean test-daemon-integration install-daemon
all: app
build:
	$(SWIFT) build -c release --product botdone
app: build daemon-assets
	mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources"
	cp .build/release/botdone "$(APP)/Contents/MacOS/botdone"
	cp scripts/Info.plist "$(APP)/Contents/Info.plist"
	mkdir -p "$(APP)/Contents/Resources/botdoned"
	cp .build/daemon/botdoned-linux-* .build/daemon/manifest.json scripts/install_botdoned.sh "$(APP)/Contents/Resources/botdoned/"
	codesign --force --sign - "$(APP)"
test: daemon-host
	$(SWIFT) run CoreChecks
test-long:
	$(SWIFT) run CoreChecks --long-prompt
test-daemon-integration: daemon-host
	python3 -m unittest discover -s daemon/integration -p 'test_*.py' -v
install-daemon: daemon-host
	sh scripts/install_botdoned.sh "$$(shasum -a 256 .build/daemon/botdoned-host | cut -d ' ' -f 1)" "$$(.build/daemon/botdoned-host version)" < .build/daemon/botdoned-host
check: test test-daemon-integration test-daemon app
smoke:
	python3 scripts/smoke.py "$(CODEX)"
smoke-dsh:
	REMOTE_AGENT_DSH_HOST="$(DSH_HOST)" REMOTE_AGENT_DSH_PATH="$(DSH_PATH)" REMOTE_AGENT_DSH_CWD="$(DSH_CWD)" $(SWIFT) run CoreChecks --live-dsh
run: app
	open "$(APP)"
clean:
	$(SWIFT) package clean
	rm -rf dist

daemon-deps:
	cd daemon && $(GO) mod tidy

GO ?= go
.PHONY: daemon-deps daemon-format daemon-host daemon-assets test-daemon
daemon-format:
	cd daemon && $(GO) fmt ./...
daemon-host:
	mkdir -p .build/daemon
	cd daemon && CGO_ENABLED=0 $(GO) build -trimpath -o ../.build/daemon/botdoned-host .
daemon-assets:
	mkdir -p .build/daemon
	cd daemon && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 $(GO) build -trimpath -o ../.build/daemon/botdoned-linux-amd64 .
	cd daemon && CGO_ENABLED=0 GOOS=linux GOARCH=arm64 $(GO) build -trimpath -o ../.build/daemon/botdoned-linux-arm64 .
	python3 scripts/daemon_manifest.py
test-daemon:
	cd daemon && $(GO) test -race ./...
