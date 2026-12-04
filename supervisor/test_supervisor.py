import asyncio
import json
import os
from pathlib import Path
import shutil
import shlex
import signal
import sqlite3
import sys
import tempfile
import unittest
import uuid

SCRIPT = Path(__file__).with_name("bots_supervisor.py")
FAKE = SCRIPT.with_name("fixtures").joinpath("acp_backend.py").read_text()


class Client:
    def __init__(self, reader, writer):
        self.reader, self.writer = reader, writer
        self.pending, self.events = {}, asyncio.Queue()
        self.sequence = 0
        self.pump = asyncio.create_task(self.read())
        self.lease = None

    async def read(self):
        try:
            while line := await self.reader.readline():
                message = json.loads(line)
                if "id" in message:
                    future = self.pending.pop(message["id"], None)
                    if future and not future.done():
                        if "error" in message:
                            future.set_exception(RuntimeError(message["error"]["message"]))
                        else: future.set_result(message.get("result"))
                else:
                    await self.events.put(message)
        finally:
            for future in self.pending.values():
                if not future.done(): future.cancel()

    async def request(self, method, params):
        self.sequence += 1
        identity = self.sequence
        future = asyncio.get_running_loop().create_future()
        self.pending[identity] = future
        self.writer.write((json.dumps(dict(id=identity, method=method, params=params)) + "\n").encode())
        await self.writer.drain()
        return await asyncio.wait_for(future, 8)

    async def backend(self, message, request=None):
        return await self.request("bots/backend", dict(message=message, lease=self.lease, requestId=request or str(uuid.uuid4())))

    async def until(self, predicate):
        async def consume():
            while True:
                event = await self.events.get()
                if predicate(event): return event
        return await asyncio.wait_for(consume(), 8)

    async def close(self):
        self.writer.close()
        await self.writer.wait_closed()
        self.pump.cancel()
        await asyncio.gather(self.pump, return_exceptions=True)


class SupervisorTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="bots-", dir="/tmp"))
        self.socket = self.root / "s"
        self.backend = self.root / "backend"
        self.backend.write_text(FAKE)
        self.backend.chmod(0o700)
        self.bot = str(uuid.uuid4())
        self.clients = []
        self.process = None
        await self.start()

    async def start(self, timeout=10):
        self.process = await asyncio.create_subprocess_exec(sys.executable, str(SCRIPT), "serve", "--socket", str(self.socket), "--state", str(self.root / "state"), "--permission-timeout", str(timeout), stderr=asyncio.subprocess.PIPE)
        for _ in range(200):
            if self.process.returncode is not None:
                self.fail((await self.process.stderr.read()).decode())
            if self.socket.exists():
                try:
                    reader, writer = await asyncio.open_unix_connection(str(self.socket))
                    writer.close(); await writer.wait_closed()
                    return
                except (ConnectionRefusedError, FileNotFoundError): pass
            await asyncio.sleep(0.01)
        self.fail("Supervisor did not start")

    async def client(self, version=1, spec=None, resume=None, uncertain=False):
        reader, writer = await asyncio.open_unix_connection(str(self.socket))
        client = Client(reader, writer)
        self.clients.append(client)
        result = await client.request("bots/attach", dict(version=version, botId=self.bot, resumeSessionId=resume, taskUncertain=uncertain, spec=spec or dict(backend="dsh", cwd=str(self.root), executable=str(self.backend), profile="acp")))
        client.lease = result["lease"]
        return client, result

    async def subscribe(self, client, run, after=0):
        await client.request("bots/subscribe", dict(runId=run, after=after))

    async def asyncTearDown(self):
        for client in self.clients:
            await client.close()
        if self.process and self.process.returncode is None:
            self.process.terminate()
            await asyncio.wait_for(self.process.wait(), 10)
        if self.process:
            errors = (await self.process.stderr.read()).decode()
            self.assertNotIn("Traceback", errors)
        shutil.rmtree(self.root)

    async def test_detach_replay_approval_deduplication_and_leases(self):
        client, attached = await self.client()
        run = attached["snapshot"]["runId"]
        await self.subscribe(client, run)
        await client.backend(dict(id="new", method="session/new", params=dict(cwd=str(self.root), mcpServers=[])))
        request = str(uuid.uuid4())
        prompt = dict(id="prompt", method="session/prompt", params=dict(sessionId="session", prompt=[dict(type="text", text="work")]))
        pending = asyncio.create_task(client.backend(prompt, request))
        await client.until(lambda e: e.get("params", {}).get("message", {}).get("method") == "session/request_permission")
        await client.close()
        await asyncio.gather(pending, return_exceptions=True)
        await asyncio.sleep(0.05)
        restored, state = await self.client()
        self.assertEqual(state["snapshot"]["runId"], run)
        self.assertTrue(state["snapshot"]["running"])
        await self.subscribe(restored, run)
        permission = await restored.until(lambda e: e.get("method") == "bots/permission")
        context = permission["params"]["message"]["id"]
        observer, observed = await self.client()
        self.assertIsNone(observed["lease"])
        with self.assertRaisesRegex(RuntimeError, "another client"):
            await observer.backend(dict(id="x", method="session/new", params={}))
        await restored.backend(dict(id=context, result=dict(outcome=dict(outcome="selected", optionId="once"))))
        await restored.until(lambda e: e.get("params", {}).get("message", {}).get("method") == "bots/task_result")
        duplicate = await restored.backend(prompt, request)
        self.assertEqual(duplicate["result"]["stopReason"], "end_turn")
        self.assertEqual((self.root / "executions").read_text().splitlines(), ["executed"])
        expired = await restored.backend(dict(id=context, result=dict(outcome=dict(outcome="selected", optionId="once"))))
        self.assertIn("error", expired)
        snapshot = await restored.request("bots/snapshot", {})
        self.assertFalse(snapshot["running"])
        await restored.request("bots/stop", dict(lease=restored.lease))

    async def test_restart_marks_unknown_and_does_not_repeat_submission(self):
        client, attached = await self.client()
        await self.subscribe(client, attached["snapshot"]["runId"])
        await client.backend(dict(id="new", method="session/new", params={}))
        request = str(uuid.uuid4())
        prompt = dict(id="p", method="session/prompt", params=dict(sessionId="session", prompt=[]))
        pending = asyncio.create_task(client.backend(prompt, request))
        await client.until(lambda e: e.get("params", {}).get("message", {}).get("method") == "session/request_permission")
        self.process.kill()
        await self.process.wait()
        await asyncio.gather(pending, return_exceptions=True)
        await self.start()
        restored, state = await self.client()
        self.assertNotEqual(attached["snapshot"]["runId"], state["snapshot"]["runId"])
        self.assertTrue(state["snapshot"]["uncertain"])
        with self.assertRaisesRegex(RuntimeError, "uncertain"):
            await restored.backend(prompt, request)
        self.assertEqual((self.root / "executions").read_text().splitlines(), ["executed"])

    async def test_expired_permission_is_not_approved(self):
        self.process.terminate(); await self.process.wait()
        await self.start(timeout=0.15)
        client, attached = await self.client()
        await self.subscribe(client, attached["snapshot"]["runId"])
        await client.backend(dict(id="new", method="session/new", params={}))
        response = await client.backend(dict(id="p", method="session/prompt", params=dict(sessionId="session", prompt=[])))
        self.assertEqual(response["result"]["stopReason"], "cancelled")

    async def test_stopped_bot_can_change_configuration_without_old_session(self):
        client, attached = await self.client()
        await client.backend(dict(id="new", method="session/new", params={}))
        await client.request("bots/stop", dict(lease=client.lease))
        await client.close()
        other = self.root / "new-project"
        other.mkdir()
        restored, state = await self.client(spec=dict(backend="dsh", cwd=str(other), executable=str(self.backend), profile="acp"))
        self.assertNotEqual(attached["snapshot"]["runId"], state["snapshot"]["runId"])
        self.assertIsNone(state["snapshot"]["sessionId"])
        self.assertIsNotNone(restored.lease)

    async def test_absolute_backend_finds_its_sibling_runtime(self):
        binary = self.root / "runtime bin"
        binary.mkdir()
        executable = binary / "dsh"
        executable.write_text("#!/usr/bin/env bots-test-node\n")
        node = binary / "bots-test-node"
        node.write_text("#!/bin/sh\nexec " + shlex.quote(sys.executable) + " " + shlex.quote(str(self.backend)) + " \"$@\"\n")
        executable.chmod(0o700); node.chmod(0o700)
        client, state = await self.client(spec=dict(backend="dsh", cwd=str(self.root), executable=str(executable), profile="acp"))
        self.assertEqual(state["initialization"]["protocolVersion"], 1)
        self.assertIsNotNone(client.lease)

    async def test_legacy_session_resumes_without_replaying_task(self):
        client, state = await self.client(resume="legacy-session", uncertain=True)
        self.assertEqual(state["snapshot"]["sessionId"], "legacy-session")
        self.assertTrue(state["snapshot"]["uncertain"])
        self.assertFalse(state["snapshot"]["running"])
        self.assertFalse((self.root / "executions").exists())
        await client.close()
        await asyncio.sleep(0.05)
        restored, current = await self.client(resume="stale-other-session")
        self.assertEqual(current["snapshot"]["sessionId"], "legacy-session")
        self.assertEqual(current["snapshot"]["runId"], state["snapshot"]["runId"])
        self.assertIsNotNone(restored.lease)

    async def test_protocol_validation_proxy_and_permissions(self):
        with self.assertRaisesRegex(RuntimeError, "Incompatible"):
            await self.client(version=9)
        client, attached = await self.client()
        with self.assertRaisesRegex(RuntimeError, "cursor"):
            await self.subscribe(client, attached["snapshot"]["runId"], 999999)
        self.assertEqual(self.socket.stat().st_mode & 0o777, 0o600)
        proxy = await asyncio.create_subprocess_exec(sys.executable, str(SCRIPT), "proxy", "--socket", str(self.socket), stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
        proxy.stdin.write(b'{"id":1,"method":"unknown"}\n'); await proxy.stdin.drain()
        response = json.loads(await asyncio.wait_for(proxy.stdout.readline(), 5))
        self.assertEqual(response["id"], 1)
        self.assertIn("error", response)
        proxy.stdin.close()
        await asyncio.wait_for(proxy.wait(), 5)
        self.assertEqual(await proxy.stderr.read(), b"")
        db = sqlite3.connect(self.root / "state/supervisor.sqlite")
        self.assertEqual(db.execute("PRAGMA integrity_check").fetchone()[0], "ok")
        db.close()
