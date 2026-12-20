#!/usr/bin/env bash
# pmo test suite: synthetic packages in a throwaway fake root. never touches the real system.
# usage: tests/run.sh            (exit code 0 = everything passed)

set -u
PMO="$(cd "$(dirname "$0")/.." && pwd)/pmo"
T=$(mktemp -d /tmp/pmo-tests.XXXXXX)
export PMO_ROOT=$T/root PMO_RECIPES=$T/recipes PMO_CACHE=$T/cache PMO_LOGS=$T/logs PMO_WORK=$T/work
export PMO_DB=$T/root/var/lib/pmo/installed
unset PMO_TEST
pass=0 fail=0

ok()   { echo "  ✓ $1"; pass=$((pass + 1)); }
bad()  { echo "  ✗ $1"; fail=$((fail + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

# make a source tarball: pkg <name> <version> <makefile body>
pkg() {
  mkdir -p "$T/src/$1-$2"
  printf '%b' "$3" > "$T/src/$1-$2/Makefile"
  tar -czf "$T/$1-$2.tar.gz" -C "$T/src" "$1-$2"
}
# make a recipe in a category: recipe <category> <name> <version> <deps>
recipe() {
  mkdir -p "$PMO_RECIPES/$1"
  cat > "$PMO_RECIPES/$1/$2.pmo" <<EOF
name=$2
category=$1
version=$3
url=file://$T/$2-$3.tar.gz
sha256=$(sha256sum "$T/$2-$3.tar.gz" | cut -d' ' -f1)
deps=($4)
build() { make; }
package() { make DESTDIR="\$PKGDIR" install; }
EOF
}

pkg libhi 1.0 'all:\n\techo 1.0 > v\ninstall:\n\tinstall -Dm644 v $(DESTDIR)/usr/share/libhi/v\n\tinstall -Dm644 v $(DESTDIR)/usr/share/libhi/old-only\n'
pkg libhi 1.1 'all:\n\techo 1.1 > v\ninstall:\n\tinstall -Dm644 v $(DESTDIR)/usr/share/libhi/v\n'
pkg hello 1.0 'all:\n\tprintf "#!/bin/sh\\necho put me on\\n" > hello\ninstall:\n\tinstall -Dm755 hello $(DESTDIR)/usr/bin/hello\n'
pkg broken 1.0 'all:\n\tfalse\ninstall:\n'
pkg needsbroken 1.0 'all:\ninstall:\n\tinstall -Dm644 Makefile $(DESTDIR)/usr/share/nb/Makefile\n'
pkg thief 1.0 'all:\ninstall:\n\tinstall -Dm755 Makefile $(DESTDIR)/usr/bin/hello\n'
recipe dev-libs libhi 1.0 ""
recipe app-misc hello 1.0 "libhi"
recipe app-misc broken 1.0 ""
recipe app-misc needsbroken 1.0 "broken"
recipe app-misc thief 1.0 ""
mkdir -p "$PMO_ROOT/usr/lib" && ln -s usr/lib "$PMO_ROOT/lib"

echo "install / deps"
"$PMO" -y install app-misc/hello > "$T/out" 2>&1
check "installs hello with dependency libhi" '[[ -x $PMO_ROOT/usr/bin/hello && -f $PMO_ROOT/usr/share/libhi/v ]]'
check "summary says all good" 'grep -q "all good, 2/2" "$T/out"'
check "hello runs" '[[ $("$PMO_ROOT/usr/bin/hello") == "put me on" ]]'
check "owner works" '[[ $("$PMO" owner /usr/bin/hello) == hello ]]'
check "/lib symlink survives" '[[ -L $PMO_ROOT/lib ]]'
check "search shows category" '"$PMO" search hello | grep -q "app-misc/hello"'

echo "update"
recipe dev-libs libhi 1.1 ""
"$PMO" -y update > "$T/out" 2>&1
check "plan shows the upgrade" 'grep -q "\[U\] libhi .*1.0 -> 1.1" "$T/out"'
check "new version installed" '[[ $(cat "$PMO_ROOT/usr/share/libhi/v") == 1.1 ]]'
check "files gone in new version are removed" '[[ ! -e $PMO_ROOT/usr/share/libhi/old-only ]]'
"$PMO" -y update > "$T/out" 2>&1
check "second update has nothing to do" 'grep -q "nothing to do" "$T/out"'

echo "failures"
"$PMO" -y install needsbroken > "$T/out" 2>&1; rc=$?
check "failed build returns non-zero" '(( rc != 0 ))'
check "dependent package is skipped" 'grep -q "needsbroken skipped" "$T/out"'
check "summary says everything went to shit" 'grep -q "everything went to shit" "$T/out"'
"$PMO" -y install thief > "$T/out" 2>&1
check "file conflicts are refused" 'grep -q "conflict" "$T/out" && [[ $(head -c2 "$PMO_ROOT/usr/bin/hello") == "#!" ]]'

echo "checksums"
sed -i 's/^sha256=.*/sha256=deadbeef/' "$PMO_RECIPES/app-misc/hello.pmo"
rm -f "$PMO_CACHE/hello-1.0.tar.gz"
"$PMO" -y install hello > "$T/out" 2>&1
check "bad sha256 is refused" 'grep -q "sha256 mismatch" "$T/out"'
sed -i "s/^sha256=.*/sha256=/; /^sha256=/a md5=$(md5sum "$T/hello-1.0.tar.gz" | cut -d' ' -f1)" "$PMO_RECIPES/app-misc/hello.pmo"
"$PMO" -y install hello > "$T/out" 2>&1
check "md5 is accepted" 'grep -q "all good" "$T/out"'

echo "remove"
"$PMO" -y remove libhi > "$T/out" 2>&1
check "refuses to remove a needed package" 'grep -q "needed by hello" "$T/out"'
"$PMO" -y remove hello libhi > "$T/out" 2>&1
check "removes both" '[[ ! -e $PMO_ROOT/usr/bin/hello && ! -e $PMO_ROOT/usr/share/libhi ]]'

echo "adopt"
"$PMO" adopt hello > /dev/null
check "adopted package is listed" '"$PMO" list | grep -q "hello .*(adopted)"'
"$PMO" -y remove hello > "$T/out" 2>&1
check "adopted package can't be removed blindly" 'grep -q "was adopted" "$T/out"'
"$PMO" -y install hello > /dev/null 2>&1
check "reinstall turns adopted into a real package" '! "$PMO" list | grep -q "hello .*(adopted)"'

echo "track"
mkdir -p "$T/foo-1.2.3" && cd "$T/foo-1.2.3"
touch -d 2001-01-01 old.conf
printf 'install:\n\tinstall -Dm755 /bin/true $(R)/usr/bin/foo\n\tinstall -Dpm644 old.conf $(R)/etc/foo/old.conf\n' > Makefile
echo y | "$PMO" track -- make install R="$PMO_ROOT" > "$T/out" 2>&1
check "track guesses name and version" '"$PMO" list | grep -q "foo .*1.2.3 .*(manual)"'
check "track catches install -p (old mtime)" '"$PMO" files foo | grep -qx /etc/foo/old.conf'
printf 'n\n\n' | "$PMO" track -n zzz -- touch "$PMO_ROOT/usr/bin/zzz" > "$T/out" 2>&1
check "answering n + empty name forgets it" '! "$PMO" list | grep -q zzz'
"$PMO" track -- false > "$T/out" 2>&1
check "failed command is not remembered" 'grep -q "nothing to remember" "$T/out"'
"$PMO" -y remove foo > /dev/null 2>&1
check "tracked package can be removed" '[[ ! -e $PMO_ROOT/usr/bin/foo && ! -e $PMO_ROOT/etc/foo ]]'

echo "hook"
cat > "$T/hook.sh" <<EOF
export PATH="$(dirname "$PMO"):\$PATH"
eval "\$(pmo hook)"
cd "$T/foo-1.2.3"
make -n install R="$PMO_ROOT" > /dev/null
make install R="$T/elsewhere" DESTDIR=x > /dev/null 2>&1
echo y | make install R="$PMO_ROOT" > /dev/null
EOF
bash "$T/hook.sh"
check "hook tracks plain make install" '"$PMO" list | grep -q "foo .*(manual)"'

echo "regressions (0.5.0)"
raw() {   # raw <name> <version> <recipe body>: recipe around the libhi tarball
  mkdir -p "$PMO_RECIPES/t"
  printf 'name=%s\nversion=%s\nurl=file://%s\nsha256=%s\ndeps=()\n%s\n' "$1" "$2" \
    "$T/libhi-1.0.tar.gz" "$(sha256sum "$T/libhi-1.0.tar.gz" | cut -d' ' -f1)" "$3" > "$PMO_RECIPES/t/$1.pmo"
}
R=$PMO_ROOT
raw midfail 1 'build() { false; echo CONTINUED; }
package() { echo x > "$PKGDIR/usr/bin/midfail"; }'
"$PMO" -y install midfail > "$T/out" 2>&1; rc=$?
check "a command failing in the middle of build() stops the build" '(( rc != 0 )) && [[ ! -e $R/usr/bin/midfail ]]'

raw conf 1 'package() { echo one > "$PKGDIR/etc/t.conf"; }'
"$PMO" -y install conf > /dev/null 2>&1
raw conf 2 'package() { echo two > "$PKGDIR/etc/t.conf"; }'
"$PMO" -y update > /dev/null 2>&1
check "untouched config is updated" '[[ $(cat "$R/etc/t.conf") == two ]]'
echo mine > "$R/etc/t.conf"
raw conf 3 'package() { echo three > "$PKGDIR/etc/t.conf"; }'
"$PMO" -y update > /dev/null 2>&1
check "edited config is kept, new one is .pmo-new" '[[ $(cat "$R/etc/t.conf") == mine && $(cat "$R/etc/t.conf.pmo-new") == three ]]'

raw mv 1 'package() { mkdir -p "$PKGDIR/lib"; echo 1 > "$PKGDIR/lib/mv.so"; }'
"$PMO" -y install mv > /dev/null 2>&1
raw mv 2 'package() { echo 2 > "$PKGDIR/usr/lib/mv.so"; }'
"$PMO" -y update > /dev/null 2>&1
check "/lib/x becoming /usr/lib/x doesn't delete the file" '[[ $(cat "$R/usr/lib/mv.so") == 2 ]]'
raw mvthief 1 'package() { mkdir -p "$PKGDIR/lib"; echo 3 > "$PKGDIR/lib/mv.so"; }'
"$PMO" -y install mvthief > "$T/out" 2>&1
check "conflict is seen through the /lib symlink" 'grep -q conflict "$T/out" && [[ $(cat "$R/usr/lib/mv.so") == 2 ]]'

raw stage 1 'package() { mkdir -p "$PKGDIR/lib"; echo 1 > "$PKGDIR/lib/stage.so"; mv "$PKGDIR/usr/lib/stage.so" "$PKGDIR/usr/bin/"; }'
"$PMO" -y install stage > /dev/null 2>&1
check "\$PKGDIR/lib is the same place as \$PKGDIR/usr/lib" '[[ -e $R/usr/bin/stage.so && -L $R/lib ]]'

raw evil 1 "touch $T/PWNED"
"$PMO" search > /dev/null
check "search never runs recipe code" '[[ ! -e $T/PWNED ]]'
rm -f "$PMO_RECIPES/t/evil.pmo"

raw i1 1 'package() { mkdir -p "$PKGDIR/usr/share/empty1"; echo a > "$PKGDIR/usr/share/info/dir"; echo a > "$PKGDIR/usr/share/info/i1.info"; }'
raw i2 1 'package() { echo b > "$PKGDIR/usr/share/info/dir"; echo b > "$PKGDIR/usr/share/info/i2.info"; }'
"$PMO" -y install i1 i2 > "$T/out" 2>&1
check "shared info/dir is not a conflict" 'grep -q "all good, 2/2" "$T/out"'
check "empty dirs made by a package survive" '[[ -d $R/usr/share/empty1 ]]'

( umask 077; raw um 1 'package() { echo x > "$PKGDIR/usr/bin/um"; }'; "$PMO" -y install um > /dev/null 2>&1 )
check "umask 077 doesn't lock /usr" '[[ $(stat -c %a "$R/usr") == 755 ]]'

raw core 1 'danger=1
package() { echo x > "$PKGDIR/usr/lib/core.so"; }'
"$PMO" -y install core > /dev/null 2>&1; "$PMO" -y remove core > /dev/null 2>&1
check "core packages are not removed with -y" '[[ -e $R/usr/lib/core.so ]]'
raw core 0.9 'danger=1
package() { echo old > "$PKGDIR/usr/lib/core.so"; }'
"$PMO" -y update > /dev/null 2>&1
check "update never downgrades" '[[ $(cat "$R/usr/lib/core.so") == x ]]'

raw big 1 'package() { mkdir -p "$PKGDIR/usr/share/big"; for i in $(seq 200); do echo 1 > "$PKGDIR/usr/share/big/$i"; done; }'
"$PMO" -y install big > /dev/null 2>&1
raw big 2 'package() { mkdir -p "$PKGDIR/usr/share/big"; for i in $(seq 100 400); do echo 2 > "$PKGDIR/usr/share/big/$i"; done; }'
# kill pmo in the middle of the merge: a fake tar unpacks a part of the files and shoots its parent
mkdir -p "$T/bin"; cat > "$T/bin/tar" <<EOF
#!/usr/bin/env bash
if [[ " \$* " == *" -xpf - "* ]]; then
  head -c 200000 | $(command -v tar) "\$@" 2>/dev/null; kill -9 \$PPID; exit 1
fi
exec $(command -v tar) "\$@"
EOF
chmod +x "$T/bin/tar"
PATH="$T/bin:$PATH" "$PMO" -y update > /dev/null 2>&1
check "(the merge really was interrupted)" '[[ -e $R/var/lib/pmo/journal/big/ready ]] && grep -rq 2 "$R/usr/share/big"'
"$PMO" adopt nothing-here > "$T/out" 2>&1
check "interrupted merge is rolled back on the next run" '[[ $(cat "$R"/usr/share/big/* | sort -u) == 1 && $(ls "$R/usr/share/big" | wc -l) == 200 && $(cat "$PMO_DB/big/version") == 1 ]]'
"$PMO" -y update > /dev/null 2>&1
check "and the update works after that" '[[ $(cat "$R"/usr/share/big/* | sort -u) == 2 && $(ls "$R/usr/share/big" | wc -l) == 301 ]]'
raw a1 1 'package() { false; }'; raw a2 1 'package() { echo x > "$PKGDIR/usr/bin/a2"; }'
"$PMO" -y -x install a1 a2 > /dev/null 2>&1
check "--stop stops at the first failure" '[[ ! -e $R/usr/bin/a2 ]]'

raw t1 1 'package() { echo 1 > "$PKGDIR/usr/share/both"; echo 1 > "$PKGDIR/usr/share/only1"; }'
raw t2 1 'package() { echo 2 > "$PKGDIR/usr/share/both"; }'
"$PMO" -y install t1 > /dev/null 2>&1
"$PMO" -y install t2 > /dev/null 2>&1
check "a conflict still stops the install by default" '[[ $(cat "$R/usr/share/both") == 1 && ! -d $PMO_DB/t2 ]]'
PMO_TAKE=1 "$PMO" -y install t2 > /dev/null 2>&1
check "PMO_TAKE=1 moves the file to the new owner" '[[ $(cat "$R/usr/share/both") == 2 && $("$PMO" owner /usr/share/both) == *t2* ]] && ! grep -qx /usr/share/both "$PMO_DB/t1/files"'
"$PMO" -y remove t1 > /dev/null 2>&1
check "removing the old owner keeps the file" '[[ -e $R/usr/share/both && ! -e $R/usr/share/only1 ]]'

echo "old libraries (0.6.0)"
# a real library and a real program, so that readelf has something to read
lib() {   # <version>
  raw sol "$1" "build() { echo 'int sol(void){return $1;}' > s.c; gcc -shared -fPIC -Wl,-soname,libsol.so.$1 -o libsol.so.$1.0 s.c; }
package() { cp libsol.so.$1.0 \"\$PKGDIR/usr/lib/\"; ln -s libsol.so.$1.0 \"\$PKGDIR/usr/lib/libsol.so.$1\"; ln -s libsol.so.$1 \"\$PKGDIR/usr/lib/libsol.so\"; }"
}
usesol() { LD_LIBRARY_PATH=$R/usr/lib "$R/usr/bin/usesol"; rc=$?; }
lib 1
raw usesol 1 "build() { echo 'int sol(void); int main(){return sol();}' > m.c; gcc m.c -L$R/usr/lib -lsol -o usesol; }
package() { cp usesol \"\$PKGDIR/usr/bin/\"; }"
"$PMO" -y install sol usesol > /dev/null 2>&1; usesol
check "(program works with library 1)" '(( rc == 1 ))'
lib 2; "$PMO" -y update > "$T/out" 2>&1; usesol
check "a new soname doesn't break the program" '(( rc == 1 ))'
check "old library and the file behind its link are kept" '[[ -e $R/usr/lib/libsol.so.1 && -e $R/usr/lib/libsol.so.1.0 && -e $R/usr/lib/libsol.so.2 ]]'
check "update says what to rebuild" 'grep -q "usesol.*pmo rebuild" "$T/out"'
check "rebuild check names the reason" '"$PMO" rebuild check | grep -q "usesol.*old libsol.so.1"'
"$PMO" -y rebuild > /dev/null 2>&1; usesol
check "after rebuild the program uses library 2" '(( rc == 2 ))'
check "and the old library is gone" '[[ ! -e $R/usr/lib/libsol.so.1 && ! -e $R/usr/lib/libsol.so.1.0 ]]'
check "nothing left to rebuild" '! "$PMO" rebuild check 2>/dev/null | grep -q libsol'
"$PMO" -y remove sol > "$T/out" 2>&1
check "a library in use can't be removed" 'grep -q "usesol" "$T/out" && [[ -e $R/usr/lib/libsol.so.2 ]]'
mv "$PMO_DB/usesol/needed" "$T/needed.bak"      # like a package installed by pmo 0.5
lib 3; "$PMO" -y update > /dev/null 2>&1; usesol
check "works for packages installed by an older pmo" '(( rc == 2 )) && [[ -e $R/usr/lib/libsol.so.3 ]]'
"$PMO" -y remove usesol > /dev/null 2>&1
check "removing the last user removes the kept library" '[[ ! -e $R/usr/lib/libsol.so.2 && -e $R/usr/lib/libsol.so.3 ]]'
raw python 3.15.2 'package() { mkdir -p "$PKGDIR/usr/lib/python3.15"; echo > "$PKGDIR/usr/lib/python3.15/os.py"; }'
raw pymod 1 'package() { mkdir -p "$PKGDIR/usr/lib/python3.15/site-packages"; echo > "$PKGDIR/usr/lib/python3.15/site-packages/m.py"; }'
"$PMO" -y install python pymod > /dev/null 2>&1
check "modules of the current python are fine" '! "$PMO" rebuild check 2>/dev/null | grep -q pymod'
raw python 3.16.0 'package() { mkdir -p "$PKGDIR/usr/lib/python3.16"; echo > "$PKGDIR/usr/lib/python3.16/os.py"; }'
"$PMO" -y update > /dev/null 2>&1
check "modules of an older python are reported" '"$PMO" rebuild check 2>/dev/null | grep -q "pymod.*older python"'
check "pmo info works" '"$PMO" info sol | grep -q "installed: *3"'

echo "ready packages (0.7.0)"
export PMO_PKGS=$T/pkgs; touch "$T/builds"
raw rp 1 "build() { echo x >> $T/builds; }
package() { echo data > \"\$PKGDIR/usr/share/rp\"; echo stock > \"\$PKGDIR/etc/rp.conf\"; echo other > \"\$PKGDIR/etc/rp2.conf\"; mkdir -p \"\$PKGDIR/var/lib/rp\"; chmod 700 \"\$PKGDIR/var/lib/rp\"; ln -s rp \"\$PKGDIR/usr/share/rp-link\"; echo s > \"\$PKGDIR/usr/bin/rps\"; chmod 4755 \"\$PKGDIR/usr/bin/rps\"; }"
PMO_PACK=1 "$PMO" -y install rp > /dev/null 2>&1
P=$(ls "$T"/pkgs/rp-1.pmo.tar.* 2>/dev/null)
check "PMO_PACK=1 saves a ready package" '[[ -s $P ]]'
fresh() { export PMO_ROOT=$T/root$1; export PMO_DB=$PMO_ROOT/var/lib/pmo/installed; mkdir -p "$PMO_ROOT/usr/lib"; ln -s usr/lib "$PMO_ROOT/lib"; }
fresh 2
"$PMO" -y -b install rp > "$T/out" 2>&1
check "installs it into an empty system without building" '[[ $(wc -l < "$T/builds") == 1 && $(cat "$PMO_ROOT/usr/share/rp-link") == data ]]'
check "modes, setuid and empty directories survive" '[[ $(stat -c %a "$PMO_ROOT/usr/bin/rps") == 4755 && $(stat -c %a "$PMO_ROOT/var/lib/rp") == 700 ]]'
check "service data stays out of the system" '[[ ! -e $PMO_ROOT/.PMO ]] && ! grep -q PMO "$PMO_DB/rp/files"'
check "same database as after a normal build" 'diff -r -x installed_at "$T/root/var/lib/pmo/installed/rp" "$PMO_DB/rp"'
echo secret > "$PMO_ROOT/etc/rp.conf"
"$PMO" -y -b install rp > /dev/null 2>&1
check "reinstall keeps an edited config" '[[ $(cat "$PMO_ROOT/etc/rp.conf") == secret && $(cat "$PMO_ROOT/etc/rp.conf.pmo-new") == stock ]]'
export PMO_PKGS=$T/pkgs2
"$PMO" pack rp > "$T/out" 2>&1
P=$(ls "$T"/pkgs2/rp-1.pmo.tar.* 2>/dev/null)
check "pmo pack leaves the edited config out and says so" '[[ -s $P ]] && ! tar -tf "$P" | grep -q "etc/rp.conf$" && tar -tf "$P" | grep -q "etc/rp2.conf$" && grep -q "left out: /etc/rp.conf" "$T/out"'
fresh 3
"$PMO" -y -b install rp > /dev/null 2>&1
check "a package from pmo pack installs too" '[[ $(wc -l < "$T/builds") == 1 && -u $PMO_ROOT/usr/bin/rps && $(cat "$PMO_ROOT/etc/rp2.conf") == other ]]'
echo "# changed" >> "$PMO_RECIPES/t/rp.pmo"
"$PMO" -y -b install rp > /dev/null 2>&1
check "a changed recipe is built from source" '[[ $(wc -l < "$T/builds") == 2 ]]'
PMO_PACK=1 "$PMO" -y install rp > /dev/null 2>&1; : > "$P"; "$PMO" -y -b install rp > "$T/out" 2>&1
check "a broken package is not used" '[[ -s $PMO_ROOT/usr/share/rp ]]'
rm -f "$PMO_ROOT/usr/share/rp"; rm -rf "$T/pkgs2"
check "pmo pack refuses when files are missing" '! "$PMO" pack rp > "$T/out" 2>&1 && grep -q "missing on the system" "$T/out"'

echo "drafts (0.8.0)"
pkg drafty 1.2 'all:\n\techo hi > h\ninstall:\n\tinstall -Dm644 h $(DESTDIR)$(PREFIX)/share/drafty/h\n'
"$PMO" new "file://$T/drafty-1.2.tar.gz" > "$T/out" 2>&1
check "pmo new writes a recipe with name, version and checksum" 'grep -q "^name=drafty" "$PMO_RECIPES/local/drafty.pmo" && grep -q "^version=1.2" "$PMO_RECIPES/local/drafty.pmo" && grep -qF "drafty-\$version.tar.gz" "$PMO_RECIPES/local/drafty.pmo"'
sed -i 's/^deps=.*/deps=()/' "$PMO_RECIPES/local/drafty.pmo"; "$PMO" -y install drafty > "$T/out" 2>&1
check "and it installs" '[[ $(cat "$PMO_ROOT/usr/share/drafty/h") == hi ]]'
echo font > "$T/some.ttf"; printf 'name=onefile\nversion=1\nurl=file://%s\nsha256=%s\ndeps=()\npackage() { install -Dm644 some.ttf "$PKGDIR"/usr/share/fonts/some.ttf; }\n' "$T/some.ttf" "$(sha256sum < "$T/some.ttf" | cut -d" " -f1)" > "$PMO_RECIPES/local/onefile.pmo"
"$PMO" -y install onefile > "$T/out" 2>&1
check "a single file instead of an archive works" '[[ -s $PMO_ROOT/usr/share/fonts/some.ttf ]]'

echo "more repositories (0.9.0)"
G=$T/more; mkdir -p "$G/app-x"; sed 's/^name=.*/name=fromextra/' "$PMO_RECIPES/local/onefile.pmo" > "$G/app-x/fromextra.pmo"
( cd "$G" && git init -q && git add . && git -c user.name=t -c user.email=t@t commit -qm 1 ) > /dev/null 2>&1
"$PMO" -y repo add "$G" > "$T/out" 2>&1
check "pmo repo add finds recipes of another repository" '"$PMO" search fromextra | grep -q "app-x/fromextra"'
"$PMO" -y repo remove more > "$T/out" 2>&1
check "pmo repo remove forgets them" '! "$PMO" search fromextra | grep -q fromextra && [[ -d $G/app-x ]]'

echo "pmo.conf (0.10.0)"
mkdir -p "$PMO_ROOT/etc"; printf '# comment\nJOBS=3\nCFLAGS="-O2 -pipe"\nBAD=$(touch %s/hacked)\n' "$T" > "$PMO_ROOT/etc/pmo.conf"
raw cf 1 'build() { echo "$CFLAGS|$MAKEFLAGS" > f; }
package() { cp f "$PKGDIR/usr/share/cf"; }'
"$PMO" -y install cf > "$T/out" 2>&1
check "CFLAGS and JOBS from pmo.conf reach the build" '[[ $(cat "$PMO_ROOT/usr/share/cf") == "-O2 -pipe|-j3" ]]'
check "nothing in pmo.conf is executed" '[[ ! -e $T/hacked ]]'
PMO_JOBS=5 "$PMO" -y install cf > "$T/out" 2>&1
check "the environment wins" '[[ $(cat "$PMO_ROOT/usr/share/cf") == *-j5 ]]'
echo danger=1 >> "$PMO_RECIPES/t/cf.pmo"; "$PMO" -y install cf > "$T/out" 2>&1
check "core packages ignore CFLAGS" '[[ $(cat "$PMO_ROOT/usr/share/cf") == "|-j3" ]]'

echo "newer versions (0.11.0)"
W=$T/www; mkdir -p "$W"/flat "$W"/gcc/gcc-{16.2.0,16.3.0} "$W"/glib/{2.90,2.91} "$W"/nano/{v9,v10}
touch "$W"/flat/foo-{1.2,1.10,2.0rc1,1.9}.tar.gz "$W"/flat/foobar-9.tar.gz "$W"/gcc/gcc-16.2.0/gcc-16.2.0.tar.xz "$W"/gcc/gcc-16.3.0/gcc-16.3.0.tar.xz \
      "$W"/glib/2.90/glib-2.90.2.tar.xz "$W"/glib/2.91/glib-2.91.1.tar.xz "$W"/nano/v9/nano-9.4.tar.xz "$W"/nano/v10/nano-10.1.tar.xz "$W"/flat/ssh-{10.6p2,10.7p1}.tar.gz
( cd "$W" && exec python3 -m http.server 18765 --bind 127.0.0.1 ) > /dev/null 2>&1 & web=$!
export no_proxy=127.0.0.1; for i in 1 2 3 4 5 6 7 8 9 10; do curl -fs http://127.0.0.1:18765/ > /dev/null && break; sleep 0.3; done
look() { printf 'name=%s\nversion=%s\nurl=http://127.0.0.1:18765/%s\ndeps=()\n%s\n' "$1" "$2" "$3" "${4:-}" > "$PMO_RECIPES/t/$1.pmo"; }
look lk-foo 1.2 'flat/foo-$version.tar.xz'; look lk-gcc 16.2.0 'gcc/gcc-$version/gcc-$version.tar.xz'; look lk-glib 2.90.2 'glib/2.90/glib-$version.tar.xz'
look lk-nano 9.4 'nano/v9/nano-$version.tar.xz'; look lk-ssh 10.6p2 'flat/ssh-$version.tar.gz'; look lk-hold 1.2 'flat/foo-$version.tar.gz' hold=1.2
"$PMO" check lk-foo lk-gcc lk-glib lk-nano lk-ssh lk-hold > "$T/out" 2>&1
check "check: a page with files, without rc" 'grep -qE "lk-foo +1.2 +-> .*1\.10" "$T/out"'
check "check: directories named after versions" 'grep -qE "16\.3\.0" "$T/out" && grep -qE "2\.91\.1" "$T/out" && grep -qE "10\.1" "$T/out"'
check "check: versions like 10.6p2" 'grep -qE "10\.7p1" "$T/out"'
check "check: hold keeps the branch" '! grep -q "lk-hold.*->" "$T/out" && grep -q "5 of 6" "$T/out"'
kill $web; rm -f "$PMO_RECIPES"/t/lk-*.pmo

echo "ports from CRUX (0.12.0)"
C=$T/crux; mkdir -p "$C"/opt/{cx,cx-evil,cx-bad,cx-loop} "$C"/xorg/xorg-cxlib "$C"/contrib/cx-dep "$C"/opt/cx-tool "$T"/src/{cxdata-5,cx-dep-2}
pkg cx 1.2.3 'all:\n\techo "$(CFLAGS)" > h\ninstall:\n\tinstall -Dm644 h $(DESTDIR)/usr/share/cx/h\n'
pkg cx-dep 2 'all:\ninstall:\n\tinstall -Dm644 Makefile $(DESTDIR)/usr/share/cx-dep\n'
echo data > "$T/src/cxdata-5/d"; tar -czf "$T/cxdata-5.tar.gz" -C "$T/src" cxdata-5
mv "$T"/cx-1.2.3.tar.gz "$T"/cx-dep-2.tar.gz "$T"/cxdata-5.tar.gz "$C"; echo single > "$C/one.txt"
cat > "$C/opt/cx/Pkgfile" <<'X'
# Description: A test port
# URL:         http://example.org
# Maintainer:  Nobody
# Depends on:  xorg-cxlib, cx-dep libhi
# Optional:    cx-opt

name=cx
version=1.2.3
release=2
_short=${version%.*}
source=(http://127.0.0.1:18766/$name-$version.tar.gz
  http://127.0.0.1:18766/{cxdata-5.tar.gz,one.txt}   # two more
  cx.patch)
renames=(SKIP SKIP two.txt SKIP)

helper() {
  echo "$1" > $PKG/usr/share/cx/helper
}

build () {
  cd $name-$version
  make -j ${JOBS:-1} CFLAGS="$CFLAGS"
  make DESTDIR=$PKG install
  helper $_short
  cat $SRC/cxdata-5/d $SRC/two.txt $SRC/cx.patch > $PKG/usr/share/cx/all
  prt-get isinst xorg-cxlib && touch $PKG/usr/share/cx/has-lib
  ! prt-get isinst cx-nothing || touch $PKG/usr/share/cx/wrong
  install -D /dev/null $PKG/etc/rc.d/cx
}
X
echo patched > "$C/opt/cx/cx.patch"; echo "read me" > "$C/opt/cx/README"
printf '#!/bin/sh\ntouch /nonexistent/x\n' > "$C/opt/cx/post-install"
cat > "$C/contrib/cx-dep/Pkgfile" <<'X'
# Depends on: cx
name=cx-dep
version=2
release=1
source=(http://127.0.0.1:18766/$name-$version.tar.gz)
build() { cd $name-$version; make DESTDIR=$PKG install; }
X
sed 's/^# Depends.*//; s/cx-dep/cx-loop/' "$C/contrib/cx-dep/Pkgfile" > "$C/opt/cx-loop/Pkgfile"
printf 'name=xorg-cxlib\nversion=1\nrelease=1\nsource=()\nbuild() {\n  echo lib > $PKG/usr/share/cxlib\n}\n' > "$C/xorg/xorg-cxlib/Pkgfile"
printf 'name=cx-evil\nversion=1$(touch %s/hacked2)\nrelease=1\nsource=()\nbuild() { :; }\n' "$T" > "$C/opt/cx-evil/Pkgfile"
printf 'name=cx-bad\nversion=1 touch %s/hacked2\nrelease=1\nsource=()\nbuild() { :; }\n' "$T" > "$C/opt/cx-bad/Pkgfile"
crux_sign() { ( cd "$C/$1" && for f in Pkgfile ${2:-}; do s=$f; [[ -f $s ]] || s=$C/$f; [[ $f == two.txt ]] && s=$C/one.txt; echo "SHA256 ($f) = $(sha256sum < "$s" | cut -d' ' -f1)"; done ) > "$C/$1/.signature"; }
crux_sign opt/cx "cx-1.2.3.tar.gz cxdata-5.tar.gz two.txt cx.patch"; crux_sign contrib/cx-dep cx-dep-2.tar.gz; crux_sign xorg/xorg-cxlib; crux_sign opt/cx-loop
( cd "$C" && exec python3 -m http.server 18766 --bind 127.0.0.1 ) > /dev/null 2>&1 & web=$!
for i in 1 2 3 4 5 6 7 8 9 10; do curl -fs http://127.0.0.1:18766/ > /dev/null && break; sleep 0.3; done
export PMO_CRUX=http://127.0.0.1:18766
sed -i 's/^# Depends on: cx$//' "$C/contrib/cx-dep/Pkgfile"; crux_sign contrib/cx-dep cx-dep-2.tar.gz
"$PMO" -y import crux cx > "$T/out" 2>&1
check "import: the port and what it needs become recipes" '[[ -f $PMO_RECIPES/local/cx.pmo && -f $PMO_RECIPES/local/cx-dep.pmo && -f $PMO_RECIPES/local/xorg-cxlib.pmo ]] && "$PMO" show cx | grep -q "^deps=(xorg-cxlib cx-dep libhi)"'
"$PMO" -y install cx > "$T/out" 2>&1
check "import: it builds like in CRUX" '[[ $(cat "$PMO_ROOT/usr/share/cx/helper") == 1.2 && -n $(cat "$PMO_ROOT/usr/share/cx/h") && $(tr "\n" " " < "$PMO_ROOT/usr/share/cx/all") == "data single patched " ]]'
check "import: prt-get isinst knows our packages" '[[ -e $PMO_ROOT/usr/share/cx/has-lib && ! -e $PMO_ROOT/usr/share/cx/wrong ]]'
check "import: services of CRUX stay out" '[[ ! -e $PMO_ROOT/etc/rc.d ]] && grep -q "OpenRC" "$PMO_RECIPES/local/cx.pmo"'
"$PMO" -y import crux cx-evil cx-bad > "$T/out" 2>&1
check "import: a port with commands in its head is refused and not run" '[[ ! -e $T/hacked2 && ! -e $PMO_RECIPES/local/cx-evil.pmo && ! -e $PMO_RECIPES/local/cx-bad.pmo ]]'
check "import: no checksum, no recipe" '! "$PMO" -y import crux cx-loop > "$T/out" 2>&1 && [[ ! -e $PMO_RECIPES/local/cx-loop.pmo ]]'
check "import: a recipe of ours is not replaced" '! "$PMO" -y import crux libhi > "$T/out" 2>&1 && grep -q "already a recipe" "$T/out"'
sed -i 's/^release=2/release=3/' "$C/opt/cx/Pkgfile"; "$PMO" -y import crux update > "$T/out" 2>&1
check "import: a changed port with an old signature is refused" 'grep -q "match its checksum" "$T/out" && grep -q "1.2.3-2" "$PMO_RECIPES/local/cx.pmo"'
crux_sign opt/cx "cx-1.2.3.tar.gz cxdata-5.tar.gz two.txt cx.patch"; "$PMO" -y import crux update > "$T/out" 2>&1
check "import: update takes new versions and keeps the old recipe" 'grep -q "1.2.3-3" "$PMO_RECIPES/local/cx.pmo" && grep -q "1.2.3-2" "$PMO_RECIPES/local/cx.pmo.old"'
kill $web; unset PMO_CRUX

echo "pkg-bin and provides (0.13.0)"
export PMO_PKGS=$T/pkgs13 PMO_RELEASES=file://$T/pkgs13
pkg big 3 'all:\ninstall:\n\tinstall -Dm755 Makefile $(DESTDIR)/usr/bin/big\n\tchmod 4755 $(DESTDIR)/usr/bin/big\n'
recipe t big 3 ""; pkg user 1 'all:\ninstall:\n\tinstall -Dm644 Makefile $(DESTDIR)/usr/share/user\n'; recipe t user 1 big
"$PMO" -y install big > "$T/out" 2>&1; "$PMO" -y makebin big > "$T/out" 2>&1
check "makebin writes a file and a recipe" '[[ -s $PMO_PKGS/big-bin.pmo ]] && grep -q "^provides=big" "$PMO_PKGS/big-bin.pmo"'
cp "$PMO_PKGS/big-bin.pmo" "$PMO_RECIPES/t/"
check "big and big-bin don't live together" '! "$PMO" -y install big-bin > "$T/out" 2>&1 && grep -q "same thing" "$T/out"'
"$PMO" -y remove big > "$T/out" 2>&1; "$PMO" -y install user big-bin > "$T/out" 2>&1
check "big-bin is taken instead of big, before the one who needs it" '[[ -u $PMO_ROOT/usr/bin/big && -d $PMO_DB/big-bin && ! -d $PMO_DB/big && -d $PMO_DB/user && ! -e $PMO_ROOT/.PMO ]] && grep -q "big-bin" "$T/out"'
check "what it gives is seen when removing" '! "$PMO" -y remove big-bin > "$T/out" 2>&1 && grep -q "needed by user" "$T/out"'
check "building big asks to remove big-bin first" '! "$PMO" -y install big > "$T/out" 2>&1 && grep -q "remove big-bin first" "$T/out"'
"$PMO" -y update > "$T/out" 2>&1
check "update doesn't bring big back" '[[ ! -d $PMO_DB/big ]]'

echo "nothing strange in the environment of a build (0.14.0)"
raw envv 1 'build() { env | sed "s/=.*//" | sort > e; }
package() { cp e "$PKGDIR/usr/share/envv"; }'
"$PMO" -y install envv > "$T/out" 2>&1
# configure scripts read names like SRCDIR, so everything of ours except PKGDIR and MAKEFLAGS starts with PMO_
check "only PKGDIR, MAKEFLAGS and PMO_ names are added" '[[ -z $(comm -23 "$PMO_ROOT/usr/share/envv" <(env | sed "s/=.*//" | sort) | grep -vE "^(PKGDIR|MAKEFLAGS|PMO_[A-Z_]+|CFLAGS|CXXFLAGS|_|SHLVL|PWD|OLDPWD)$") ]]'

"$PMO" fetch envv > "$T/out" 2>&1; rm -rf "$PMO_CACHE/cf"
check "fetch downloads without building" '"$PMO" fetch cf > "$T/out" 2>&1 && [[ -n $(ls "$PMO_CACHE/cf") ]] && ! "$PMO" fetch nothing-like-that > "$T/out" 2>&1'
echo "rollback and bump (0.14.0)"
export PMO_PKGS=$T/pkgs14
mk() { pkg rb "$1" "all:\ninstall:\n\tinstall -d \$(DESTDIR)/usr/share/rb\n\techo $1 > \$(DESTDIR)/usr/share/rb/v\n\ttouch \$(DESTDIR)/usr/share/rb/only-$1\n"; recipe t rb "$1" ""; }
mk 1.0; "$PMO" -y install rb > "$T/out" 2>&1
for v in 1.1 1.2 1.3; do mk $v; "$PMO" -y update > "$T/out" 2>&1; done
check "old versions are saved, two of them" '[[ ! -e $(echo $PMO_PKGS/rb-1.0*) && -e $(echo $PMO_PKGS/rb-1.1*) && -e $(echo $PMO_PKGS/rb-1.2*) ]]'
"$PMO" -y rollback rb > "$T/out" 2>&1
check "rollback brings the previous one" '[[ $(cat "$PMO_ROOT/usr/share/rb/v") == 1.2 && -e $PMO_ROOT/usr/share/rb/only-1.2 && ! -e $PMO_ROOT/usr/share/rb/only-1.3 && $(cat "$PMO_DB/rb/version") == 1.2 ]]'
"$PMO" -y update > "$T/out" 2>&1
check "update skips the version we left" '[[ $(cat "$PMO_DB/rb/version") == 1.2 ]] && grep -q "rolled it back from 1.3" "$T/out"'
mk 1.4; "$PMO" -y update > "$T/out" 2>&1
check "but takes the next one" '[[ $(cat "$PMO_DB/rb/version") == 1.4 && ! -e $PMO_DB/rb/held ]]'
"$PMO" -y rollback rb 1.1 > "$T/out" 2>&1
check "rollback to a given version" '[[ $(cat "$PMO_DB/rb/version") == 1.1 ]]'
check "no such version, nothing happens" '! "$PMO" -y rollback rb 0.5 > "$T/out" 2>&1 && [[ $(cat "$PMO_DB/rb/version") == 1.1 ]]'
W=$T/w14; mkdir -p "$W"/bp/{2.90,2.91} "$T/clone/cat"; echo x > "$W/x"; tar -czf "$W/bp/2.90/bp-2.90.1.tar.gz" -C "$W" x; echo y > "$W/x"; tar -czf "$W/bp/2.91/bp-2.91.0.tar.gz" -C "$W" x
( cd "$W" && exec python3 -m http.server 18767 --bind 127.0.0.1 ) > /dev/null 2>&1 & web=$!
for i in 1 2 3 4 5 6 7 8 9 10; do curl -fs http://127.0.0.1:18767/ > /dev/null && break; sleep 0.3; done
printf 'name=bp\nversion=2.90.1\nurl=http://127.0.0.1:18767/bp/2.90/bp-$version.tar.gz\nmd5=0123\nsha256=\ndeps=()\npackage() { : /doc/bp-2.90.1; }\n' > "$T/clone/cat/bp.pmo"
( cd "$T/clone" && "$PMO" bump bp ) > "$T/out" 2>&1
check "bump: version, directory and checksum" 'grep -qx "version=2.91.0" "$T/clone/cat/bp.pmo" && grep -qF "bp/2.91/bp-\$version.tar.gz" "$T/clone/cat/bp.pmo" && grep -qx "sha256=$(sha256sum < "$W/bp/2.91/bp-2.91.0.tar.gz" | cut -d" " -f1)" "$T/clone/cat/bp.pmo" && ! grep -q "^md5" "$T/clone/cat/bp.pmo" && grep -q "doc/bp-2.91.0;" "$T/clone/cat/bp.pmo"'
check "bump: a version that doesn't exist changes nothing" '! ( cd "$T/clone" && "$PMO" bump bp 9.9 ) > "$T/out" 2>&1 && grep -qx "version=2.91.0" "$T/clone/cat/bp.pmo"'
kill $web

echo "clean (0.16.0)"
mkdir -p "$PMO_ROOT"/{sources,opt/pmo-src,usr/src/linux-9.9/include/config,usr/src/linux-8.8/include/config,boot,usr/lib/modules/9.9-x,var/lib/pmo-bootstrap/done} "$PMO_CACHE/zz"
for f in "$PMO_ROOT"/{sources/a,opt/pmo-src/a,usr/src/linux-9.9/a,usr/src/linux-8.8/a} "$PMO_CACHE/zz/a"; do head -c 3000000 /dev/urandom > "$f"; done
echo 9.9-x > "$PMO_ROOT/usr/src/linux-9.9/include/config/kernel.release"; echo 8.8-x > "$PMO_ROOT/usr/src/linux-8.8/include/config/kernel.release"; touch "$PMO_ROOT/boot/config-9.9-x"
"$PMO" -y clean > "$T/out" 2>&1
check "clean: -y takes only what comes again" '[[ ! -e $PMO_CACHE/zz && -e $PMO_ROOT/sources/a && -e $PMO_ROOT/usr/src/linux-9.9/a && -d $PMO_CACHE ]] && ls "$PMO_PKGS"/*.zst > /dev/null'
touch "$PMO_ROOT/var/lib/pmo-bootstrap/done/f-packages"; yes n | "$PMO" clean > "$T/out" 2>&1
check "clean: no means no" '[[ -e $PMO_ROOT/sources/a && -e $PMO_ROOT/usr/src/linux-9.9/a ]] && grep -q "MB  sources of the installer" "$T/out"'
yes y | "$PMO" clean > "$T/out" 2>&1
check "clean: yes to everything, but a kernel without its config stays" '[[ ! -e $PMO_ROOT/sources/a && ! -e $PMO_ROOT/opt/pmo-src && ! -e $PMO_ROOT/usr/src/linux-9.9 && -e $PMO_ROOT/usr/src/linux-8.8/a ]] && ! ls "$PMO_PKGS"/*.zst > /dev/null 2>&1'
check "clean: programs still belong to their packages" '"$PMO" list > "$T/out" 2>&1 && [[ -d $PMO_DB/user ]]'

cd /
rm -rf "$T"
echo
echo "passed: $pass, failed: $fail"
(( fail == 0 ))
