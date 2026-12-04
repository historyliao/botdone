#!/usr/bin/env python3
"""User-owned SSH/Unix-socket supervisor for Codex and ACP backends."""
import argparse
import asyncio
import ctypes
import fcntl
import json
import os
from pathlib import Path
import re
import signal
import socket
import sqlite3
import struct
import sys
import time
import uuid

VERSION = 1
LIMIT = 16 * 1024 * 1024


def encode(value):
    return (json.dumps(value, ensure_ascii=False, separators=(",", ":")) + "\n").encode()


def peer_uid(sock):
    if hasattr(socket, "SO_PEERCRED"):
        return struct.unpack("3i", sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))[1]
    uid, gid = ctypes.c_uint(), ctypes.c_uint()
    if ctypes.CDLL(None).getpeereid(sock.fileno(), ctypes.byref(uid), ctypes.byref(gid)) != 0:
        raise PermissionError("Cannot verify socket peer")
    return uid.value


class Journal:
    def __init__(self, root):
        root.mkdir(mode=0o700, parents=True, exist_ok=True)
        os.chmod(root, 0o700)
        self.lock = (root / "supervisor.lock").open("a+")
        fcntl.flock(self.lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        self.db = sqlite3.connect(root / "supervisor.sqlite")
        if self.db.execute("PRAGMA user_version").fetchone()[0] not in (0, 1):
            raise RuntimeError("Unsupported supervisor database version")
        self.db.execute("PRAGMA journal_mode=WAL")
        self.db.execute("PRAGMA synchronous=FULL")
        self.db.executescript("""
            CREATE TABLE IF NOT EXISTS runs(bot TEXT PRIMARY KEY, run TEXT NOT NULL, spec TEXT NOT NULL, snapshot TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS events(bot TEXT, run TEXT, seq INTEGER, payload TEXT NOT NULL, PRIMARY KEY(bot,run,seq));
            CREATE TABLE IF NOT EXISTS commands(bot TEXT, request TEXT, run TEXT NOT NULL, response TEXT, PRIMARY KEY(bot,request));
        """)
        self.db.execute("PRAGMA user_version=1")
        self.db.commit()
        os.chmod(root / "supervisor.sqlite", 0o600)

    def previous(self, bot, spec):
        row = self.db.execute("SELECT spec,snapshot FROM runs WHERE bot=?", (bot,)).fetchone()
        return json.loads(row[1]) if row and json.loads(row[0]) == spec else {}

    def state(self, runner, event=None):
        with self.db:
            if event is not None:
                self.db.execute("INSERT INTO events VALUES(?,?,?,?)", (runner.bot, runner.run, runner.seq, json.dumps(event)))
            self.db.execute("INSERT OR REPLACE INTO runs VALUES(?,?,?,?)", (runner.bot, runner.run, json.dumps(runner.spec), json.dumps(runner.snapshot())))


class Peer:
    def __init__(self, writer):
        self.writer = writer
        self.queue = asyncio.Queue(128)
        self.closed = False
        self.runner = None
        self.subscribed = False
        self.lease = None

    def emit(self, message):
        if self.closed:
            return
        try:
            self.queue.put_nowait(message)
        except asyncio.QueueFull:
            self.closed = True
            self.writer.close()

    async def pump(self):
        while True:
            message = await self.queue.get()
            self.writer.write(encode(message))
            await self.writer.drain()


class Runner:
    def __init__(self, service, bot, spec, resume_session=None, task_uncertain=False):
        self.service, self.bot, self.spec = service, bot, spec
        self.run = str(uuid.uuid4())
        self.seq = 0
        previous = service.journal.previous(bot, spec)
        self.session = previous.get("sessionId") if previous else resume_session
        self.config = previous.get("configOptions", [])
        self.model = previous.get("model", "")
        self.uncertain = (previous.get("running", False) or previous.get("uncertain", False)) if previous else task_uncertain
        self.running, self.turn, self.dead = False, None, False
        self.pending, self.permissions, self.peers = {}, {}, set()
        self.owner = None
        self.process = None
        self.serial = 0
        self.tasks = set()
        self.diagnostic = ""
        self.initialized = {}
        self.ready = asyncio.create_task(self.start())

    def spawn(self, coroutine):
        task = asyncio.create_task(coroutine)
        self.tasks.add(task)
        task.add_done_callback(self.tasks.discard)
        return task

    def snapshot(self):
        return dict(botId=self.bot, runId=self.run, seq=self.seq, sessionId=self.session,
                    running=self.running, turnId=self.turn, uncertain=self.uncertain,
                    configOptions=self.config, model=self.model, dead=self.dead, diagnostic=self.diagnostic)

    def record(self, message):
        self.seq += 1
        try:
            self.service.journal.state(self, message)
        except sqlite3.Error:
            self.dead = True
            if self.process and self.process.returncode is None:
                self.process.terminate()
            raise
        event = dict(method="bots/event", params=dict(runId=self.run, seq=self.seq, message=message))
        for peer in tuple(self.peers):
            if peer.subscribed:
                peer.emit(event)

    def state_event(self):
        self.record(dict(method="bots/state", params=self.snapshot()))

    async def write(self, message):
        if not self.process or self.process.returncode is not None:
            raise RuntimeError("Backend is not running; task outcome may be uncertain")
        self.process.stdin.write(encode(message))
        await self.process.stdin.drain()

    async def call(self, method, params, timeout=30):
        self.serial += 1
        key = "backend-" + str(self.serial)
        future = asyncio.get_running_loop().create_future()
        self.pending[key] = future
        try:
            await self.write(dict(jsonrpc="2.0", id=key, method=method, params=params))
            return await asyncio.wait_for(asyncio.shield(future), timeout) if timeout else await future
        finally:
            self.pending.pop(key, None)

    async def start(self):
        executable = self.spec["executable"]
        args = [executable] + (["--profile", self.spec["profile"]] if self.spec["backend"] == "dsh" else ["app-server", "--listen", "stdio://"])
        environment = os.environ.copy()
        if os.path.isabs(executable):
            environment["PATH"] = str(Path(executable).parent) + os.pathsep + environment.get("PATH", "")
        self.process = await asyncio.create_subprocess_exec(*args, cwd=self.spec["cwd"], env=environment,
            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
            start_new_session=True, limit=LIMIT + 1)
        self.spawn(self.read())
        self.spawn(self.read_stderr())
        dsh = self.spec["backend"] == "dsh"
        params = dict(protocolVersion=1, clientCapabilities=dict(fs=dict(readTextFile=False, writeTextFile=False), terminal=False), clientInfo=dict(name="bots-supervisor", version="1")) if dsh else dict(clientInfo=dict(name="bots_supervisor", title="bots", version="1"))
        self.initialized = await self.call("initialize", params)
        if not dsh:
            await self.write(dict(method="initialized"))
        if self.session:
            try:
                if dsh:
                    if "resume" not in self.initialized.get("agentCapabilities", {}).get("sessionCapabilities", {}):
                        raise RuntimeError("Backend cannot resume the previous session")
                    result = await self.call("session/resume", dict(sessionId=self.session, cwd=self.spec["cwd"], mcpServers=[]))
                    self.config = result.get("configOptions", [])
                else:
                    await self.call("thread/resume", dict(threadId=self.session, cwd=self.spec["cwd"], approvalPolicy="on-request", sandbox="workspace-write"))
            except Exception as error:
                self.diagnostic += "\nSession restore failed: " + str(error)
                self.uncertain = True
                self.session = None
        self.state_event()

    async def read_stderr(self):
        while data := await self.process.stderr.read(4096):
            self.diagnostic = (self.diagnostic + data.decode(errors="replace"))[-32768:]

    async def read(self):
        try:
            while line := await self.process.stdout.readline():
                message = json.loads(line)
                method = message.get("method")
                if method:
                    if "id" in message:
                        context = str(uuid.uuid4())
                        self.permissions[context] = (message, time.monotonic() + self.service.permission_timeout)
                        message = dict(message, id=context)
                        self.spawn(self.expire_permission(context))
                    params = message.get("params", {})
                    if method == "turn/started":
                        self.running = True
                        self.turn = params.get("turn", {}).get("id")
                    elif method == "turn/completed":
                        self.running, self.uncertain = False, False
                        self.turn = None
                        self.resolve_permissions()
                    elif method == "session/update" and params.get("update", {}).get("sessionUpdate") == "config_option_update":
                        self.config = params["update"].get("configOptions", self.config)
                    elif method == "serverRequest/resolved":
                        self.resolve_permissions(params.get("requestId"))
                    self.record(message)
                else:
                    future = self.pending.get(message.get("id"))
                    if future and not future.done():
                        if "error" in message:
                            future.set_exception(RuntimeError(message["error"].get("message", "Backend error")))
                        else:
                            future.set_result(message.get("result", {}))
        except Exception as error:
            self.diagnostic += "\n" + str(error)
        finally:
            self.dead = True
            self.uncertain = self.uncertain or self.running
            self.running = False
            self.permissions.clear()
            for future in self.pending.values():
                if not future.done():
                    future.set_exception(RuntimeError("Backend disconnected; task outcome is uncertain"))
            self.state_event()

    def resolve_permissions(self, original_id=None):
        for context, (message, _) in tuple(self.permissions.items()):
            if original_id is None or message.get("id") == original_id:
                self.permissions.pop(context, None)
                self.record(dict(method="bots/permission_resolved", params=dict(contextId=context)))

    async def expire_permission(self, context):
        await asyncio.sleep(self.service.permission_timeout)
        pending = self.permissions.pop(context, None)
        if not pending or self.dead:
            return
        message = pending[0]
        result = dict(outcome=dict(outcome="cancelled")) if self.spec["backend"] == "dsh" else dict(decision="decline")
        await self.write(dict(jsonrpc="2.0", id=message["id"], result=result))
        self.record(dict(method="bots/permission_resolved", params=dict(contextId=context)))

    async def execute(self, message):
        method, params = message.get("method"), message.get("params", {})
        if method == "initialize":
            return self.initialized
        if method == "initialized":
            return {}
        if method in ("session/new", "session/resume", "session/close", "thread/start", "thread/resume") and self.running:
            raise RuntimeError("Stop the current task before changing sessions")
        task = method in ("session/prompt", "turn/start")
        if task:
            if self.running:
                raise RuntimeError("A task is already running")
            self.running, self.uncertain = True, False
            self.state_event()
        if method == "session/prompt":
            self.record(dict(method="bots/user", params=dict(sessionId=params.get("sessionId"), id=str(uuid.uuid4()), text="\n".join(p.get("text", "") for p in params.get("prompt", [])))))
        try:
            if "id" not in message:
                await self.write(dict(message, jsonrpc="2.0"))
                return {}
            result = await self.call(method, params, None if method == "session/prompt" else 30)
            if method in ("session/new", "session/resume"):
                self.session = result.get("sessionId", params.get("sessionId"))
                self.config = result.get("configOptions", [])
            elif method in ("thread/start", "thread/resume"):
                self.session = result.get("thread", {}).get("id")
                self.model = result.get("model", "")
            elif method == "turn/start":
                self.turn = result.get("turn", {}).get("id")
            elif method == "session/close":
                self.session = None
            if method == "session/prompt":
                self.running, self.uncertain = False, False
                self.resolve_permissions()
                self.record(dict(method="bots/task_result", params=dict(sessionId=self.session, stopReason=result.get("stopReason"))))
            self.state_event()
            return result
        except Exception:
            if task:
                self.running, self.uncertain = False, True
                self.state_event()
            raise

    async def stop(self, force=False):
        if self.running and not force:
            raise RuntimeError("Cancel and await the task before stopping this Bot")
        if self.process and self.process.returncode is None:
            if not self.running and self.session and "close" in self.initialized.get("agentCapabilities", {}).get("sessionCapabilities", {}):
                try:
                    await self.call("session/close", dict(sessionId=self.session), timeout=3)
                except Exception:
                    if not force:
                        raise
            os.killpg(self.process.pid, signal.SIGTERM)
            try:
                await asyncio.wait_for(self.process.wait(), 3)
            except asyncio.TimeoutError:
                os.killpg(self.process.pid, signal.SIGKILL)
                await self.process.wait()
        for task in tuple(self.tasks):
            task.cancel()
        self.dead = True
        self.state_event()


class Service:
    def __init__(self, root, permission_timeout=300):
        self.journal = Journal(root)
        self.runners = {}
        self.commands = {}
        self.permission_timeout = permission_timeout

    def validate(self, params):
        uuid.UUID(params["botId"])
        spec = params["spec"]
        if spec.get("backend") not in ("codex", "dsh") or not os.path.isabs(spec.get("cwd", "")):
            raise ValueError("Invalid backend or absolute working directory")
        executable = spec.get("executable", "")
        if not executable or "\0" in executable or ("/" in executable and not os.path.isabs(executable)):
            raise ValueError("Invalid executable")
        if not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_.-]*", spec.get("profile", "acp")):
            raise ValueError("Invalid DSH profile")
        return {key: spec.get(key, "acp" if key == "profile" else "") for key in ("backend", "cwd", "executable", "profile")}

    async def dispatch(self, peer, method, params):
        if method == "bots/attach":
            if params.get("version") != VERSION:
                raise ValueError("Incompatible bots management protocol")
            spec = self.validate(params)
            bot = params["botId"]
            runner = self.runners.get(bot)
            if runner and not runner.dead and runner.spec != spec:
                raise ValueError("Stop the old Bot before changing its runtime configuration")
            if runner is None or runner.dead:
                if runner:
                    await runner.stop(force=True)
                resume_session = params.get("resumeSessionId")
                if resume_session is not None and (not isinstance(resume_session, str) or not resume_session or len(resume_session) > 4096):
                    raise ValueError("Invalid saved session identity")
                runner = Runner(self, bot, spec, resume_session, params.get("taskUncertain") is True)
                self.runners[bot] = runner
            try:
                await asyncio.shield(runner.ready)
            except Exception:
                runner.dead = True
                await runner.stop(force=True)
                raise
            if runner.dead:
                raise RuntimeError("Backend exited during initialization: " + runner.diagnostic)
            peer.runner = runner
            runner.peers.add(peer)
            if runner.owner is None or runner.owner.closed:
                runner.owner = peer
                peer.lease = str(uuid.uuid4())
            return dict(version=VERSION, lease=peer.lease, initialization=runner.initialized, snapshot=runner.snapshot())
        runner = peer.runner
        if not runner:
            raise ValueError("Attach first")
        if method == "bots/subscribe":
            cursor = params.get("after", 0) if params.get("runId") == runner.run else 0
            if not isinstance(cursor, int) or cursor < 0 or cursor > runner.seq:
                raise ValueError("Invalid event cursor")
            while True:
                rows = self.journal.db.execute("SELECT seq,payload FROM events WHERE bot=? AND run=? AND seq>? ORDER BY seq LIMIT 64", (runner.bot, runner.run, cursor)).fetchall()
                if not rows:
                    peer.subscribed = True
                    break
                for seq, payload in rows:
                    if peer.closed:
                        raise ConnectionError("Subscriber disconnected")
                    await peer.queue.put(dict(method="bots/event", params=dict(runId=runner.run, seq=seq, message=json.loads(payload))))
                    cursor = seq
            for context, (message, _) in runner.permissions.items():
                peer.emit(dict(method="bots/permission", params=dict(message=dict(message, id=context))))
            peer.emit(dict(method="bots/snapshot", params=runner.snapshot()))
            return {}
        if method == "bots/snapshot":
            return runner.snapshot()
        if method == "bots/detach":
            peer.closed = True
            return {}
        if runner.owner is not peer or params.get("lease") != peer.lease:
            raise PermissionError("Bot is controlled by another client or this lease expired")
        if method == "bots/stop":
            await runner.stop(bool(params.get("force", False)))
            return {}
        if method != "bots/backend":
            raise ValueError("Unsupported bots method")
        request = params["requestId"]
        message = params["message"]
        if not isinstance(request, str) or not request or len(request) > 200:
            raise ValueError("Invalid request identity")
        key = (runner.bot, request)
        if key in self.commands:
            return await asyncio.shield(self.commands[key])
        stored = self.journal.db.execute("SELECT response FROM commands WHERE bot=? AND request=?", key).fetchone()
        if stored:
            if stored[0] is None:
                raise RuntimeError("Submission outcome is uncertain; inspect the task before retrying")
            return json.loads(stored[0])
        with self.journal.db:
            self.journal.db.execute("INSERT INTO commands VALUES(?,?,?,NULL)", (runner.bot, request, runner.run))

        async def execute():
            try:
                if "method" not in message:
                    context = message.get("id")
                    pending = runner.permissions.get(context)
                    if not pending or pending[1] <= time.monotonic():
                        raise ValueError("Permission request expired or belongs to an old run")
                    runner.permissions.pop(context)
                    await runner.write(dict(message, id=pending[0]["id"], jsonrpc="2.0"))
                    runner.record(dict(method="bots/permission_resolved", params=dict(contextId=context)))
                    response = {}
                else:
                    result = await runner.execute(message)
                    response = dict(result=result)
            except Exception as error:
                response = dict(error=dict(code=-32000, message=str(error)))
            with self.journal.db:
                self.journal.db.execute("UPDATE commands SET response=? WHERE bot=? AND request=?", (json.dumps(response), *key))
            return response
        task = asyncio.create_task(execute())
        self.commands[key] = task
        task.add_done_callback(lambda _: self.commands.pop(key, None))
        try:
            return await asyncio.shield(task)
        finally:
            if task.done():
                self.commands.pop(key, None)

    async def client(self, reader, writer):
        peer = Peer(writer)
        pump = asyncio.create_task(peer.pump())
        handlers = set()

        async def handle(message):
            try:
                result = await self.dispatch(peer, message.get("method"), message.get("params", {}))
                response = dict(id=message.get("id"), result=result)
            except Exception as error:
                response = dict(id=message.get("id"), error=dict(code=-32000, message=str(error)))
            if "id" in message:
                await peer.queue.put(response)
        try:
            if peer_uid(writer.get_extra_info("socket")) != os.getuid():
                raise PermissionError("Wrong socket owner")
            while line := await reader.readline():
                message = json.loads(line)
                task = asyncio.create_task(handle(message))
                handlers.add(task)
                task.add_done_callback(handlers.discard)
        except (ValueError, ConnectionError, asyncio.IncompleteReadError):
            pass
        finally:
            peer.closed = True
            if peer.runner:
                peer.runner.peers.discard(peer)
            for task in handlers:
                task.cancel()
            pump.cancel()
            writer.close()
            await writer.wait_closed()


