import hashlib
import json
from pathlib import Path
root = Path('.build/daemon')
files = {path.name: hashlib.sha256(path.read_bytes()).hexdigest() for path in sorted(root.glob('botdoned-linux-*'))}
(root / 'manifest.json').write_text(json.dumps({'version': '0.6.0', 'sha256': files}, sort_keys=True))
