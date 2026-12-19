# chapter 9 of the book (OpenRC): services, readline, shells
rm -vf /etc/runlevels/default/agetty*
for i in $(seq 1 6); do
  ln -sfv agetty /etc/init.d/agetty.tty$i
  rc-update add agetty.tty$i default
done
cat > /etc/init.d/udevd << "EOF"
#!/sbin/openrc-run
# Starts the udevd daemon.
# Authors: Zeckma - zeckma@linuxfromscratch.com
# Version: LFS 13.1-openrc

description="starts the udevd daemon"

command=/sbin/udevd
command_background=yes
pidfile="/run/${RC_SVCNAME}.pid"

depend() {
  after localnet
  after modules
}

stop() {
  ebegin "Stopping ${RC_SVCNAME}"
  /bin/udevadm control --exit
  eend $?
}
EOF

cat > /etc/init.d/udev-trigger << "EOF"
#!/sbin/openrc-run
# Coldplugs devices and settles the udevd daemon.
# Authors: Zeckma - zeckma@linuxfromscratch.com
# Version: LFS 13.1-openrc

description="coldplugs devices"

depend() {
  after udevd
  provides dev
  keyword -shutdown
}

start() {
  ebegin "Coldplugging devices"

  /bin/udevadm trigger --action=add    --type=subsystems
  /bin/udevadm trigger --action=add    --type=devices
  /bin/udevadm trigger --action=change --type=devices

# Wait for udevd to process the uevents we triggered
  /bin/udevadm settle --timeout=5

# If any LVM based partitions are on the system, ensure they
# are activated so they can be used.
  if [ -x /sbin/vgchange ]; then /sbin/vgchange -a y >/dev/null; fi
}
EOF

for i in udev{d,-trigger}; do
  chmod 755 /etc/init.d/$i
  rc-update add $i sysinit
done
cat > /etc/init.d/sysklogd << "EOF"
#!/sbin/openrc-run
# Starts the sysklogd daemon.
# Authors: Zeckma - zeckma@linuxfromscratch.com
# Version: LFS 13.1-openrc

command=/sbin/syslogd
pidfile="/run/${RC_SVCNAME}.pid"
command_background=true
command_args="-F ${sysklogd_options}"

depend() {
  need clock hostname
  after root
  provide logger
}

reload() {
  ebegin "Reloading sysklogd"
  start-stop-daemon --signal HUP --pidfile ${pidfile}
  eend $?
}
EOF

chmod 755 /etc/init.d/sysklogd
rc-update add sysklogd boot
cat > /etc/inputrc << "EOF"
# Begin /etc/inputrc
# Modified by Chris Lynn <roryo@roryo.dynup.net>

# Allow the command prompt to wrap to the next line
set horizontal-scroll-mode Off

# Enable 8-bit input
set meta-flag On
set input-meta On

# Turns off 8th bit stripping
set convert-meta Off

# Keep the 8th bit for display
set output-meta On

# none, visible or audible
set bell-style none

# All of the following map the escape sequence of the value
# contained in the 1st argument to the readline specific functions
"\eOd": backward-word
"\eOc": forward-word

# for linux console
"\e[1~": beginning-of-line
"\e[4~": end-of-line
"\e[5~": beginning-of-history
"\e[6~": end-of-history
"\e[3~": delete-char
"\e[2~": quoted-insert

# for xterm
"\eOH": beginning-of-line
"\eOF": end-of-line

# for Konsole
"\e[H": beginning-of-line
"\e[F": end-of-line

# uncomment for history search mode with up/down
# "\e[A": history-search-backward
# "\e[B": history-search-forward

# End /etc/inputrc
EOF
cat > /etc/shells << "EOF"
# Begin /etc/shells

/bin/sh
/bin/bash

# End /etc/shells
EOF
