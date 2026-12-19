# chapter06: diffutils 3.12
# source: diffutils-3.12.tar.xz
./configure --prefix=/usr   \
            --host=$LFS_TGT \
            gl_cv_func_strcasecmp_works=yes \
            --build=$(./build-aux/config.guess)
make
make DESTDIR=$LFS install
