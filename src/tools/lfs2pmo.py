#!/usr/bin/env python3
"""lfs2pmo — generate pmo recipes from the LFS book XML sources (chapter 8).

usage:
    git clone https://github.com/lfs-book/lfs.git
    python3 lfs2pmo.py lfs/ recipes/ [--init openrc|sysv|systemd]

what it does:
  * pre -> prepare(), configure/make -> build(), test -> check(), install -> package()
  * rewrites install commands to target $PKGDIR (DESTDIR and absolute paths)
  * moves system actions (ldconfig, useradd, pwconv...) into post_install()
  * comments out unmarked commands (optional/alternative ones in the book)
  * marks anything it is unsure about with '# pmo-check' for manual review
"""
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

SKIP_PAGES = {"introduction", "pkgmgt", "aboutdebug", "stripping", "cleanup"}
# toolchain and other packages that break the system if an update goes wrong
DANGER = {"glibc", "gcc", "binutils", "bash", "coreutils", "shadow", "libxcrypt",
          "ncurses", "readline", "zlib", "systemd", "udev", "sysvinit", "util-linux", "openrc"}

# commands that change the system by doing things, not by installing files -> post_install
POST_CMDS = {"ldconfig", "pwconv", "grpconv", "useradd", "groupadd", "usermod",
             "groupmod", "passwd", "chpasswd", "localedef", "mandb", "systemctl",
             "systemd-machine-id-setup", "udev-hwdb", "udevadm", "install-info",
             "systemd-sysusers", "dbus-uuidgen", "makewhatis", "grub-install",
             "update-ca-certificates", "make-ca", "pwck", "grpck", "chsh"}

# commands we consider safe once their paths are rewritten
SAFE_CMDS = {"make", "ninja", "meson", "cp", "ln", "mv", "rm", "install", "mkdir",
             "chmod", "chown", "sed", "cat", "tar", "for", "do", "done", "cd",
             "touch", "echo", "pip3", "rmdir", "find", "if", "then", "fi", "else",
             "case", "esac", "while", "}", "{", "unset", "export", "test", "[",
             "printf", "true", "local", "ln", "gzip", "xz", "gunzip", "makeinfo",
             "patch"}

# portage-style categories; anything not listed goes to "misc"
CATEGORIES = {
    "sys-libs":   "glibc zlib readline ncurses libcap libxcrypt gdbm",
    "sys-devel":  "gcc binutils m4 bison flex make patch autoconf automake libtool gettext bc",
    "dev-libs":   "gmp mpfr mpc expat libffi openssl pcre libpipeline mpdecimal libelf",
    "dev-util":   "pkgconf dejagnu gperf intltool ninja meson",
    "dev-lang":   "tcl expect perl python",
    "dev-perl":   "xml-parser",
    "dev-python": "flit-core packaging wheel setuptools markupsafe jinja2",
    "dev-db":     "sqlite",
    "app-arch":   "bzip2 xz lz4 zstd gzip tar",
    "app-shells": "bash",
    "app-editors": "vim",
    "app-admin":  "sysklogd",
    "app-text":   "groff man-db texinfo",
    "sys-apps":   "man-pages iana-etc file attr acl shadow gawk sed grep coreutils diffutils "
                  "findutils iproute2 kbd less kmod util-linux sysvinit openrc systemd dbus",
    "sys-process": "psmisc procps",
    "sys-fs":     "e2fsprogs udev",
    "sys-boot":   "grub",
    "net-misc":   "inetutils",
}
CATEGORY_OF = {pkg: cat for cat, pkgs in CATEGORIES.items() for pkg in pkgs.split()}

ENTITY_RE = re.compile(r'<!ENTITY\s+([\w.\-]+)\s+"([^"]*)"\s*>', re.S)
KEEP_ENTITIES = {"lt", "gt", "amp", "quot", "apos"}


