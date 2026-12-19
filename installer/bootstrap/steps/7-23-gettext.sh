# chapter07: gettext 1.0
# source: gettext-1.0.tar.xz
./configure --disable-shared
make
cp -v gettext-tools/src/{msgfmt,msgmerge,xgettext} /usr/bin
