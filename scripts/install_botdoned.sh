#!/bin/sh
set -eu
umask 077
expected_hash=$1
expected_version=$2
[ "$(uname -s)" = Linux ] || { echo 'botdoned requires Linux' >&2; exit 10; }
command -v systemctl >/dev/null || { echo 'systemd user services are required' >&2; exit 11; }
command -v flock >/dev/null || { echo 'flock is required for safe installation' >&2; exit 12; }
command -v sha256sum >/dev/null || { echo 'sha256sum is required' >&2; exit 13; }
root="$HOME/.botdone"
mkdir -p "$root/run" "$root/logs" "$root/credentials"
chmod 700 "$root" "$root/run" "$root/logs" "$root/credentials"
exec 9>"$root/run/install.lock"
flock -w 60 9 || { echo 'Another installation is in progress' >&2; exit 14; }
if systemctl --user is-active --quiet bots-supervisor.service; then
    echo 'Legacy bots-supervisor is active. Stop its tasks and service before installing botdoned.' >&2
    exit 15
fi
systemctl --user show-environment >/dev/null || { echo 'No systemd user session is available' >&2; exit 16; }
if [ -x "$root/botdoned" ] && "$root/botdoned" status >/dev/null 2>&1 && ! systemctl --user is-active --quiet botdoned.service; then
    echo 'An unmanaged botdoned is running. Stop it before enabling the user service.' >&2
    exit 20
fi
if [ -x "$root/botdoned" ] && systemctl --user is-active --quiet botdoned.service && ! "$root/botdoned" status >/dev/null 2>&1; then
    echo 'botdoned is active but cannot confirm task state; refusing an unsafe restart. Inspect service logs.' >&2
    exit 21
fi
existing_hash=''
if [ -f "$root/botdoned" ]; then existing_hash=$(sha256sum "$root/botdoned" | cut -d ' ' -f 1); fi
if [ "$existing_hash" != "$expected_hash" ]; then
    incoming="$root/botdoned.incoming.$$"
    trap 'rm -f "$incoming"; if [ -x "$root/botdoned" ]; then "$root/botdoned" resume >/dev/null 2>&1 || true; fi' EXIT HUP INT TERM
    cat > "$incoming"
    actual_hash=$(sha256sum "$incoming" | cut -d ' ' -f 1)
    [ "$actual_hash" = "$expected_hash" ] || { echo 'botdoned SHA-256 verification failed' >&2; exit 17; }
    chmod 700 "$incoming"
    [ "$("$incoming" version)" = "$expected_version" ] || { echo 'botdoned version verification failed' >&2; exit 18; }
    if systemctl --user is-active --quiet botdoned.service; then
        if ! "$root/botdoned" prepare-upgrade >/dev/null; then
            echo 'botdoned upgrade deferred: service is busy; using the installed compatible daemon' >&2
            "$root/botdoned" inspect
            exit 0
        fi
        systemctl --user stop botdoned.service
    fi
    legacy="${XDG_STATE_HOME:-$HOME/.local/state}/bots/supervisor.sqlite"
    if [ ! -f "$root/state.sqlite" ] && [ -f "$legacy" ]; then
        "$incoming" migrate-legacy "$legacy"
    fi
    if [ -f "$root/state.sqlite" ]; then
        "$incoming" backup
    fi
    mv -f "$incoming" "$root/botdoned"
    trap - EXIT HUP INT TERM
fi
unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
mkdir -p "$unit_dir"
# systemd expands %h itself; no shell interpolation in ExecStart.
cat > "$unit_dir/botdoned.service" <<'UNIT'
[Unit]
Description=BotDone daemon

[Service]
Type=simple
ExecStart="%h/.botdone/botdoned" serve
Restart=on-failure
RestartSec=3
UMask=0077
KillMode=control-group
TimeoutStopSec=15
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=default.target
UNIT
systemctl --user daemon-reload
systemctl --user enable botdoned.service >/dev/null
systemctl --user reset-failed botdoned.service >/dev/null 2>&1 || true
systemctl --user start botdoned.service
ready=0
while [ "$ready" -lt 15 ]; do
    if systemctl --user is-active --quiet botdoned.service && "$root/botdoned" inspect 2>/dev/null; then
        linger=$(loginctl show-user "$(id -u)" -p Linger --value 2>/dev/null || true)
        [ "$linger" = yes ] || echo 'Warning: lingering is not enabled; user services may stop after the final login. Ask an administrator to enable it.' >&2
        exit 0
    fi
    ready=$((ready + 1))
    sleep 0.1
done
journalctl --user -u botdoned.service -n 20 --no-pager >&2 || true
echo 'botdoned did not become healthy' >&2
exit 19
