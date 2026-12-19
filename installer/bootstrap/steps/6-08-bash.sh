# chapter06: bash 5.3
# source: bash-5.3.tar.gz
./configure --prefix=/usr                      \
            --build=$(sh support/config.guess) \
            --host=$LFS_TGT                    \
            --without-bash-malloc              \
            --docdir=/usr/share/doc/bash-5.3
make
make DESTDIR=$LFS install
ln -sfv bash $LFS/bin/sh
