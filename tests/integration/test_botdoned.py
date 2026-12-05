import asyncio
import base64
import hashlib
import json
import os
from pathlib import Path
import shutil
import shlex
import ssl
import sqlite3
import struct
import tempfile
import unittest
import uuid
from urllib.parse import urlsplit

SCRIPT = Path(__file__).resolve().parents[2] / '.build/daemon/botdoned-host'
FAKE = Path(__file__).resolve().parents[2].joinpath('internal/botdoned/testdata/acp_backend.py').read_text()


class WebSocketWriter:
    def __init__(self, writer): self.writer = writer
    def write(self, data, opcode=1):
        mask = os.urandom(4)
        size = len(data)
        header = bytes([0x80 | opcode])
        if size < 126: header += bytes([0x80 | size])
        elif size < 65536: header += bytes([0x80 | 126]) + struct.pack('!H', size)
        else: header += bytes([0x80 | 127]) + struct.pack('!Q', size)
        self.writer.write(header + mask + bytes(value ^ mask[index % 4] for index, value in enumerate(data)))
    async def drain(self): await self.writer.drain()
    def close(self): self.writer.close()
    async def wait_closed(self):
        try: await self.writer.wait_closed()
        except (ConnectionError, ssl.SSLError): pass


class WebSocketReader:
    def __init__(self, reader, writer): self.reader, self.writer = reader, writer
    async def readline(self):
        while True:
            try: first, second = await self.reader.readexactly(2)
            except asyncio.IncompleteReadError: return b''
            size = second & 127
            if size == 126: size = struct.unpack('!H', await self.reader.readexactly(2))[0]
            elif size == 127: size = struct.unpack('!Q', await self.reader.readexactly(8))[0]
            if size > 16 * 1024 * 1024: raise ValueError('oversized frame')
            payload = await self.reader.readexactly(size)
            if first & 15 == 8: return b''
            if first & 15 == 9:
                self.writer.write(payload, opcode=10); await self.writer.drain(); continue
            if first & 15 in (1, 2): return payload + b'\n'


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
                if 'id' in message:
                    future = self.pending.pop(message['id'], None)
                    if future and not future.done():
                        if 'error' in message: future.set_exception(RuntimeError(message['error']['message']))
                        else: future.set_result(message.get('result'))
                else: await self.events.put(message)
        finally:
            for future in self.pending.values():
                if not future.done(): future.cancel()
    async def request(self, method, params):
        self.sequence += 1
        future = asyncio.get_running_loop().create_future()
        self.pending[self.sequence] = future
        self.writer.write(json.dumps(dict(id=self.sequence, method=method, params=params)).encode())
        await self.writer.drain()
        return await asyncio.wait_for(future, 8)
    async def backend(self, message, request=None):
        return await self.request('bots/backend', dict(message=message, lease=self.lease, requestId=request or str(uuid.uuid4())))
    async def until(self, predicate):
        async def consume():
            while True:
                event = await self.events.get()
                if predicate(event): return event
        return await asyncio.wait_for(consume(), 8)
    async def close(self):
        self.writer.close(); await self.writer.wait_closed(); self.pump.cancel()
        await asyncio.gather(self.pump, return_exceptions=True)


class DaemonTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.root = Path(tempfile.mkdtemp(prefix='botdone-', dir='/tmp'))
        self.state = self.root / 'state'
        self.backend = self.root / 'backend'
        self.backend.write_text(FAKE); self.backend.chmod(0o700)
        self.bot = str(uuid.uuid4()); self.clients = []; self.process = None
        await self.start()
    async def command(self, name):
        proc = await asyncio.create_subprocess_exec(str(SCRIPT), '--root', str(self.state), name, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
        stdout, stderr = await proc.communicate()
        return proc.returncode, stdout, stderr
    async def start(self, timeout=10):
        code, _, stderr = await self.command('init')
        self.assertEqual(code, 0, stderr)
        config = json.loads((self.state / 'config.json').read_text())
        config['permissionTimeout'] = timeout
        (self.state / 'config.json').write_text(json.dumps(config))
        self.config = config
        self.process = await asyncio.create_subprocess_exec(str(SCRIPT), '--root', str(self.state), 'serve', stderr=asyncio.subprocess.PIPE)
        for _ in range(200):
            if self.process.returncode is not None: self.fail((await self.process.stderr.read()).decode())
            code, output, _ = await self.command('inspect')
            if code == 0:
                self.endpoint = json.loads(output)
                return
            await asyncio.sleep(0.01)
        self.fail('botdoned did not become healthy')
    async def connection(self, token=None):
        context = ssl.create_default_context(cadata=ssl.DER_cert_to_PEM_cert(base64.b64decode(self.config['certificate'])))
        port = urlsplit(self.endpoint['url']).port
        reader, writer = await asyncio.open_connection('127.0.0.1', port, ssl=context, server_hostname='localhost')
        key = base64.b64encode(os.urandom(16)).decode()
        token = self.config['token'] if token is None else token
        writer.write(('GET /ws HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: ' + key + '\r\nAuthorization: Bearer ' + token + '\r\n\r\n').encode())
        await writer.drain()
        headers = await reader.readuntil(b'\r\n\r\n')
        if b' 101 ' not in headers:
            writer.close(); await writer.wait_closed()
            raise RuntimeError(headers.decode())
        wrapped = WebSocketWriter(writer)
        return WebSocketReader(reader, wrapped), wrapped
    async def client(self, version=1, spec=None, resume=None, uncertain=False):
        reader, writer = await self.connection()
        client = Client(reader, writer); self.clients.append(client)
        result = await client.request('bots/attach', dict(version=version, botId=self.bot, resumeSessionId=resume, taskUncertain=uncertain, spec=spec or dict(backend='dsh', cwd=str(self.root), executable=str(self.backend), profile='acp')))
        client.lease = result['lease']; return client, result
    async def subscribe(self, client, run, after=0):
        await client.request('bots/subscribe', dict(runId=run, after=after))
    async def asyncTearDown(self):
        for client in self.clients: await client.close()
        if self.process and self.process.returncode is None:
            self.process.terminate(); await asyncio.wait_for(self.process.wait(), 10)
        if self.process:
            errors = (await self.process.stderr.read()).decode()
            self.assertNotIn('panic:', errors)
        shutil.rmtree(self.root)

    async def test_detach_replay_approval_deduplication_and_leases(self):
        client, attached = await self.client(); run = attached['snapshot']['runId']
        await self.subscribe(client, run)
        await client.backend(dict(id='new', method='session/new', params=dict(cwd=str(self.root), mcpServers=[])))
        request = str(uuid.uuid4())
        prompt = dict(id='prompt', method='session/prompt', params=dict(sessionId='session', prompt=[dict(type='text', text='work')]))
        pending = asyncio.create_task(client.backend(prompt, request))
        await client.until(lambda e: e.get('params', {}).get('message', {}).get('method') == 'session/request_permission')
        await client.close(); await asyncio.gather(pending, return_exceptions=True); await asyncio.sleep(0.05)
        restored, state = await self.client()
        self.assertEqual(state['snapshot']['runId'], run); self.assertTrue(state['snapshot']['running'])
        await self.subscribe(restored, run)
        permission = await restored.until(lambda e: e.get('method') == 'bots/permission')
        context = permission['params']['message']['id']
        observer, observed = await self.client(); self.assertIsNone(observed['lease'])
        with self.assertRaisesRegex(RuntimeError, 'another client'):
            await observer.backend(dict(id='x', method='session/new', params={}))
        await restored.backend(dict(id=context, result=dict(outcome=dict(outcome='selected', optionId='once'))))
        await restored.until(lambda e: e.get('params', {}).get('message', {}).get('method') == 'bots/task_result')
        duplicate = await restored.backend(prompt, request)
        self.assertEqual(duplicate['result']['stopReason'], 'end_turn')
        self.assertEqual((self.root / 'executions').read_text().splitlines(), ['executed'])
        expired = await restored.backend(dict(id=context, result=dict(outcome=dict(outcome='selected', optionId='once'))))
        self.assertIn('error', expired)
        await restored.request('bots/stop', dict(lease=restored.lease))

    async def test_restart_marks_unknown_and_does_not_repeat_submission(self):
        client, attached = await self.client(); await self.subscribe(client, attached['snapshot']['runId'])
        await client.backend(dict(id='new', method='session/new', params={}))
        request = str(uuid.uuid4()); prompt = dict(id='p', method='session/prompt', params=dict(sessionId='session', prompt=[]))
        pending = asyncio.create_task(client.backend(prompt, request))
        await client.until(lambda e: e.get('params', {}).get('message', {}).get('method') == 'session/request_permission')
        self.process.kill(); await self.process.wait(); await asyncio.gather(pending, return_exceptions=True)
        await self.start(); restored, state = await self.client()
        self.assertNotEqual(attached['snapshot']['runId'], state['snapshot']['runId']); self.assertTrue(state['snapshot']['uncertain'])
        with self.assertRaisesRegex(RuntimeError, 'uncertain'): await restored.backend(prompt, request)
        self.assertEqual((self.root / 'executions').read_text().splitlines(), ['executed'])

    async def test_expired_permission_is_not_approved(self):
        self.process.terminate(); await self.process.wait(); await self.start(timeout=0.15)
        client, attached = await self.client(); await self.subscribe(client, attached['snapshot']['runId'])
        await client.backend(dict(id='new', method='session/new', params={}))
        response = await client.backend(dict(id='p', method='session/prompt', params=dict(sessionId='session', prompt=[])))
        self.assertEqual(response['result']['stopReason'], 'cancelled')

    async def test_absolute_backend_finds_its_sibling_runtime(self):
        binary = self.root / 'runtime bin'; binary.mkdir()
        executable = binary / 'dsh'; executable.write_text('#!/usr/bin/env botdone-test-node\n')
        node = binary / 'botdone-test-node'; node.write_text('#!/bin/sh\nexec ' + shlex.quote(shutil.which('python3')) + ' ' + shlex.quote(str(self.backend)) + ' "$@"\n')
        executable.chmod(0o700); node.chmod(0o700)
        client, state = await self.client(spec=dict(backend='dsh', cwd=str(self.root), executable=str(executable), profile='acp'))
        self.assertEqual(state['initialization']['protocolVersion'], 1); self.assertIsNotNone(client.lease)

    async def test_legacy_session_resumes_without_replaying_task(self):
        client, state = await self.client(resume='legacy-session', uncertain=True)
        self.assertEqual(state['snapshot']['sessionId'], 'legacy-session'); self.assertTrue(state['snapshot']['uncertain'])
        self.assertFalse((self.root / 'executions').exists())
        await client.close(); await asyncio.sleep(0.05)
        _, current = await self.client(resume='stale-other-session')
        self.assertEqual(current['snapshot']['sessionId'], 'legacy-session')

    async def test_protocol_authentication_and_quiesce(self):
        with self.assertRaisesRegex(RuntimeError, '401'): await self.connection(token='wrong')
        with self.assertRaisesRegex(RuntimeError, 'incompatible'): await self.client(version=9)
        client, attached = await self.client()
        with self.assertRaisesRegex(RuntimeError, 'cursor'): await self.subscribe(client, attached['snapshot']['runId'], 99999)
        code, _, _ = await self.command('prepare-upgrade'); self.assertEqual(code, 0)
        with self.assertRaisesRegex(RuntimeError, 'upgrade'): await client.backend(dict(id='new', method='session/new', params={}))
        code, _, _ = await self.command('resume'); self.assertEqual(code, 0)
        await client.backend(dict(id='new', method='session/new', params={}))
        pending = asyncio.create_task(client.backend(dict(id='p', method='session/prompt', params=dict(sessionId='session', prompt=[]))))
        await self.subscribe(client, attached['snapshot']['runId'])
        await client.until(lambda e: e.get('params', {}).get('message', {}).get('method') == 'session/request_permission')
        code, _, stderr = await self.command('prepare-upgrade'); self.assertNotEqual(code, 0); self.assertIn(b'busy', stderr)
        await client.close(); await asyncio.gather(pending, return_exceptions=True)
        self.assertEqual((self.state / 'credentials/server.key').stat().st_mode & 0o777, 0o600)
        db = sqlite3.connect(self.state / 'state.sqlite'); self.assertEqual(db.execute('PRAGMA integrity_check').fetchone()[0], 'ok'); db.close()
