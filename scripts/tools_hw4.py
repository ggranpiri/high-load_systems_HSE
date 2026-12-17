#!/usr/bin/env python3
"""Download pinned local check tools from official releases and verify SHA256."""
import hashlib,json,platform,tarfile,urllib.request,zipfile
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
BUILD=ROOT/'build/hw4'
DEST=BUILD/'bin'
DEST.mkdir(parents=True,exist_ok=True)
VERSIONS=json.loads((ROOT/'infra/versions.json').read_text())
system={'Darwin':'darwin','Linux':'linux'}[platform.system()]
arch={'arm64':'arm64','aarch64':'arm64','x86_64':'amd64'}[platform.machine()]
for name,version_key in [('tofu','opentofu'),('kubeconform','kubeconform'),('promtool','promtool')]:
 version=VERSIONS[version_key]
 if (DEST/name).exists():continue
 if name=='tofu':
  base=f'https://github.com/opentofu/opentofu/releases/download/v{version}/';filename=f'tofu_{version}_{system}_{arch}.zip';sums=f'tofu_{version}_SHA256SUMS'
 elif name=='kubeconform':
  base=f'https://github.com/yannh/kubeconform/releases/download/v{version}/';filename=f'kubeconform-{system}-{arch}.tar.gz';sums='CHECKSUMS'
 else:
  base=f'https://github.com/prometheus/prometheus/releases/download/v{version}/';filename=f'prometheus-{version}.{system}-{arch}.tar.gz';sums='sha256sums.txt'
 archive=BUILD/filename
 if not archive.exists():urllib.request.urlretrieve(base+filename,archive)
 checks=urllib.request.urlopen(base+sums).read().decode()
 expected=next(line.split()[0] for line in checks.splitlines() if line.split()[-1].lstrip('*')==filename)
 assert hashlib.sha256(archive.read_bytes()).hexdigest()==expected,filename
 if filename.endswith('.zip'):
  with zipfile.ZipFile(archive) as z:blob=z.read(name)
 else:
  with tarfile.open(archive) as z:
   member=next(m for m in z.getmembers() if m.isfile() and m.name.split('/')[-1]==name)
   blob=z.extractfile(member).read()
 (DEST/name).write_bytes(blob);(DEST/name).chmod(0o755)
 print(name,version,'SHA256 OK')
