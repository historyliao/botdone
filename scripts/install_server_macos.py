#!/usr/bin/python3
import contextlib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
import urllib.request
import urllib.error

LABEL = 'dev.botdone.server'
ORIGIN = 'http://127.0.0.1:3088'
REPO = Path(__file__).resolve().parents[1]
ROOT = Path.home() / '.botdone'
PLIST = Path.home() / 'Library/LaunchAgents' / (LABEL + '.plist')
SERVICE = 'gui/{}/{}'.format(os.getuid(), LABEL)


def launch(*args, check=True):
    return subprocess.run(['/bin/launchctl', *args], check=check,
                          stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)


def state(log):
    try:
        with urllib.request.urlopen(ORIGIN + '/api/state', timeout=3) as response:
            return json.load(response)
    except urllib.error.HTTPError as error:
        if error.code != 401:
            raise
    for line in reversed(log.read_text(errors='replace').splitlines()):
        try:
            value = json.loads(line)
            token = value['url'].split('#token=', 1)[1]
            if value.get('type') != 'ready' or value.get('origin') != ORIGIN:
                continue
        except (ValueError, KeyError, IndexError):
            continue
        request = urllib.request.Request(ORIGIN + '/api/state',
                                        headers={'Cookie': 'botdone_session=' + token})
        with urllib.request.urlopen(request, timeout=3) as response:
            return json.load(response)
    raise RuntimeError('旧服务状态无法核实，已取消升级。')


def idle(log):
    snapshot = state(log)
    if any(r.get('busy') or r.get('running') or r.get('submitted') or r.get('permissions')
           for r in snapshot['runtimes'].values()):
        raise RuntimeError('Server 有活动任务或审批，安装已取消；请等待任务结束。')


def verify_resources(resources):
    manifest = json.loads((resources / 'manifest.json').read_text())
    for name in ('botdoned-linux-amd64', 'botdoned-linux-arm64'):
        if hashlib.sha256((resources / name).read_bytes()).hexdigest() != manifest['sha256'][name]:
            raise RuntimeError('执行节点资源校验失败：' + name)