def load_entities(book: Path) -> dict:
    ents = {}
    for name in ("general.ent", "packages.ent", "patches.ent"):
        f = book / name
        if not f.exists():
            continue
        text = re.sub(r"<!--.*?-->", "", f.read_text(encoding="utf-8"), flags=re.S)
        for k, v in ENTITY_RE.findall(text):
            ents.setdefault(k, " ".join(v.split()) if "\n" in v else v)

    def expand(s, depth=0):
        if depth > 20:
            return s
        return re.sub(r"&([\w.\-]+);",
                      lambda m: m.group(0) if m.group(1) in KEEP_ENTITIES
                      else expand(ents.get(m.group(1), m.group(0)), depth + 1), s)

    return {k: expand(v) for k, v in ents.items()}, expand


def load_downloads(ents: dict) -> dict:
    """file name -> (url, md5) for every tarball and patch in the book."""
    dl = {}
    for k, v in ents.items():
        if k.endswith("-url") and (k[:-4] + "-md5") in ents:
            dl[v.rsplit("/", 1)[-1]] = (v, ents[k[:-4] + "-md5"])
    root = ents.get("patches-root", "")
    for k, v in ents.items():
        if k.endswith("-patch") and (k + "-md5") in ents:
            dl[v] = (root + v, ents[k + "-md5"])
    return dl


def parse_page(path: Path, expand, init: str):
    raw = path.read_text(encoding="utf-8")
    # entities declared on the page itself (tcl has versions of its bundled packages there)
    doctype = re.search(r"<!DOCTYPE.*?\]>", raw, flags=re.S)
    local = dict(ENTITY_RE.findall(doctype.group(0))) if doctype else {}
    raw = re.sub(r"<!DOCTYPE.*?\]>", "", raw, flags=re.S)
    raw = re.sub(r"<!--.*?-->", "", raw, flags=re.S)
    for k, v in local.items():
        raw = raw.replace(f"&{k};", v)
    raw = expand(raw)
    # an unknown entity inside a command would silently become an empty string
    for cmd in re.findall(r"<userinput.*?</userinput>", raw, flags=re.S):
        lost = re.findall(r"&(?!(?:lt|gt|amp|quot|apos);)[\w.\-]+;", cmd)
        if lost:
            sys.exit(f"{path}: unknown entity in a command: {lost}")
    # drop unknown entities (like &buildtime;)
    raw = re.sub(r"&(?!(?:lt|gt|amp|quot|apos);)[\w.\-]+;", "", raw)
    root = ET.fromstring(raw)

    other = {"openrc", "sysv", "systemd"} - {init}
    if root.get("revision") in other:
        return None
    info = root.find("sect1info")
    if info is None or info.findtext("productname") is None:
        return None
    pkg = {
        "product": info.findtext("productname").strip(),
        "version": (info.findtext("productnumber") or "").strip(),
        "url": (info.findtext("address") or "").strip(),
        "steps": [],
    }

    def walk(el):
        if el.get("revision") in other:
            return
        if el.tag == "userinput":
            pkg["steps"].append((el.get("remap"), "".join(el.itertext())))
            return
        for ch in el:
            walk(ch)

    walk(root)
    return pkg


# ---------- rewriting commands to target $PKGDIR ----------

def split_unquoted(line):
    """split a line into chunks: (text, is_quoted)"""
    out, buf, q = [], "", None
    for ch in line:
        if q:
            buf += ch
            if ch == q:
                out.append((buf, True)); buf = ""; q = None
        elif ch in "'\"":
            if buf:
                out.append((buf, False))
            buf, q = ch, ch
        else:
            buf += ch
    if buf:
        out.append((buf, bool(q)))
    return out


PATH_RE = re.compile(r'(?<![\w$=:@./\-~])(/(?:etc|usr|var|opt|lib|lib64|bin|sbin|boot|srv|run)\b)')


