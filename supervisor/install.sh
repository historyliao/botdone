#!/bin/sh
set -eu
[ "$(uname -s)" = Linux ] || { echo 'This installer requires Linux with a systemd user session.' >&2; exit 1; }
command -v python3 >/dev/null
command -v systemctl >/dev/null
script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
install_dir="$HOME/.local/lib/bots"
unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
mkdir -p "$install_dir" "$unit_dir"
chmod 700 "$install_dir"
install -m 700 "$script_dir/bots_supervisor.py" "$install_dir/bots_supervisor.py"
python3 - "$unit_dir/bots-supervisor.service" "$install_dir/bots_supervisor.py" <<'PY'
import pathlib, sys
path, executable = map(pathlib.Path, sys.argv[1:])
quoted = str(executable).replace('\\', '\\\\').replace('"', '\\"').replace('%', '%%')
path.write_text('[Unit]\nDescription=bots remote supervisor\n\n[Service]\nType=simple\nExecStart=/usr/bin/env python3 "' + quoted + '" serve\nRestart=on-failure\nRestartSec=3\nUMask=0077\nKillMode=control-group\nTimeoutStopSec=15\n\n[Install]\nWantedBy=default.target\n')
PY
systemctl --user daemon-reload
systemctl --user enable --now bots-supervisor.service
systemctl --user is-active bots-supervisor.service
printf '%s\n' 'Installed. For survival after the last SSH logout, enable user lingering through your system administrator: loginctl enable-linger <user>'
