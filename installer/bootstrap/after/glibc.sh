cat > /etc/nsswitch.conf << "EOF"
# Begin /etc/nsswitch.conf
passwd: files
group: files
shadow: files
hosts: files dns
networks: files
protocols: files
services: files
ethers: files
rpc: files
# End /etc/nsswitch.conf
EOF
cat > /etc/ld.so.conf << "EOF"
/usr/local/lib
/opt/lib
include /etc/ld.so.conf.d/*.conf
EOF
mkdir -pv /etc/ld.so.conf.d
mkdir -pv /usr/lib/locale
localedef -i C -f UTF-8 C.UTF-8 || true      # warns and returns 1, the book expects it
localedef -i en_US -f UTF-8 en_US.UTF-8
localedef -i ru_RU -f UTF-8 ru_RU.UTF-8
locale -a | grep -i 'ru_RU.utf8'
# time zones
rm -rf /tmp/tz; mkdir /tmp/tz; cd /tmp/tz
tar -xf /sources/tzdata*.tar.gz
ZONEINFO=/usr/share/zoneinfo
mkdir -pv $ZONEINFO/{posix,right}
for tz in etcetera southamerica northamerica europe africa antarctica asia australasia backward; do
  zic -L /dev/null   -d $ZONEINFO       $tz
  zic -L /dev/null   -d $ZONEINFO/posix $tz
  zic -L leapseconds -d $ZONEINFO/right $tz
done
cp -v zone.tab zone1970.tab iso3166.tab $ZONEINFO
zic -d $ZONEINFO -p America/New_York
[ ! -e "$ZONEINFO/$PMO_TZ" ] || ln -sfv "$ZONEINFO/$PMO_TZ" /etc/localtime
cd /; rm -rf /tmp/tz
ldconfig