def install():
    if sys.platform != 'darwin':
        raise RuntimeError('此脚本仅支持 macOS。')
    if os.getuid() == 0:
        raise RuntimeError('请以当前桌面用户运行，不要使用 sudo。')
    launch('print', 'gui/{}'.format(os.getuid()))
    binary = REPO / '.build/server/botdone-server'
    web = REPO / 'web/dist'
    resources = REPO / '.build/daemon'
    for path in (binary, web / 'index.html', resources / 'manifest.json', REPO / 'scripts/install_botdoned.sh'):
        if not path.is_file():
            raise RuntimeError('缺少构建产物：{}；请执行 make build daemon-assets。'.format(path))
    verify_resources(resources)
    ROOT.mkdir(mode=0o700, parents=True, exist_ok=True)
    ROOT.chmod(0o700)
    with (ROOT / 'install.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        install_locked(binary, web, resources)


def install_locked(binary, web, resources):
    logs = ROOT / 'logs'
    logs.mkdir(mode=0o700, exist_ok=True)
    stdout = logs / 'server.stdout.log'
    stderr = logs / 'server.stderr.log'
    running = launch('print', SERVICE, check=False).returncode == 0
    if running:
        idle(stdout)
    else:
        with contextlib.closing(socket.socket()) as listener:
            try:
                listener.bind(('127.0.0.1', 3088))
            except OSError:
                raise RuntimeError('3088 端口已占用，请先停止未托管的服务。')
        with (ROOT / 'server.sqlite.lock').open('a') as db_lock:
            try:
                fcntl.flock(db_lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise RuntimeError('业务数据库正由其他 Server 使用，请先退出旧服务。')
    environment = {'HOME': str(Path.home()), 'PATH': '/usr/bin:/bin:/usr/sbin:/sbin'}
    if os.environ.get('SSH_AUTH_SOCK'):
        environment['SSH_AUTH_SOCK'] = os.environ['SSH_AUTH_SOCK']
    document = {
        'Label': LABEL,
        'ProgramArguments': [str(ROOT / 'bin/botdone-server'), '--listen', '127.0.0.1:3088',
                             '--database', str(ROOT / 'server.sqlite'), '--web', str(ROOT / 'web'),
                             '--resources', str(ROOT / 'resources')],
        'WorkingDirectory': str(ROOT), 'EnvironmentVariables': environment,
        'RunAtLoad': True, 'KeepAlive': {'SuccessfulExit': False}, 'ThrottleInterval': 15,
        'ExitTimeOut': 15, 'Umask': 0o077,
        'StandardOutPath': str(stdout), 'StandardErrorPath': str(stderr),
    }
    with tempfile.TemporaryDirectory(prefix='.install-', dir=ROOT) as directory:
        stage = Path(directory)
        (stage / 'bin').mkdir()
        shutil.copy2(binary, stage / 'bin/botdone-server')
        (stage / 'bin/botdone-server').chmod(0o700)
        shutil.copytree(web, stage / 'web')
        (stage / 'resources').mkdir()
        for name in ('botdoned-linux-amd64', 'botdoned-linux-arm64', 'manifest.json'):
            shutil.copy2(resources / name, stage / 'resources' / name)
        shutil.copy2(REPO / 'scripts/install_botdoned.sh', stage / 'resources/install_botdoned.sh')
        (stage / 'service.plist').write_bytes(plistlib.dumps(document))
        old_plist = PLIST.read_bytes() if PLIST.exists() else None
        swapped = []
        stopped = False
        try:
            if running:
                launch('bootout', SERVICE)
                stopped = True
            with (ROOT / 'server.sqlite.lock').open('a') as db_lock:
                for attempt in range(60):
                    try:
                        fcntl.flock(db_lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        break
                    except BlockingIOError:
                        if attempt == 59:
                            raise RuntimeError('旧 Server 未能释放数据库，已取消安装。')
                        time.sleep(0.25)
                database = ROOT / 'server.sqlite'
                if database.exists():
                    with sqlite3.connect(str(database)) as source:
                        with sqlite3.connect(str(stage / 'server.sqlite.backup')) as target:
                            source.backup(target)
                            target.execute("PRAGMA journal_mode=DELETE")
                    os.replace(stage / 'server.sqlite.backup', ROOT / 'server.sqlite.pre-install')
                for name in ('bin', 'web', 'resources'):
                    target = ROOT / name
                    previous = stage / (name + '.old')
                    if target.exists():
                        target.rename(previous)
                    swapped.append(name)
                    (stage / name).rename(target)
                PLIST.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(stage / 'service.plist', PLIST)
                PLIST.chmod(0o600)
                for log in (stdout, stderr):
                    log.touch(mode=0o600, exist_ok=True)
                    log.chmod(0o600)
                stdout.write_text('')
            launch('enable', SERVICE)
            launch('bootstrap', 'gui/{}'.format(os.getuid()), str(PLIST))
            for attempt in range(60):
                try:
                    state(stdout)
                    print('安装完成：' + ORIGIN)
                    print('服务：' + LABEL)
                    print('访问链接：运行 /usr/bin/python3 ' + str(REPO / 'scripts/server_url_macos.py'))
                    print('日志：' + str(logs))
                    return
                except (OSError, RuntimeError, ValueError):
                    time.sleep(0.25)
            raise RuntimeError('服务启动后未通过健康检查，请查看 ' + str(stderr))
        except Exception:
            launch('bootout', SERVICE, check=False)
            for name in reversed(swapped):
                target = ROOT / name
                if target.exists():
                    shutil.rmtree(target)
                previous = stage / (name + '.old')
                if previous.exists():
                    previous.rename(target)
            if old_plist is not None:
                PLIST.write_bytes(old_plist)
            else:
                PLIST.unlink(missing_ok=True)
            if stopped and old_plist is not None:
                launch('bootstrap', 'gui/{}'.format(os.getuid()), str(PLIST), check=False)
            raise


if __name__ == '__main__':
    os.umask(0o077)
    try:
        install()
    except (OSError, RuntimeError, ValueError, sqlite3.Error, subprocess.CalledProcessError) as error:
        print('安装失败：' + str(error), file=sys.stderr)
        sys.exit(1)
