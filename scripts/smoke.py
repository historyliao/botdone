import json
import os
import selectors
import shutil
import subprocess
import sys
import tempfile
import time


def run(binary):
    resolved = shutil.which(binary)
    if not resolved:
        raise RuntimeError(f"Cannot find Codex: {binary}")
    with tempfile.TemporaryDirectory(prefix="remote-codex-smoke-") as home:
        env = dict(os.environ, CODEX_HOME=home)
        with open(os.path.join(home, "stderr.log"), "w+") as diagnostic:
            process = subprocess.Popen(
                [resolved, "app-server", "--listen", "stdio://"],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                stderr=diagnostic, env=env,
            )
            selector = selectors.DefaultSelector()
            selector.register(process.stdout, selectors.EVENT_READ)
            buffer = b""

            def send(message):
                process.stdin.write(json.dumps(message).encode() + b"\n")
                process.stdin.flush()

            def response(request_id):
                nonlocal buffer
                deadline = time.monotonic() + 20
                while time.monotonic() < deadline:
                    if b"\n" not in buffer:
                        if not selector.select(timeout=0.5):
                            continue
                        chunk = os.read(process.stdout.fileno(), 65536)
                        if not chunk:
                            raise RuntimeError("Codex exited before responding")
                        buffer += chunk
                    while b"\n" in buffer:
                        line, buffer = buffer.split(b"\n", 1)
                        if not line.strip():
                            continue
                        item = json.loads(line)
                        if item.get("id") == request_id:
                            if "error" in item:
                                raise RuntimeError(str(item["error"]))
                            return item["result"]
                raise TimeoutError("Codex protocol timed out")

            try:
                send({"id": "init", "method": "initialize", "params": {
                    "clientInfo": {"name": "remote_codex_smoke", "title": "Remote Codex smoke", "version": "0.1.0"}
                }})
                initialized = response("init")
                send({"method": "initialized", "params": {}})
                send({"id": "list", "method": "thread/list", "params": {
                    "cwd": home, "limit": 5, "modelProviders": [], "sortKey": "updated_at"
                }})
                listed = response("list")
                assert isinstance(listed["data"], list)
                print("PASS: actual Codex initialize → initialized → thread/list")
                print("Backend:", initialized.get("userAgent", "unknown"))
                print("Isolated CODEX_HOME; no turn/start or model request sent.")
            finally:
                selector.close()
                process.stdin.close()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()


if __name__ == "__main__":
    run(sys.argv[1] if len(sys.argv) > 1 else "codex")
