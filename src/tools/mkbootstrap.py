#!/usr/bin/env python3
"""mkbootstrap: turn chapters 5-7 of the LFS book into step scripts for bootstrap.sh.

usage: python3 mkbootstrap.py <lfs-book-checkout> bootstrap/steps
"""
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import lfs2pmo as L

BUILD = {"pre", "configure", "make", "install"}


def main():
    book, out = Path(sys.argv[1]), Path(sys.argv[2])
    out.mkdir(parents=True, exist_ok=True)
    for f in out.glob("*.sh"):
        f.unlink()
    _, expand = L.load_entities(book)
    n = 0
    for ch in ("chapter05", "chapter06", "chapter07"):
        toc = re.sub(r"<!--.*?-->", "", (book / ch / f"{ch}.xml").read_text(), flags=re.S)
        for xml in re.findall(r'href="([\w\-+]+\.xml)"', toc):
            pkg = L.parse_page(book / ch / xml, expand, "openrc")
            if not pkg or not any(r in BUILD for r, _ in pkg["steps"]):
                continue
            tarball = pkg["url"].rsplit("/", 1)[-1]
            if not tarball:
                sys.exit(f"{ch}/{xml}: no source url")
            body = "\n".join(c.strip("\n") for r, c in pkg["steps"] if r in BUILD)
            # a step can be started again after a failure: existing links are fine
            body = re.sub(r"\bln -sv ", "ln -sfv ", body)
            n += 1
            name = f"{ch[-1]}-{n:02d}-{xml[:-4]}.sh"
            (out / name).write_text(f"# {ch}: {pkg['product']} {pkg['version']}\n# source: {tarball}\n{body}\n")
            print(name, tarball)


main()