def prefix_paths(line, skip_first_arg=False):
    # "cp ... dest/* /" — bare root as the destination
    line = re.sub(r'(\s)/(\s*$|\s)', r'\1"$PKGDIR"/\2', line)
    parts = []
    for chunk, quoted in split_unquoted(line):
        if quoted:
            # a double-quoted chunk that is exactly a path is a target too
            if chunk.startswith('"') and re.fullmatch(r'"/[^"\s]*"', chunk):
                chunk = '"$PKGDIR' + chunk[1:]
            parts.append(chunk)
        else:
            parts.append(PATH_RE.sub(r'"$PKGDIR"\1', chunk))
    new = "".join(parts)
    if skip_first_arg:
        # ln: the symlink target is the link's content, leave it alone
        m = re.match(r'(\s*ln(?:\s+-\S+)*\s+)"\$PKGDIR"(\S+)', new)
        if m:
            new = m.group(1) + m.group(2) + new[m.end():]
    return new


def first_word(line):
    s = line.strip()
    s = re.sub(r"^(?:[A-Z_]+=\S+\s+)+", "", s)  # VAR=x cmd
    w = s.split()[0] if s.split() else ""
    return w.rsplit("/", 1)[-1]


def rewrite_install(cmd):
    """returns (package_lines, post_lines, has_doubts)"""
    pkg, post, doubt = [], [], False
    heredoc = None
    cont = False
    for line in cmd.split("\n"):
        if heredoc:
            pkg.append(line)
            if line.strip() == heredoc:
                heredoc = None
            continue
        m = re.search(r'<<\s*-?\s*["\']?(\w+)["\']?', line)
        if m:
            heredoc = m.group(1)

        s = line.strip()
        if cont:  # continuation of the previous line after "\\"
            pkg.append(prefix_paths(line))
            cont = s.endswith("\\")
            continue
        w = first_word(s)
        if not s or s.startswith("#"):
            pkg.append(line); continue
        if w in POST_CMDS:
            post.append(line); continue

        new = line
        if w == "make" and "install" in s:
            if "PREFIX=/usr" in s:  # bzip2 and others without DESTDIR support
                new = line.replace("PREFIX=/usr", 'PREFIX="$PKGDIR"/usr')
            elif "DESTDIR" not in s:
                new = re.sub(r"\bmake\b", 'make DESTDIR="$PKGDIR"', line, count=1)
        elif w in ("ninja", "meson") and "install" in s:
            new = re.sub(r"\b(ninja|meson)\b", r'DESTDIR="$PKGDIR" \1', line, count=1)
        elif w == "pip3" and " install" in s:
            new = line.replace("pip3 install", 'pip3 install --ignore-installed --no-deps --root="$PKGDIR"', 1)
        else:
            is_ln = w == "ln" and not re.search(r"\s-\w*r", s)
            new = prefix_paths(line, skip_first_arg=is_ln)
            if not cont and (w not in SAFE_CMDS or has_subst(s)):
                doubt = True
                pkg.append(re.match(r"\s*", line).group(0) + "# pmo-check: review the next line")
        pkg.append(new)
        cont = s.endswith("\\")
    return pkg, post, doubt


def indent(lines):
    """indent for readability, but leave heredoc bodies and terminators alone."""
    out, heredoc = [], None
    for l in lines:
        if heredoc:
            out.append(l)
            if l.strip() == heredoc:
                heredoc = None
            continue
        out.append("  " + l if l.strip() else "")
        m = re.search(r'<<\s*["\']?(\w+)["\']?', l)
        if m and "<<-" not in l:
            heredoc = m.group(1)
    return "\n".join(out)


# manual fixes for spots where the book relies on the already installed system
# (old == new means the line was reviewed by hand, just drop the mark)
FIXES = {
    # packages must work on any x86_64 processor, not only on the one that built them
    "gmp": [("--enable-cxx     \\", "--enable-cxx     \\\n              --enable-fat     \\")],
    "libffi": [("--with-gcc-arch=native", "--with-gcc-arch=x86-64")],
    "vim": [("ln -sv vim.1 $(dirname $L)/vi.1",) * 2],
    "udev": [("install -vm644 $(find ../rules.d/*.rules \\",) * 2],
    "gcc": [
        ("chown -v -R root:root $(gcc -print-file-name=include){,-fixed}",
         'chown -v -R root:root "$PKGDIR"/usr/lib/gcc/*/*/include{,-fixed}'),
        ('ln -sfvr $(gcc -print-prog-name=liblto_plugin.so) "$PKGDIR"/usr/lib/bfd-plugins/',
         'mkdir -pv "$PKGDIR"/usr/lib/bfd-plugins\n'
         '  ln -sfvr "$PKGDIR"/usr/libexec/gcc/*/*/liblto_plugin.so "$PKGDIR"/usr/lib/bfd-plugins/'),
    ],
}


