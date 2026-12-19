# chapter06: gzip 1.15
# source: gzip-1.15.tar.xz
./configure --prefix=/usr --host=$LFS_TGT
make
make DESTDIR=$LFS install
