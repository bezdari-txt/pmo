# chapter05: linux-headers 7.3.4
# source: linux-7.3.4.tar.xz
make mrproper
make headers
find usr/include -type f ! -name '*.h' -delete
cp -rv usr/include $LFS/usr