# changes in the book's commands, before any rewriting: package -> [(old, new)]
REPLACE = {
    # a placeholder in the book
    "groff": [("PAGE=<paper_size>", "PAGE=A4")],
    # the temporary python of chapter 7 may have no zlib module: the html docs are optional
    "sqlite": [("python3 -m zipfile -e ../sqlite-doc-", "mkdir -p sqlite-html\npython3 -m zipfile -e ../sqlite-doc-"),
               (".zip .", ".zip sqlite-html || echo 'no html docs'")],
}


# commands the book requires but forgets to mark with a remap: (package, text) -> step
PROMOTE = {
    ("readline", "support/shobj-conf"): "pre",
    ("readline", "input.c"): "pre",
    ("bzip2", "/usr/lib/libbz2.so.1"): "install",
}


def has_subst(line):
    """$( outside single quotes (inside '...' it is a make variable, not shell)"""
    return any("$(" in c for c, q in split_unquoted(line) if not c.startswith("'"))


def recipe_name(xmlname):
    return xmlname.replace(".xml", "")


def build_recipe(name, pkg, deps, downloads):
    pre, build, check, install, post, optional, adjust = [], [], [], [], [], [], []
    doubt = False
    for remap, cmd in pkg["steps"]:
        for old, new in REPLACE.get(name, []):
            cmd = cmd.replace(old, new)
        if name == "sqlite":
            cmd = re.sub(r"cp -v -R (sqlite-doc-\d+) -T (\S+)",
                         r"if [ -d sqlite-html/\1 ]; then cp -R sqlite-html/\1 -T \2; fi", cmd)
        if remap is None:
            remap = next((r for (n, t), r in PROMOTE.items() if n == name and t in cmd), None)
        if remap == "pre":
            pre += cmd.split("\n")
        elif remap in ("configure", "make"):
            build += cmd.split("\n")
        elif remap == "test":
            check += cmd.split("\n")
        elif remap == "install":
            p, q, d = rewrite_install(cmd)
            install += p; post += q; doubt |= d
        elif remap == "adjust":
            adjust += cmd.split("\n")
        elif remap == "clean":
            continue
        else:
            optional += cmd.split("\n")

    fname = pkg["url"].rsplit("/", 1)[-1]
    md5 = downloads.get(fname, ("", ""))[1]
    # extra files (patches, tzdata...) referenced by the commands
    alltext = "\n".join(c for _, c in pkg["steps"])
    extra = sorted({f for f in downloads if f != fname and f in alltext})

    out = [f"# {pkg['product']} — generated by lfs2pmo from the LFS book, chapter 8"]
    if doubt:
        out.append("# WARNING: has '# pmo-check' lines — review them before building")
    out += [
        f"name={name}",
        f"category={CATEGORY_OF.get(name, 'misc')}",
        f"version={pkg['version']}",
        f"url={pkg['url']}",
        f"md5={md5}",
        "sha256=",
        f"deps=({' '.join(deps)})",
    ]
    if extra:
        out.append("extra=(")
        for f in extra:
            u, m = downloads[f]
            out.append(f'  "{u} {m}"')
        out.append(")")
    if name in DANGER:
        out.append("danger=1   # toolchain/core: a bad update can break the system")
    out.append("")
    if pre:
        out += ["prepare() {", indent(pre), "}", ""]
    out += ["build() {", indent(build or [":"]), "}", ""]
    if check:
        out += ["check() {", indent(check), "}", ""]
    out += ["package() {", indent(install or [":  # pmo-check: the book has no install step"]), "}", ""]
    if post:
        out += ["post_install() {", indent(post), "}", ""]
    if adjust:
        out += ["# toolchain sanity checks from the book (run by hand after installing):"]
        out += ["#   " + l for l in adjust if l.strip()]
        out.append("")
    if optional:
        out += ["# optional/alternative commands from the book (not run):"]
        out += ["#   " + l for l in optional if l.strip()]
        out.append("")
    text = "\n".join(out)
    for old, new in FIXES.get(name, []):
        text = re.sub(r"( *)# pmo-check: review the next line\n\1" + re.escape(old),
                      lambda m: m.group(1) + new, text)
    if "pmo-check" not in text.split("\n", 2)[2]:
        text = text.replace("# WARNING: has '# pmo-check' lines — review them before building\n", "")
        doubt = False
    return text, doubt


