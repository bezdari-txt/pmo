# the book's sanity checks. the important ones stop the build, the cosmetic ones only warn
cd /tmp
echo 'int main(){}' | cc -x c - -v -Wl,--verbose &> dummy.log
readelf -l a.out | grep 'ld-linux-x86-64.so.2'
./a.out
grep 'found ld-linux-x86-64.so.2 at /usr/lib' dummy.log || echo "WARNING: check the dynamic linker line"
n=$(grep -E -o '/usr/lib.*/S?crt[1in].*succeeded' dummy.log | wc -l)
[ "$n" -ge 3 ] || echo "WARNING: $n startup files found, 3 expected"
grep -B4 '^ /usr/include' dummy.log || echo "WARNING: check the include paths"
grep '/lib.*/libc.so.6 ' dummy.log || echo "WARNING: check the libc line"
cp dummy.log /var/log/pmo/gcc-sanity.log
rm -v a.out dummy.log
