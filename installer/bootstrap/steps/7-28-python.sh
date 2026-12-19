# chapter07: Python 3.15.2
# source: Python-3.15.2.tar.xz
./configure --prefix=/usr       \
            --enable-shared     \
            --without-ensurepip \
            --without-static-libpython
make
make install