def main():
    args = sys.argv[1:]
    init = "sysv"
    if "--init" in args:
        i = args.index("--init"); init = args[i + 1]; del args[i:i + 2]
        if init not in ("openrc", "sysv", "systemd"):
            sys.exit(f"unknown init: {init}")
    if len(args) != 2:
        sys.exit(__doc__)
    book, outdir = Path(args[0]), Path(args[1])
    outdir.mkdir(parents=True, exist_ok=True)

    ents, expand = load_entities(book)
    downloads = load_downloads(ents)

    ch8 = book / "chapter08"
    order = re.findall(r'href="([\w\-+]+\.xml)"', re.sub(r"<!--.*?-->", "", (ch8 / "chapter08.xml").read_text(), flags=re.S))
    skip_init = "systemd.xml" if init != "systemd" else "udev.xml"

    pkgs = {}
    for xml in order:
        n = recipe_name(xml)
        if n in SKIP_PAGES or xml == skip_init or (init == "systemd" and xml in ("sysklogd.xml", "sysvinit.xml")):
            continue
        p = parse_page(ch8 / xml, expand, init)
        if p:
            pkgs[n] = p

    # deps from appendix C, only on packages earlier in the book (no cycles)
    names = list(pkgs)
    by_product = {}
    for n, p in pkgs.items():
        by_product[p["product"].lower()] = n
        by_product[n.lower()] = n
    by_product.update({"procps-ng": "procps", "pcre2": "pcre", "xml::parser": "xml-parser",
                       "python": "python", "flit-core": "flit-core", "udev": "udev"})
    deptext = (book / "appendices" / "dependencies.xml").read_text(encoding="utf-8")
    deps = {}
    for n in names:
        m = re.search(r'<segmentedlist id="%s-depends">.*?<seg>(.*?)</seg>' % re.escape(n), deptext, re.S)
        lst = []
        if m:
            for d in re.split(r",\s*|\s+and\s+", " ".join(m.group(1).split())):
                d = d.strip().rstrip(",").lower()
                d = re.sub(r"^and\s+", "", d)
                t = by_product.get(d)
                if t and t != n and names.index(t) < names.index(n):
                    lst.append(t)
        deps[n] = sorted(set(lst), key=names.index)

    flagged = []
    for n, p in pkgs.items():
        text, doubt = build_recipe(n, p, deps[n], downloads)
        catdir = outdir / CATEGORY_OF.get(n, "misc")
        catdir.mkdir(parents=True, exist_ok=True)
        (catdir / f"{n}.pmo").write_text(text + "\n", encoding="utf-8")
        if doubt:
            flagged.append(n)
    (outdir / "ORDER").write_text("\n".join(names) + "\n")

    misc = [n for n in pkgs if n not in CATEGORY_OF]
    print(f"done: {len(pkgs)} recipes in {outdir} (init: {init})")
    if misc:
        print(f"no category (put into misc/, add them to CATEGORIES): {' '.join(misc)}")
    print(f"with pmo-check marks ({len(flagged)}): {' '.join(flagged)}")


if __name__ == "__main__":
    main()
