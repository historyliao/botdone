SWIFT ?= swift
GO ?= go
APP := dist/botdone.app
CODEX ?= codex

.PHONY: install-server all deps build web server app serve run test check test-legacy app-legacy test-long daemon-deps daemon-format daemon-host daemon-assets test-daemon test-daemon-integration install-daemon smoke smoke-dsh clean
all: app
install-server: build daemon-assets
	/usr/bin/python3 scripts/install_server_macos.py
deps:
	npm ci --prefix web
	npm ci --prefix desktop
web:
	npm run build --prefix web
server:
	mkdir -p .build/server
	CGO_ENABLED=0 $(GO) build -trimpath -o .build/server/botdone-server ./cmd/botdone-server
build: server web
app:
	npm run package --prefix desktop
	ditto .build/desktop/botdone-darwin-$$(node -p process.arch)/botdone.app "$(APP)"
	codesign --force --deep --sign - "$(APP)"
serve: build daemon-assets
	cp scripts/install_botdoned.sh .build/daemon/
	.build/server/botdone-server --web web/dist --resources .build/daemon
run: app
	open "$(APP)"
test-desktop:
	node --test desktop/connection.test.cjs
test: test-daemon web test-desktop
check: test test-daemon-integration app
test-legacy: daemon-host
	$(SWIFT) run CoreChecks
app-legacy:
	$(SWIFT) build -c release --product botdone
test-long:
	$(SWIFT) run CoreChecks --long-prompt
daemon-deps:
	$(GO) mod tidy
daemon-format:
	$(GO) fmt ./...
daemon-host:
	mkdir -p .build/daemon
	CGO_ENABLED=0 $(GO) build -trimpath -o .build/daemon/botdoned-host ./cmd/botdoned
daemon-assets:
	mkdir -p .build/daemon
	CGO_ENABLED=0 GOOS=linux GOARCH=amd64 $(GO) build -trimpath -o .build/daemon/botdoned-linux-amd64 ./cmd/botdoned
	CGO_ENABLED=0 GOOS=linux GOARCH=arm64 $(GO) build -trimpath -o .build/daemon/botdoned-linux-arm64 ./cmd/botdoned
	python3 scripts/daemon_manifest.py
test-daemon: daemon-host
	BOTDONE_TEST_DAEMON="$(CURDIR)/.build/daemon/botdoned-host" $(GO) test -race ./...
test-daemon-integration: daemon-host
	python3 -m unittest discover -s tests/integration -p 'test_*.py' -v
install-daemon: daemon-host
	sh scripts/install_botdoned.sh "$$(shasum -a 256 .build/daemon/botdoned-host | cut -d ' ' -f 1)" "$$(.build/daemon/botdoned-host version)" < .build/daemon/botdoned-host
smoke:
	python3 scripts/smoke.py "$(CODEX)"
smoke-dsh:
	REMOTE_AGENT_DSH_HOST="$(DSH_HOST)" REMOTE_AGENT_DSH_PATH="$(DSH_PATH)" REMOTE_AGENT_DSH_CWD="$(DSH_CWD)" $(SWIFT) run CoreChecks --live-dsh
clean:
	node -e 'for (const path of [".build", "dist", "web/dist"]) require("node:fs").rmSync(path, {recursive:true, force:true})'
