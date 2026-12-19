for i in {init,shutdown}; do
  ln -sfv openrc-$i /sbin/$i
done
cat > /sbin/poweroff << "EOF"
#!/bin/sh
/sbin/shutdown --poweroff now
EOF
cat > /sbin/reboot << "EOF"
#!/bin/sh
/sbin/shutdown --reboot now
EOF
chmod 755 /sbin/poweroff /sbin/reboot
