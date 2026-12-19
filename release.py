#!/usr/bin/env python3
"""packs src/pmo and pmo-install into files/ and writes the checksums into their recipes.
run it after changing anything in src/ or pmo-install:   python3 release.py
the version is taken from PMO_VERSION in src/pmo and VERSION in pmo-install, and RELEASE below
for src/release (os-release and the logo): raise it first."""
RELEASE = '4'
import gzip, hashlib, io, pathlib, re, tarfile
root = pathlib.Path(__file__).resolve().parent
def pack(name, version, files, recipe):
    top, buf = f'{name}-{version}', io.BytesIO()
    with tarfile.open(fileobj=buf, mode='w', format=tarfile.USTAR_FORMAT) as t:
        for src, mode in files:
            data = (root / src).read_bytes()
            i = tarfile.TarInfo(f'{top}/{pathlib.Path(src).name}'); i.size, i.mode = len(data), mode
            t.addfile(i, io.BytesIO(data))
    out = gzip.compress(buf.getvalue(), mtime=0)
    for old in (root / 'files').glob(f'{name}-[0-9]*.tar.gz'): old.unlink()
    (root / 'files' / f'{top}.tar.gz').write_bytes(out)
    p = root / recipe; s = p.read_text()
    s = re.sub(r'^version=.*', f'version={version}', s, flags=re.M)
    s = re.sub(r'^url=.*', f'url=file:///var/db/pmo/recipes/files/{top}.tar.gz', s, flags=re.M)
    s = re.sub(r'^sha256=.*', f'sha256={hashlib.sha256(out).hexdigest()}', s, flags=re.M)
    p.write_text(s); print(top)
def ver(f, key): return re.search(rf'^{key}=([0-9.]+)', (root / f).read_text(), re.M)[1]
pack('pmo', ver('src/pmo', 'PMO_VERSION'), [('src/pmo', 0o755), ('src/PMO.md', 0o644)], 'sys-apps/pmo.pmo')
pack('pmo-install', ver('pmo-install', 'VERSION'), [('pmo-install', 0o755), ('src/pmo-boot', 0o755), ('src/pmo-initramfs', 0o755)], 'sys-apps/pmo-install.pmo')
pack('pmo-release', RELEASE, [('src/release/os-release', 0o644), ('src/release/logo.txt', 0o644)], 'sys-apps/pmo-release.pmo')
