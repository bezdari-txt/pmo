#!/usr/bin/env python3
"""copies only the firmware that the built modules ask for, compressed.
   firmware.py <unpacked linux-firmware> <modules dir> <destination>"""
import fnmatch, os, re, subprocess, sys
from concurrent.futures import ThreadPoolExecutor
src, mods, dst = sys.argv[1:4]
clean = lambda x: x.strip().replace('\\ ', ' ').strip('"')
links, files = {}, set()
for line in open(f'{src}/WHENCE', encoding='utf-8', errors='replace'):
    m = re.match(r'(File|RawFile|Link):\s*(.*)', line)
    if not m: continue
    if m[1] == 'Link':
        a, b = map(clean, m[2].split(' -> '))
        links[a] = os.path.normpath(os.path.join(os.path.dirname(a), b))
    else: files.add(clean(m[2]))
names = files | set(links)
want = set()
for root, _, fs in os.walk(mods):
    ko = [os.path.join(root, f) for f in fs if '.ko' in f]
    for i in range(0, len(ko), 200):
        want |= set(subprocess.run(['modinfo', '-F', 'firmware', *ko[i:i+200]], capture_output=True, text=True).stdout.split('\n'))
want.discard('')
if not want: want = {'*'}      # no kernel yet (the owner builds his own later): take everything
# wanted by drivers that don't announce everything
want |= {'iwlwifi-*.pnvm', 'rtl_bt/*', 'intel/ibt-*', 'qca/*', 'ath10k/*', 'ath11k/*', 'mediatek/*', 'brcm/brcmfmac*'}
pick, missing = set(), 0
for w in want:
    if re.search(r'[*?\[]', w): hit = {(n, n) for n in fnmatch.filter(names, w)}
    elif w in names: hit = {(w, w)}
    else: hit = set()
    if hit: pick |= hit
    else: missing += 1
pick = {t for t in pick if not t[0].startswith(('nvidia/', 'mellanox/', 'netronome/'))}
def one(t):
    d, s = t
    for _ in range(5): s = links.get(s, s)
    if not os.path.isfile(f'{src}/{s}'): return 0
    out = f'{dst}/{d}.zst'; os.makedirs(os.path.dirname(out), exist_ok=True)
    subprocess.run(['zstd', '-q', '-f', '-12', f'{src}/{s}', '-o', out], check=True)
    return os.path.getsize(out)
with ThreadPoolExecutor(os.cpu_count()) as ex: sizes = list(ex.map(one, sorted(pick)))
print(f'{sum(1 for x in sizes if x)} files, {sum(sizes) // 1048576} MB, {missing} names are not in linux-firmware')
if not sum(sizes): sys.exit('no firmware at all, something is wrong')
