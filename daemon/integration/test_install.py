import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

INSTALLER = Path(__file__).resolve().parents[2] / 'scripts/install_botdoned.sh'
BINARY = '''#!/usr/bin/env python3
import json, pathlib, sys
root = pathlib.Path.home()/'.botdone'
command = sys.argv[1]
if command == 'version': print('0.6.0')
elif command in ('inspect', 'status'):
    if not (root/'run/active').exists(): sys.exit(1)
    print(json.dumps(dict(url='wss://127.0.0.1:9443/ws',token='test-token',certificate='test-cert',version='0.6.0',protocol=1)))
elif command == 'prepare-upgrade':
    if (root/'run/busy').exists(): print('busy', file=sys.stderr);sys.exit(1)
    (root/'run/draining').touch()
elif command == 'resume': (root/'run/draining').unlink(missing_ok=True)
elif command == 'backup': (root/'state.sqlite.pre-upgrade').touch()
else: sys.exit(1)
'''

class InstallTests(unittest.TestCase):
    def setUp(self):
        self.temp = Path(tempfile.mkdtemp(prefix='botdone install '))
        self.home = self.temp/'home'; self.home.mkdir()
        self.bin = self.temp/'bin'; self.bin.mkdir()
        self.env = dict(os.environ, HOME=str(self.home), XDG_CONFIG_HOME=str(self.home/'.config'), PATH=str(self.bin)+os.pathsep+os.environ['PATH'])
        self.stub('uname', "print('Linux')")
        self.stub('flock', 'import fcntl; fcntl.flock(9,fcntl.LOCK_EX|fcntl.LOCK_NB)')
        self.stub('sha256sum', "import hashlib; print(hashlib.sha256(pathlib.Path(sys.argv[1]).read_bytes()).hexdigest()+'  '+sys.argv[1])")
        self.stub('loginctl', "print('yes')")
        self.stub('systemctl', '''
root=pathlib.Path.home()/'.botdone'
args=sys.argv[1:]
with (pathlib.Path.home()/'systemctl.log').open('a') as log:log.write(' '.join(args)+'\\n')
if 'is-active' in args:
    sys.exit(0 if 'botdoned.service' in args and (root/'run/active').exists() else 1)
if 'stop' in args:(root/'run/active').unlink(missing_ok=True)
if 'start' in args:
    (root/'run/active').touch()
    (root/'run/draining').unlink(missing_ok=True)
''')
    def stub(self,name,body):
        path=self.bin/name
        path.write_text('#!'+sys.executable+'\nimport pathlib,sys,os\n'+body+'\n');path.chmod(0o700)
    def tearDown(self): shutil.rmtree(self.temp)
    def install(self,payload=BINARY,expected=None):
        digest=expected or hashlib.sha256(payload.encode()).hexdigest()
        return subprocess.run(['sh',str(INSTALLER),digest,'0.6.0'],input=payload.encode(),env=self.env,capture_output=True,timeout=10)
    def test_first_install_idempotence_and_single_version(self):
        result=self.install();self.assertEqual(result.returncode,0,result.stderr)
        self.assertEqual(json.loads(result.stdout)['version'],'0.6.0')
        path=self.home/'.botdone/botdoned';stamp=path.stat().st_mtime_ns
        again=self.install();self.assertEqual(again.returncode,0,again.stderr)
        self.assertEqual(path.stat().st_mtime_ns,stamp)
        self.assertFalse((self.home/'.botdone/releases').exists());self.assertFalse((self.home/'.botdone/current').exists())
        self.assertEqual(path.stat().st_mode&0o777,0o700)
        unit=(self.home/'.config/systemd/user/botdoned.service').read_text()
        self.assertIn('ExecStart="%h/.botdone/botdoned" serve',unit)
    def test_missing_user_service_session_fails_before_install(self):
        self.stub('systemctl', "sys.exit(1)")
        result=self.install()
        self.assertNotEqual(result.returncode,0)
        self.assertIn(b'systemd user session',result.stderr)
        self.assertFalse((self.home/'.botdone/botdoned').exists())

    def test_hash_failure_keeps_installed_program(self):
        self.assertEqual(self.install().returncode,0)
        result=self.install(BINARY+'\n# different\n',expected='0'*64)
        self.assertNotEqual(result.returncode,0);self.assertIn(b'SHA-256',result.stderr)
        self.assertEqual((self.home/'.botdone/botdoned').read_text(),BINARY)
        self.assertEqual(list((self.home/'.botdone').glob('botdoned.incoming.*')),[])
    def test_busy_upgrade_is_deferred_then_atomically_replaced(self):
        self.assertEqual(self.install().returncode,0)
        (self.home/'.botdone/run/busy').touch()
        payload=BINARY+'\n# newer\n'
        result=self.install(payload);self.assertEqual(result.returncode,0,result.stderr)
        self.assertIn(b'deferred',result.stderr);json.loads(result.stdout)
        self.assertEqual((self.home/'.botdone/botdoned').read_text(),BINARY)
        self.assertNotIn(' stop ',(self.home/'systemctl.log').read_text())
        (self.home/'.botdone/run/busy').unlink()
        result=self.install(payload);self.assertEqual(result.returncode,0,result.stderr)
        self.assertEqual((self.home/'.botdone/botdoned').read_text(),payload)
        self.assertFalse((self.home/'.botdone/run/draining').exists())
