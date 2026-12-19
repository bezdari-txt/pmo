# chapter06: make 4.4.1
# source: make-4.4.1.tar.gz
./configure --prefix=/usr   \
            --host=$LFS_TGT \
            --build=$(build-aux/config.guess)
make
make DESTDIR=$LFS install
