#!/usr/bin/python3
from pathlib import Path
from install_server_macos import endpoint, ORIGIN

print(ORIGIN + '/#token=' + endpoint(Path.home() / '.botdone/logs/server.stdout.log'))