async def serve(args):
    os.umask(0o077)
    service = Service(args.state, args.permission_timeout)
    path = args.socket
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chmod(path.parent, 0o700)
    if path.exists():
        probe = socket.socket(socket.AF_UNIX)
        try:
            probe.connect(str(path))
        except ConnectionRefusedError:
            path.unlink()
        else:
            raise RuntimeError("Socket is already serving another process")
        finally:
            probe.close()
    server = await asyncio.start_unix_server(service.client, path=str(path), limit=LIMIT + 1)
    os.chmod(path, 0o600)
    stop = asyncio.Event()
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGTERM, signal.SIGINT):
        loop.add_signal_handler(sig, stop.set)
    async with server:
        await stop.wait()
    for runner in service.runners.values():
        await runner.stop(force=True)
    path.unlink(missing_ok=True)


async def proxy(args):
    reader, writer = await asyncio.open_unix_connection(str(args.socket), limit=LIMIT + 1)
    incoming = asyncio.StreamReader(limit=LIMIT + 1)
    await asyncio.get_running_loop().connect_read_pipe(lambda: asyncio.StreamReaderProtocol(incoming), sys.stdin.buffer)

    async def upload():
        while line := await incoming.readline():
            writer.write(line)
            await writer.drain()
    async def download():
        while line := await reader.readline():
            sys.stdout.buffer.write(line)
            sys.stdout.buffer.flush()
    tasks = [asyncio.create_task(upload()), asyncio.create_task(download())]
    await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
    for task in tasks:
        task.cancel()
    writer.close()
    await writer.wait_closed()


def main():
    root = Path(os.environ.get("XDG_STATE_HOME", str(Path.home() / ".local/state"))) / "bots"
    runtime = Path(os.environ["XDG_RUNTIME_DIR"]) / "bots" if os.environ.get("XDG_RUNTIME_DIR") else root / "run"
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=("serve", "proxy"))
    parser.add_argument("--socket", type=Path, default=runtime / "control.sock")
    parser.add_argument("--state", type=Path, default=root)
    parser.add_argument("--permission-timeout", type=float, default=300)
    args = parser.parse_args()
    if args.permission_timeout <= 0:
        parser.error("permission-timeout must be positive")
    asyncio.run(serve(args) if args.mode == "serve" else proxy(args))


if __name__ == "__main__":
    main()
