#!/usr/bin/env bash
# PMO Linux installer: builds the whole system from source on an erased disk.
# made for a live system (Linux Mint, Arch...) started in UEFI mode. normally pmo-install starts it.
#
#   pmo-install            start, or continue where it stopped (also after a reboot)
#   pmo-install enter      shell inside the new system
#   pmo-install status     what is done
#   pmo-install config     answer the questions again (everything except the partitions)
#
# the disk is asked for and erased only once. if PMO Linux is already on a disk, the installer asks
# whether to continue there or to erase it and begin again. all questions are at the start, then it works alone.
# an encrypted disk: the partition has the label PMO-CRYPT, PMO-ROOT is inside of it.
# IMG=/path/file.img SIZE=40G    work in an image file, disks are not touched
set -Eeuo pipefail
umask 022

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(dirname "$HERE")      # the recipes
CMD=${1:-build}
case $CMD in build|enter|status|config) ;; *) sed -n '2,12s/^# \?//p' "$0"; exit 1 ;; esac
say()  { printf '\e[1;34m>>>\e[0m %s\n' "$*"; }
warn() { printf '\e[33m!!!\e[0m %s\n' "$*" >&2; }
die()  { printf '\e[31mxxx\e[0m %s\n' "$*" >&2; exit 1; }

(( EUID == 0 )) || die "root only, run it with sudo"
[[ $(uname -m) == x86_64 ]] || die "x86_64 only"

# a private mount namespace: nothing we mount is visible to the host, and everything is
# unmounted by itself when the script ends, even after ctrl-c or kill -9
if [[ ${PMO_NS:-} != 1 ]]; then
  export PMO_NS=1
  inhibit=()
  if [[ $CMD == build ]] && command -v systemd-inhibit >/dev/null && systemd-inhibit true 2>/dev/null; then
    inhibit=(systemd-inhibit --what=sleep:idle:handle-lid-switch --who=pmo --why="building LFS")
  fi
  exec "${inhibit[@]}" unshare -m --propagation private bash "$HERE/${0##*/}" "$@"
fi

OWNER_HOME=$(getent passwd "${SUDO_USER:-root}" | cut -d: -f6)
IMG=${IMG:+$(realpath -m "$IMG")}
SIZE=${SIZE:-40G}
LFS=/mnt/lfs
LFS_TGT=x86_64-lfs-linux-gnu
mem=$(awk '/MemTotal/ {print int($2 / 1572864)}' /proc/meminfo)     # 1.5 GB per compiler process
AUTO_JOBS=$(( mem < 1 ? 1 : mem < $(nproc) ? mem : $(nproc) ))
TOP=/mnt/.pmo-top
CONF=$TOP/bootstrap.conf          # outside of the system and its snapshots, root only. see conf_place

# ---------- host checks ----------
is_live() { [[ -d /run/casper || -d /cdrom/casper || -d /run/live || -d /run/archiso || $(findmnt -no FSTYPE /) =~ ^(overlay|aufs|tmpfs|squashfs)$ || ${PMO_FAKE_LIVE:-} == 1 ]]; }
missing_tools() {
  local t
  for t in bison gawk gcc g++ m4 make patch perl python3 texi2any xz curl bzip2 gzip \
           sfdisk wipefs losetup mkfs.btrfs mkfs.vfat btrfs mkswap openssl unshare runuser zstd modinfo; do
    command -v "$t" >/dev/null || printf '%s ' "$t"
  done
  [[ -e /usr/include/stdio.h ]] || printf 'stdio.h '
}
check_host() {
  local miss gccver; miss=$(missing_tools)
  if [[ -n $miss ]]; then
    warn "missing: $miss"
    if is_live && command -v apt-get >/dev/null; then
      say "installing build tools into the live session (lives in RAM)"
      apt-get update -q || true
      apt-get install -y -q build-essential bison gawk m4 patch perl python3 texinfo xz-utils curl \
        bzip2 fdisk btrfs-progs dosfstools openssl zstd kmod efibootmgr || die "apt failed. is the internet connected?"
      miss=$(missing_tools); [[ -z $miss ]] || die "still missing: $miss"
    elif is_live && command -v pacman >/dev/null; then
      say "installing build tools into the live session (lives in RAM)"
      mount -o remount,size=75% /run/archiso/cowspace 2>/dev/null || true
      pacman -Sy --noconfirm --needed base-devel python perl texinfo curl btrfs-progs dosfstools openssl kmod zstd >/dev/null || die "pacman failed. is the internet connected?"
      miss=$(missing_tools); [[ -z $miss ]] || die "still missing: $miss"
    else
      die "install them: gcc g++ bison gawk m4 make patch perl python3 texinfo xz curl btrfs-progs dosfstools"
    fi
  fi
  awk --version 2>&1 | grep -q GNU || die "awk must be gawk"
  if ! sh --version 2>&1 | grep -qi bash; then
    # the book needs it. changed only in a live session, which is gone after a reboot
    is_live || die "/bin/sh must be bash"
    ln -sf bash /bin/sh
  fi
  gccver=$(gcc -dumpfullversion)
  if [[ $(printf '%s\n' 16.2.0 "$gccver" | sort -V | tail -1) != 16.2.0 ]]; then
    warn "host gcc is $gccver, the book was tested only up to 16.2.0. it may fail in chapter 5"
  fi
}

# ---------- questions ----------
CONF_KEYS="HOSTNAME_ USER_ ROOT_HASH USER_HASH TZ_ LANG_ KEYMAP_ FONT_ ESP_MB SWAP_GB ROOT_GB FS CRYPT COMPRESS SPLIT_HOME JOBS TESTS INIT LOADER KERNEL KVER FIRMWARE EXTRA MODE EDITOR_ KEDIT CFLAGS_ PACKAGES SERVICES GROUPS_"
HOSTNAME_=pmo USER_="" ROOT_HASH="" USER_HASH="" TZ_="" LANG_=en_US.UTF-8 KEYMAP_=us FONT_=""
ESP_MB=1024 SWAP_GB="" ROOT_GB=0 FS=btrfs CRYPT=0 COMPRESS=1 SPLIT_HOME=1 JOBS=$AUTO_JOBS TESTS=0
INIT="" LOADER="" KERNEL="" KVER="" FIRMWARE=1 EXTRA=""
MODE="" EDITOR_=nano KEDIT=0 CFLAGS_="" PACKAGES="doas" SERVICES="dhcpcd" GROUPS_=wheel,audio,video,input
LOADERS="limine none"
PASSPHRASE=""                     # of the encrypted disk, never written anywhere
. "$HERE/ui.sh"

# how to install, which editor, which loaders this live system can set up
mode_question() {
  command -v efibootmgr >/dev/null && LOADERS="limine efistub none"
  if command -v grub-install >/dev/null && [[ -d /usr/lib/grub/x86_64-efi ]]; then LOADERS="limine grub ${LOADERS#limine }"; fi
  section "How to install"
  HELP[quick]="a few questions, good values for the rest"
  HELP[detailed]="settings files in an editor, kernel options, fstab"
  ask MODE "how much do you want to set up yourself" "${MODE:-quick}" 'quick|detailed' "quick or detailed"
  if [[ $MODE == detailed ]]; then
    HELP[nano]="easy: Ctrl+O saves, Ctrl+X leaves"; HELP[vim]=":wq saves and leaves"
    ask EDITOR_ "editor" "$EDITOR_" 'nano|vim' "nano or vim"
    if ! command -v "$EDITOR_" >/dev/null; then
      if command -v apt-get >/dev/null; then apt-get install -y -q "$EDITOR_" >/dev/null 2>&1 || true
      elif command -v pacman >/dev/null; then pacman -S --noconfirm --needed "$EDITOR_" >/dev/null 2>&1 || true; fi
      command -v "$EDITOR_" >/dev/null || die "can't install $EDITOR_, start again and choose the other one"
    fi
  fi
}
questions() {   # <1 = also ask about partitions>
  local ram k tz ok=0
  ram=$(awk '/MemTotal/ {print int(($2 + 1048575) / 1048576)}' /proc/meminfo)
  tz=$(readlink -f /etc/localtime || true); tz=${tz#*/zoneinfo/}
  [[ -n $TZ_ ]] || { TZ_=$tz; [[ -n $tz && $tz != /* && $tz != */UTC ]] || TZ_=UTC; }
  [[ -n $SWAP_GB ]] || SWAP_GB=$(( ram < 8 ? ram : 8 ))
  pick_ui; mode_question
  while (( ! ok )); do
    if [[ $MODE == detailed ]]; then
      USER_=${USER_:-user} INIT=${INIT:-openrc} KERNEL=${KERNEL:-lts} LOADER=${LOADER:-limine}; KVER=${KVER:-auto}
      edit_settings "$1"
      section "Passwords"; ask_password ROOT_HASH root; ask_password USER_HASH "$USER_"
      if [[ $1 == 1 && $CRYPT == 1 ]]; then ask_passphrase; fi
      kernel_choice
      # the list of options is ready now, so that nothing has to be asked in the middle of the build
      if [[ $KEDIT == 1 && $KERNEL != own ]]; then
        KFRAG=$(mktemp /tmp/pmo-kernel.XXXXXX); cp "$HERE/kernel.config" "$KFRAG"; edit "$KFRAG"
      fi
    else
      section "System"
      ask HOSTNAME_ "computer name" "$HOSTNAME_" '[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?' "letters, digits and - only"
      while :; do
        ask USER_ "your user name" "$USER_" '[a-z_][a-z0-9_-]{0,30}' "small latin letters, digits, _ and -"
        reserved_user "$USER_" || break
        note "the name $USER_ is taken by the system"; USER_=""
      done
      ask_password ROOT_HASH root
      ask_password USER_HASH "$USER_"
      while :; do
        ask TZ_ "time zone" "$TZ_" '[A-Za-z0-9_+/-]+' "for example Europe/Berlin"
        [[ $TZ_ != /* && -f /usr/share/zoneinfo/$TZ_ ]] && break
        note "no such time zone, for example Europe/Berlin"
      done
      HELP[en]="English"; HELP[ru]="Russian"; HELP[us]="English only"
      k=en; [[ $LANG_ == ru* ]] && k=ru
      ask k "language of the system" "$k" 'en|ru' "en or ru"
      if [[ $k == ru ]]; then LANG_=ru_RU.UTF-8; else LANG_=en_US.UTF-8; fi
      HELP[ru]="English and Russian, Alt+Shift"
      k=us; [[ $KEYMAP_ == ru* ]] && k=ru
      ask k "console keyboard" "$k" 'us|ru' "us or ru"
      if [[ $k == ru ]]; then KEYMAP_=ruwin_alt_sh-UTF-8 FONT_=LatArCyrHeb-16; else KEYMAP_=us FONT_=""; fi
      if [[ $1 == 1 ]]; then
        section "Disk"
        ask SWAP_GB "swap partition, GB (0 = none, RAM is $ram GB, hibernation needs at least that much)" "$SWAP_GB" '0|[1-9][0-9]{0,2}' "a whole number"
        ask ROOT_GB "PMO Linux partition, GB (0 = all the remaining space)" "$ROOT_GB" '0|[3-9][0-9]|[1-9][0-9]{2,4}' "0, or at least 30"
        HELP[btrfs]="snapshots, compression. going back after a bad update"; HELP[ext4]="the plain old one, nothing extra"
        HELP[xfs]="fast with big files, can't shrink"; HELP[f2fs]="made for SSD and flash drives"
        ask FS "file system" "$FS" 'btrfs|ext4|xfs|f2fs' "btrfs, ext4, xfs or f2fs"
        ask_yes CRYPT "encrypt the disk (asks for a passphrase at every start, no hibernation)" "$CRYPT"
        if [[ $CRYPT == 1 ]]; then ask_passphrase; fi
      fi
      system_questions
      section "Build"
      ask JOBS "parallel compiler processes (advised for this RAM: $AUTO_JOBS)" "$JOBS" '[1-9][0-9]{0,2}' "a number"
      ask PACKAGES "more packages at the end, separated by spaces (hyprland kitty = desktop, adds hours on a slow computer)" "$PACKAGES" '[a-z0-9+_. -]*' "names separated by spaces"
    fi
    if [[ " $PACKAGES " == *" hyprland "* && " $PACKAGES " != *" seatd "* ]]; then PACKAGES+=" seatd"; fi
    if [[ " $PACKAGES " == *" seatd "* && " $SERVICES " != *" seatd "* ]]; then SERVICES+=" seatd"; fi
    section "Check"
    if [[ $UI == text ]]; then show_config "$1"; ask_yes ok "is everything right" 1
    else ask_yes ok "$(show_config "$1")

Is everything right" 1; fi
  done
  if [[ $UI != text ]]; then clear; fi
}
# newest versions from kernel.org; the numbers here are only for when it doesn't answer
kernel_version() {   # <longterm|stable>
  local v; v=$(curl -fsSL -m 20 https://www.kernel.org/finger_banner 2>/dev/null | grep "latest $1" | grep -v EOL | awk '{print $NF}' | sort -V | tail -1 || true)
  if [[ $v =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then echo "$v"; elif [[ $1 == stable ]]; then echo 7.3.4; else echo 6.18.68; fi
}
kernel_choice() {
  case $KERNEL in
    lts)    if [[ $KVER == auto || $KVER == own || -z $KVER || $MODE != detailed ]]; then KVER=$(kernel_version longterm); fi ;;
    newest) if [[ $KVER == auto || $KVER == own || -z $KVER || $MODE != detailed ]]; then KVER=$(kernel_version stable); fi ;;
    own)    KVER=own ;;
  esac
}
system_questions() {
  local l=$LOADERS
  section "Kernel and boot loader"
  INIT=openrc
  HELP[lts]="universal, the newest long-term version"; HELP[newest]="universal, the newest stable version"
  HELP[own]="none now, you build it later. doesn't boot until then"
  ask KERNEL "kernel" "${KERNEL:-lts}" 'lts|newest|own' "lts, newest or own"
  kernel_choice
  if [[ $KERNEL == own || $CRYPT == 1 ]]; then l="limine none"; fi
  [[ " $l " == *" ${LOADER:-limine} "* ]] || LOADER=limine
  ask_yes FIRMWARE "firmware for wi-fi, video, bluetooth (650 MB to download)" "$FIRMWARE"
  HELP[limine]="small and simple, the default"; HELP[grub]="the well-known one"; HELP[efistub]="no menu, UEFI starts the kernel itself"; HELP[none]="set it up by hand"
  ask LOADER "boot loader" "${LOADER:-limine}" "${l// /|}" "one of: $l"
  ask EXTRA "extra kernel parameters (usually empty)" "$EXTRA" "[^\"'\\\\]*" "no quotes"
}
show_config() {
  echo; echo "  name      $HOSTNAME_, user $USER_"
  echo "  locale    $LANG_, keyboard $KEYMAP_, time zone $TZ_"
  if [[ $1 == 1 ]]; then
    local root="all the rest" c=off h="inside the system"
    [[ $ROOT_GB == 0 ]] || root="$ROOT_GB GB"; [[ $COMPRESS == 0 ]] || c=zstd; [[ $SPLIT_HOME == 0 ]] || h="own subvolume"
    if [[ $FS == btrfs ]]; then c=", compression $c, /home: $h"; else c=""; fi
    echo "  disk      boot $ESP_MB MB, system $root, $FS$c, swap $SWAP_GB GB"
    echo "  encrypted $( [[ $CRYPT == 1 ]] && echo "yes, LUKS2. a forgotten passphrase = no data" || echo no )"
  fi
  echo "  boot      $INIT, kernel $KERNEL$( [[ $KERNEL == own ]] || echo " $KVER"), $LOADER"
  echo "  build     $JOBS processes${CFLAGS_:+, $CFLAGS_}, tests: $( [[ $TESTS == 1 ]] && echo yes || echo no )"
  echo "  packages  ${PACKAGES:-none}"
  echo "  services  ${SERVICES:-none}"
}
save_config() {
  local k
  ( umask 077; for k in $CONF_KEYS; do printf '%s=%s\n' "$k" "${!k}"; done > "$CONF.new" ); mv "$CONF.new" "$CONF"
  if [[ -n ${KFRAG:-} && -f $KFRAG ]]; then cp "$KFRAG" "$TOP/kernel.config"; fi      # the live system forgets it after a reboot
}
load_config() {   # read as text, never executed
  local k v
  while IFS='=' read -r k v; do
    if [[ " $CONF_KEYS " == *" $k "* ]]; then printf -v "$k" '%s' "$v"; fi
  done < "$CONF"
}

# ---------- disk ----------
part() { [[ $1 == *[0-9] ]] && echo "${1}p$2" || echo "$1$2"; }      # nvme0n1 -> nvme0n1p2, sda -> sda2

# why a disk must not be erased (empty = it may)
disk_problem() {
  local d=$1 type used holders size
  [[ -b $d ]] || { echo "no such disk"; return; }
  type=$(lsblk -dnro TYPE "$d")
  [[ $type == disk || ( $type == loop && ${PMO_FAKE_LIVE:-} == 1 ) ]] || { echo "this is a $type, not a whole disk"; return; }
  used=$(lsblk -nro MOUNTPOINTS "$d" | sed 's/\\x0a/\n/g' | grep -v '^$' | grep -vxF '[SWAP]' | sort -u | tr '\n' ' ' || true)
  [[ -z $used ]] || { echo "in use: $used"; return; }
  holders=$(lsblk -nro TYPE "$d" | grep -vE '^(disk|part|loop)$' | sort -u | tr '\n' ' ' || true)
  [[ -z $holders ]] || { echo "has open $holders(close it or reboot the live USB)"; return; }
  [[ $(lsblk -dnro RO "$d") == 0 ]] || { echo "read-only"; return; }
  [[ $(lsblk -dnro TRAN "$d") != usb ]] || { echo "USB drive"; return; }
  size=$(blockdev --getsize64 "$d")
  (( size >= 40 * 1000 ** 3 || ${PMO_FAKE_LIVE:-0} == 1 )) || echo "smaller than 40 GB"
}

need_cryptsetup() {
  command -v cryptsetup >/dev/null && return
  say "installing cryptsetup into the live session"
  if command -v apt-get >/dev/null; then apt-get install -y -q cryptsetup-bin >/dev/null 2>&1 || true
  elif command -v pacman >/dev/null; then pacman -S --noconfirm --needed cryptsetup >/dev/null 2>&1 || true; fi
  command -v cryptsetup >/dev/null || die "no cryptsetup in this live system, install it and start again. nothing was changed"
}
CRYPTDEV=/dev/mapper/pmo-root
# an encrypted disk after a reboot of the live system
open_crypt() {   # <partition>
  local i
  need_cryptsetup
  if [[ -b $CRYPTDEV ]]; then return; fi
  [[ -t 0 || ${PMO_FAKE_LIVE:-} == 1 ]] || die "$1 is encrypted, run it in a terminal"
  for i in 1 2 3; do
    read -r -s -p "passphrase of $1: " PASSPHRASE || die "no passphrase"; echo
    if printf %s "$PASSPHRASE" | cryptsetup open --key-file - "$1" "${CRYPTDEV##*/}"; then PASSPHRASE=""; return; fi
  done
  die "wrong passphrase"
}
# the partition the system lives on: the same device, or the one under the encryption
part_of_root() {
  if [[ $ROOTDEV == /dev/mapper/* ]]; then lsblk -nrpso NAME,TYPE "$ROOTDEV" | awk '$2 == "part" {print $1; exit}'; else echo "$ROOTDEV"; fi
}

# what is on a partition with PMO Linux: "installed", "unfinished" or "encrypted"
old_state() {
  local t m s=unfinished
  t=$(blkid -p -o value -s TYPE "$1" || true)
  if [[ $t == crypto_LUKS ]]; then echo "encrypted"; return; fi
  m=$(mktemp -d); if [[ $t == btrfs ]]; then mount -t btrfs -o ro,subvol=@ "$1" "$m" 2>/dev/null || true; else mount -o ro "$1" "$m" 2>/dev/null || true; fi
  if [[ -e $m/var/lib/pmo-bootstrap/done/f-packages || -n $(ls "$m"/var/lib/pmo-bootstrap/done/d-* 2>/dev/null) ]]; then s=installed; fi
  umount "$m" 2>/dev/null || true; rmdir "$m" 2>/dev/null || true
  echo "$s"
}
# <partitions with PMO Linux>: sets OLD to continue or erase
ask_old() {
  local p what="" st=""
  OLD=continue
  [[ $CMD == build && ( -t 0 || ${PMO_FAKE_LIVE:-} == 1 ) ]] || return 0
  for p in $1; do st=$(old_state "$p"); what+="$p ($(lsblk -dnro SIZE "$p"), $st) "; done
  pick_ui; section "PMO Linux is already here"
  if [[ $(wc -w <<< "$1") != 1 ]]; then HELP[continue]="impossible, there are several. the installer stops"
  elif [[ $st == installed ]]; then HELP[continue]="keep the system, only finish what is missing"
  else HELP[continue]="go on from the place where it stopped"; fi
  HELP[erase]="delete it with all the files and install from the beginning"
  ask OLD "found: ${what% }. what to do with it" continue 'continue|erase' "continue or erase"
  if [[ $UI != text ]]; then clear; fi
}
# lets go of the old system: its swap and the open encrypted partition. nothing is erased here
release_old() {
  local s
  while read -r s; do swapoff "$s" 2>/dev/null || true; done < <(blkid -c /dev/null -t LABEL=PMO-SWAP -o device || true)
  if [[ -b $CRYPTDEV ]]; then
    while read -r s; do if [[ $s == */swap/swapfile ]]; then swapoff "$s" 2>/dev/null || true; fi; done < <(awk 'NR > 1 {print $1}' /proc/swaps)
    need_cryptsetup; cryptsetup close "${CRYPTDEV##*/}" || die "the old encrypted system is in use. reboot the live USB and start again"
  fi
}

choose_and_erase() {
  local d bad answer
  is_live || die "not a live session. boot from the Linux Mint USB first: a running system can't erase its own disk"
  [[ -t 0 || ${PMO_FAKE_LIVE:-} == 1 ]] || die "run it in a terminal"
  local -a menu=()
  section "Disk"
  if [[ $UI == text ]]; then echo "disks:"; fi
  while read -r d; do
    bad=$(disk_problem "$d")
    if [[ $UI == text ]]; then printf '  %-14s %-8s %-26s %s\n' "$d" "$(lsblk -dnro SIZE "$d")" "$(lsblk -dno MODEL "$d")" "${bad:+[not available: $bad]}"
    elif [[ -z $bad ]]; then menu+=("$d" "$(lsblk -dnro SIZE "$d") $(lsblk -dno MODEL "$d")"); fi
  done < <(lsblk -dnpro NAME,TYPE | awk -v t="${PMO_FAKE_LIVE:-0}" '$2 == "disk" || (t == 1 && $2 == "loop") {print $1}' | grep -v zram)
  if [[ $UI == text ]]; then echo; read -r -p "which disk becomes PMO Linux (full name, for example /dev/nvme0n1): " d
  else
    (( ${#menu[@]} )) || die "no disk to install to: it must be free, not USB and at least 40 GB"
    d=$(win --menu "This disk will be ERASED COMPLETELY" 16 76 7 "${menu[@]}") || { clear; die "left, nothing was changed"; }
    clear
  fi
  bad=$(disk_problem "$d"); [[ -z $bad ]] || die "$d: $bad"
  layout_problem "$d"
  if [[ $CRYPT == 1 ]]; then need_cryptsetup; fi
  need_mkfs
  echo; printf '\e[1;31mEVERYTHING on %s will be erased:\e[0m\n' "$d"
  lsblk -o NAME,SIZE,FSTYPE,LABEL,MODEL "$d"
  echo "there is no way back."
  read -r -p "to erase it type: ERASE ${d#/dev/}   > " answer
  [[ $answer == "ERASE ${d#/dev/}" ]] || die "not confirmed, nothing was changed"
  bad=$(disk_problem "$d"); [[ -z $bad ]] || die "$d: $bad"
  # a live system likes to switch on any swap it sees. a swap that an interrupted run of this script
  # switched on is not seen by lsblk and swapoff -a (another mount namespace), only by its name
  lsblk -nrpo NAME "$d" | while read -r p; do swapoff "$p" 2>/dev/null || true; done
  lsblk -nrpo NAME "$d" | tac | while read -r p; do wipefs -afq "$p"; done
  partition_disk "$d"
  say "$d is ready"
}
settle_parts() {
  for _ in 1 2 3 4 5 6; do [[ -b $(part "$1" 2) ]] && return; sleep 0.5; done
  partx -a "$1" 2>/dev/null || true; sleep 0.5
  [[ -b $(part "$1" 2) ]] || die "the kernel doesn't see partitions of $1"
}
layout_problem() {
  local mb; mb=$(( $(blockdev --getsize64 "$1") / 1048576 ))
  (( mb >= ESP_MB + SWAP_GB * 1024 + (ROOT_GB == 0 ? 28 : ROOT_GB) * 1024 + 4 )) \
    || die "$1 has only $((mb / 1024)) GB, that's not enough for these sizes. nothing was changed, start again"
}
# 1 = boot (ESP), 2 = system, 3 = swap. the system gets 64 MB less than its partition:
# room for a LUKS2 header later. with encryption swap is a file inside, so there is no partition 3
# tools that the live system may lack
need_mkfs() {
  local p=""
  command -v "mkfs.$FS" >/dev/null && return
  case $FS in xfs) p=xfsprogs ;; f2fs) p=f2fs-tools ;; ext4) p=e2fsprogs ;; *) p=btrfs-progs ;; esac
  say "installing $p into the live session"
  if command -v apt-get >/dev/null; then apt-get install -y -q $p >/dev/null 2>&1 || true
  elif command -v pacman >/dev/null; then pacman -S --noconfirm --needed $p >/dev/null 2>&1 || true; fi
  command -v "mkfs.$FS" >/dev/null || die "no mkfs.$FS in this live system, install $p and start again. nothing was changed"
}
make_fs() {   # <device> [size in bytes, only for btrfs]
  case $FS in
    btrfs) mkfs.btrfs -q -f -L PMO-ROOT ${2:+-b "$2"} "$1" ;;
    ext4)  mkfs.ext4 -q -F -L PMO-ROOT "$1" ;;
    xfs)   mkfs.xfs -q -f -L PMO-ROOT "$1" ;;
    f2fs)  mkfs.f2fs -q -f -l PMO-ROOT -O extra_attr,inode_checksum,sb_checksum "$1" >/dev/null ;;
  esac
}
partition_disk() {
  local d=$1 mb root size swap=$SWAP_GB
  if [[ $CRYPT == 1 ]]; then swap=0; fi
  mb=$(( $(blockdev --getsize64 "$d") / 1048576 ))
  root=$(( ROOT_GB == 0 ? mb - ESP_MB - swap * 1024 - 4 : ROOT_GB * 1024 ))
  { echo "label: gpt"
    echo "size=${ESP_MB}MiB, type=U, name=\"PMO-ESP\""
    echo "size=${root}MiB, type=L, name=\"PMO-ROOT\""
    if [[ $swap != 0 ]]; then echo "size=${swap}GiB, type=S, name=\"PMO-SWAP\""; fi
  } | sfdisk -q --wipe always "$d"
  udevadm settle 2>/dev/null || true
  settle_parts "$d"
  size=$(blockdev --getsize64 "$(part "$d" 2)")
  mkfs.vfat -F32 -n PMO-ESP "$(part "$d" 1)" >/dev/null
  if [[ $swap != 0 ]]; then mkswap -q -L PMO-SWAP "$(part "$d" 3)"; fi
  # the system partition last: its label means "this disk is ready"
  ROOTDEV=$(part "$d" 2)
  if [[ $CRYPT == 1 ]]; then
    [[ -n $PASSPHRASE ]] || die "no passphrase for the encryption"
    [[ ! -b $CRYPTDEV ]] || die "$CRYPTDEV is in use: cryptsetup close ${CRYPTDEV##*/}"
    say "encrypting"
    printf %s "$PASSPHRASE" | cryptsetup luksFormat -q --type luks2 --label PMO-CRYPT --key-file - "$ROOTDEV"
    # discards: an SSD stays fast. someone with the disk in hands can see which blocks are free, not what is in the others
    printf %s "$PASSPHRASE" | cryptsetup open --allow-discards --persistent --key-file - "$ROOTDEV" "${CRYPTDEV##*/}"
    PASSPHRASE="" ROOTDEV=$CRYPTDEV
    make_fs "$ROOTDEV"
  else make_fs "$ROOTDEV" $(( (size / 1048576 - 64) * 1048576 )); fi
}

# ---------- image file instead of a disk (IMG=...) ----------
attach_image() {
  local free
  if [[ ! -e $IMG ]]; then
    [[ $CMD == build ]] || die "$IMG doesn't exist"
    free=$(df --output=avail -BG "$(dirname "$IMG")" | tail -1 | tr -dc 0-9)
    (( free >= 35 )) || die "only ${free}G free near $IMG, 35G are needed"
    truncate -s "$SIZE" "$IMG.part"
    mv "$IMG.part" "$IMG"; chown "${SUDO_USER:-root}:" "$IMG"
  fi
  LOOP=$(losetup -j "$IMG" | head -1 | cut -d: -f1)      # never attach one image twice
  if [[ -z $LOOP ]]; then LOOP=$(losetup -fP --show "$IMG"); fi
  if [[ $(blkid -p -o value -s PTTYPE "$LOOP" || true) != gpt ]]; then
    questions 1; layout_problem "$LOOP"; if [[ $CRYPT == 1 ]]; then need_cryptsetup; fi; need_mkfs; partition_disk "$LOOP"
  else
    settle_parts "$LOOP"; ROOTDEV=${LOOP}p2
    if [[ $(blkid -p -o value -s TYPE "$ROOTDEV") == crypto_LUKS ]]; then open_crypt "$ROOTDEV"; ROOTDEV=$CRYPTDEV; fi
  fi
}

LOOP=""
attach() {
  local n opts c
  if [[ -n $IMG ]]; then attach_image
  else
    ROOTDEV=$(blkid -c /dev/null -t LABEL=PMO-ROOT -o device || true)
    c=$(blkid -c /dev/null -t LABEL=PMO-CRYPT -o device || true)
    if [[ -n $ROOTDEV$c ]]; then
      # an open encrypted system shows up twice, as the partition and as what is inside
      ask_old "$(grep -vx "${CRYPTDEV}" <<< "$ROOTDEV"$'\n'"$c" | grep . | sort -u | tr '\n' ' ')"
      if [[ $OLD == erase ]]; then release_old; ROOTDEV="" c=""; fi
    fi
    n=$(grep -c . <<< "$ROOTDEV" || true)
    (( n <= 1 )) || die "several PMO-ROOT partitions: $(tr '\n' ' ' <<< "$ROOTDEV")"
    if [[ -z $ROOTDEV && -n $c ]]; then
      [[ $c != *$'\n'* ]] || die "several PMO-CRYPT partitions: ${c//$'\n'/ }"
      open_crypt "$c"; ROOTDEV=$CRYPTDEV
      # stopped right between the encryption and the file system
      if [[ -z $(blkid -p -o value -s TYPE "$ROOTDEV" || true) ]]; then
        warn "the file system wasn't made yet. it is going to be $FS"; need_mkfs; make_fs "$ROOTDEV"
      fi
    fi
    if [[ -z $ROOTDEV ]]; then
      [[ $CMD == build ]] || die "no PMO-ROOT partition found, run pmo-install first"
      questions 1
      choose_and_erase
    else say "found PMO-ROOT on $ROOTDEV, continuing there (nothing is erased)"; fi
  fi
  mkdir -p "$TOP" "$LFS"
  FS=$(blkid -p -o value -s TYPE "$ROOTDEV")
  case $FS in btrfs|ext4|xfs|f2fs) ;; *) die "$ROOTDEV: file system '$FS' is not supported" ;; esac
  mount -t "$FS" "$ROOTDEV" "$TOP"
  # only btrfs has a place outside of the system. elsewhere the settings live in the directory of the installer
  if [[ $FS != btrfs ]]; then
    ( umask 022; mkdir -p "$TOP/var/lib/pmo-bootstrap" ); CONF=$TOP/var/lib/pmo-bootstrap/bootstrap.conf
  fi
  if [[ -n $USER_ ]]; then save_config                     # just answered
  elif [[ -f $CONF ]]; then
    load_config
    # a disk prepared before these questions existed
    if [[ $CMD == build && -z $LOADER ]]; then pick_ui; MODE=quick; system_questions; save_config; fi
  elif [[ $CMD == build ]]; then questions 0; save_config   # a disk prepared by an older version
  fi
  if [[ $FS == btrfs && ! -d $TOP/@ ]]; then
    btrfs -q subvolume create "$TOP/@"
    if [[ $SPLIT_HOME == 1 ]]; then btrfs -q subvolume create "$TOP/@home"; fi
  fi
  opts=noatime; if [[ $COMPRESS == 1 ]]; then opts+=,compress=zstd:1; fi
  if [[ $FS == btrfs ]]; then mount -t btrfs -o "subvol=@,$opts" "$ROOTDEV" "$LFS"; else mount --bind "$TOP" "$LFS"; fi
  if [[ $FS == btrfs && -d $TOP/@home ]]; then mkdir -p "$LFS/home"; mount -t btrfs -o "subvol=@home,$opts" "$ROOTDEV" "$LFS/home"; fi
  # the swap of an encrypted disk: a file in its own subvolume, so that snapshots don't touch it
  if [[ $CRYPT == 1 && ${SWAP_GB:-0} != 0 && ! -s $LFS/swap/swapfile ]]; then
    if [[ ! -d $LFS/swap ]]; then if [[ $FS == btrfs ]]; then btrfs -q subvolume create "$LFS/swap"; else mkdir "$LFS/swap"; fi; fi
    chmod 700 "$LFS/swap"; rm -f "$LFS/swap/swapfile"
    if [[ $FS != btrfs ]]; then
      ( umask 077; dd if=/dev/zero of="$LFS/swap/swapfile" bs=1M count=$(( SWAP_GB * 1024 )) status=none ); mkswap -q "$LFS/swap/swapfile"
    elif ! btrfs filesystem mkswapfile --size "${SWAP_GB}g" "$LFS/swap/swapfile" >/dev/null 2>&1; then
      rm -f "$LFS/swap/swapfile"; touch "$LFS/swap/swapfile"; chattr +C "$LFS/swap/swapfile"; chmod 600 "$LFS/swap/swapfile"
      fallocate -l "${SWAP_GB}G" "$LFS/swap/swapfile"; mkswap -q "$LFS/swap/swapfile"
    fi
  fi
  if [[ $CMD == build && -z $IMG && -z ${PMO_FAKE_LIVE:-} && -s $LFS/swap/swapfile ]]; then swapon "$LFS/swap/swapfile" 2>/dev/null || true; fi
  # swap helps gcc on small RAM, a live session keeps its own files in RAM too
  if [[ $CMD == build && -z $IMG && -z ${PMO_FAKE_LIVE:-} && -n $(blkid -t LABEL=PMO-SWAP -o device || true) ]]; then
    swapon -L PMO-SWAP 2>/dev/null || true
  fi
  if [[ -n $LOOP ]]; then losetup -d "$LOOP" 2>/dev/null || true; fi      # really detached after the last unmount
  chown root:root "$LFS"; chmod 755 "$LFS"
  # a copy on the disk: after a reboot the live session is empty again
  if [[ $CMD == build && $HERE != "$LFS"/* ]]; then
    rm -rf "$LFS/opt/pmo-src"; mkdir -p "$LFS/opt"; cp -r "$REPO" "$LFS/opt/pmo-src"; chown -R root:root "$LFS/opt/pmo-src"
  fi
  STATE=$LFS/var/lib/pmo-bootstrap
}
snapshot() {
  [[ $FS == btrfs ]] || return 0
  [[ -d $TOP/@$1 ]] || btrfs -q subvolume snapshot -r $TOP/@ "$TOP/@$1"
}

# ---------- sources ----------
get_sources() {
  local url f md5 bad=()
  mkdir -p "$LFS/sources"; chmod a+wt "$LFS/sources"
  while read -r url; do
    [[ -n $url ]] || continue
    f=$LFS/sources/${url##*/}
    md5=$(awk -v f="${url##*/}" '$2 == f {print $1}' "$HERE/md5sums")
    [[ -f $f && $(md5sum < "$f" | cut -d' ' -f1) == "$md5" ]] && continue
    say "downloading ${url##*/}"
    for u in "$url" "${url/ftpmirror.gnu.org/ftp.gnu.org/gnu}"; do
      rm -f "$f"
      curl -fL -# --retry 3 --connect-timeout 30 -o "$f" "$u" || true
      [[ -f $f && $(md5sum < "$f" | cut -d' ' -f1) == "$md5" ]] && continue 2
    done
    rm -f "$f"; bad+=("$url")
  done < "$HERE/wget-list-openrc"
  # the list above is only for the temporary tools of chapters 5-7. the packages of the system
  # come by their recipes: there is no curl inside until the very end
  say "sources of the packages"
  if ! PMO_RECIPES=$REPO PMO_CACHE=$LFS/sources PMO_ROOT=$LFS bash "$REPO/src/pmo" fetch $(grep -vx grub "$REPO/ORDER") < /dev/null; then
    bad+=("sources of the packages, see above")
  fi
  if (( ${#bad[@]} )); then
    warn "not downloaded (or wrong checksum):"; printf '  %s\n' "${bad[@]}" >&2
    die "start the script again. if it keeps failing, the server may be down, try later"
  fi
}

# ---------- steps with stamps ----------
is_done() { [[ -e $STATE/done/$1 ]]; }
mark()    { mkdir -p "$STATE/done"; : > "$STATE/done/$1"; }
fail() {
  local log=$1
  echo; tail -n 25 "$log" | sed 's/^/    /'
  cp "$log" "$OWNER_HOME/pmo-fail.log"; chown "${SUDO_USER:-root}:" "$OWNER_HOME/pmo-fail.log"
  die "$2 failed. full log: $OWNER_HOME/pmo-fail.log. after fixing just start the script again"
}
timed() { printf '%dm%02ds' $(( $1 / 60 )) $(( $1 % 60 )); }

# the wrapper around a book step: unpack, step in, run, clean up
make_step() {   # <step file> <sources dir>
  local tb; tb=$(sed -n 's/^# source: //p' "$1")
  cat <<EOF
set -eo pipefail; set +h; umask 022
cd "$2"
dir=\$(tar -tf "$tb" | sed -n '1{s|^\./||;s|/.*||;p}')
[ -n "\$dir" ]; rm -rf "./\$dir"
tar --no-same-owner -xf "$tb"
cd "\$dir"
$(cat "$1")
cd "$2"; rm -rf "./\$dir"
EOF
}

cross_tools() {
  local s name log t0
  # chapter 4: layout and the lfs user
  mkdir -p "$LFS"/{etc,var/lib,lib64,tools} "$LFS"/usr/{bin,lib,sbin} "$STATE/log"
  for s in bin lib sbin; do [[ -L $LFS/$s ]] || ln -s "usr/$s" "$LFS/$s"; done
  getent group lfs >/dev/null || groupadd -g 5555 lfs
  id lfs >/dev/null 2>&1 || useradd -u 5555 -s /bin/bash -g lfs -m -k /dev/null lfs
  local home; home=$(getent passwd lfs | cut -d: -f6)
  # on every start, so a continued build gets it too. $STATE in var/lib stays root's
  chown lfs "$LFS"/{usr{,/*},var,var/lib,etc,tools,lib64}
  for s in usr usr/bin usr/lib usr/sbin var var/lib etc tools lib64; do
    runuser -u lfs -- test -w "$LFS/$s" || die "user lfs can't write to $LFS/$s"
  done
  # the book needs yacc to be bison. a private wrapper, the host's yacc stays as it is
  mkdir -p "$home/hostbin"; printf '#!/bin/sh\nexec bison -y "$@"\n' > "$home/hostbin/yacc"; chmod 755 "$home/hostbin/yacc"
  for s in "$HERE"/bootstrap/steps/[56]-*.sh; do
    name=$(basename "$s" .sh); is_done "$name" && continue
    log=$STATE/log/$name.log; t0=$SECONDS
    say "$name"
    make_step "$s" "$LFS/sources" > "$home/step.sh"; chmod 644 "$home/step.sh"
    runuser -u lfs -- env -i HOME="$home" TERM="${TERM:-linux}" LFS=$LFS LC_ALL=POSIX LFS_TGT=$LFS_TGT \
      PATH="$LFS/tools/bin:$home/hostbin:/usr/bin" CONFIG_SITE=$LFS/usr/share/config.site \
      MAKEFLAGS="-j$JOBS" bash "$home/step.sh" < /dev/null > "$log" 2>&1 || fail "$log" "$name"
    if [[ $name == 5-*-glibc ]]; then
      # the book's sanity check: programs must ask for /lib64/..., not for $LFS/...
      runuser -u lfs -- env PATH="$LFS/tools/bin:/usr/bin" bash -c \
        "cd ~ && echo 'int main(){}' | $LFS_TGT-gcc -x c - -o t.out && $LFS_TGT-readelf -l t.out | grep -q 'interpreter: /lib64/ld-linux-x86-64.so.2' && rm t.out" \
        >> "$log" 2>&1 || fail "$log" "cross compiler check"
    fi
    mark "$name"; say "$name ok, $(timed $((SECONDS - t0)))"
  done
}

kernfs() {
  mkdir -p "$LFS"/{dev,proc,sys,run}
  mount --bind /dev "$LFS/dev"
  mount -t devpts devpts -o gid=5,mode=0620 "$LFS/dev/pts"
  mount -t proc proc "$LFS/proc"
  mount -t sysfs sysfs "$LFS/sys"
  mount -t tmpfs tmpfs "$LFS/run"
  if [[ -h $LFS/dev/shm ]]; then install -d -m 1777 "$LFS$(realpath /dev/shm)"
  else mount -t tmpfs -o nosuid,nodev tmpfs "$LFS/dev/shm"; fi
}
in_chroot() {
  chroot "$LFS" /usr/bin/env -i HOME=/root TERM="${TERM:-linux}" PS1='(pmo) \u:\w\$ ' \
    PATH=/usr/bin:/usr/sbin MAKEFLAGS="-j$JOBS" TESTSUITEFLAGS="-j$JOBS" \
    PMO_CACHE=/sources PMO_JOBS="$JOBS" PMO_TEST="${RUN_TESTS:-0}" PMO_TZ="$TZ_" "$@"
}

chroot_tools() {
  local s name log t0
  if ! is_done chown-root; then
    chown --from lfs -R root:root "$LFS"/{usr,var,etc,tools,lib64}
    chown root:root "$LFS"/{usr,var,var/lib,etc,lib64}
    chown -R root:root "$LFS/sources"
    s=$(find "$LFS"/{usr,var,etc,tools,lib64} -xdev \( -user lfs -o -group lfs \) -print -quit)
    [[ -z $s ]] || die "still owned by lfs: $s"
    mark chown-root
  fi
  kernfs
  mkdir -p "$STATE/log"
  if ! is_done 7-files; then
    say "7-files"
    { echo "set -e; umask 022"; cat "$HERE/bootstrap/chroot-files.sh"; } > "$STATE/step.sh"
    in_chroot /bin/bash +h /var/lib/pmo-bootstrap/step.sh > "$STATE/log/7-files.log" 2>&1 || fail "$STATE/log/7-files.log" 7-files
    mark 7-files
  fi
  for s in "$HERE"/bootstrap/steps/7-*.sh; do
    name=$(basename "$s" .sh); is_done "$name" && continue
    log=$STATE/log/$name.log; t0=$SECONDS
    say "$name"
    make_step "$s" /sources > "$STATE/step.sh"
    in_chroot /bin/bash /var/lib/pmo-bootstrap/step.sh < /dev/null > "$log" 2>&1 || fail "$log" "$name"
    mark "$name"; say "$name ok, $(timed $((SECONDS - t0)))"
  done
  if ! is_done 7-cleanup; then
    rm -rf "$LFS"/usr/share/{info,man,doc}/* "$LFS/tools"
    find "$LFS"/usr/{lib,libexec} -name '*.la' -delete
    mark 7-cleanup
    sync; snapshot temptools
    say "temporary tools are ready"
  fi
}

base_system() {
  local p log t0 total n=0
  tar -xzOf "$(ls "$REPO"/files/pmo-[0-9]*.tar.gz | sort -V | tail -1)" --wildcards "*/pmo" > "$LFS/usr/bin/pmo.new"; chmod 755 "$LFS/usr/bin/pmo.new"; mv "$LFS/usr/bin/pmo.new" "$LFS/usr/bin/pmo"
  # refreshed on every start: a newer archive brings fixed recipes
  mkdir -p "$LFS/var/db/pmo/recipes"; cp -r "$REPO/." "$LFS/var/db/pmo/recipes/"
  chown -R root:root "$LFS/var/db/pmo"
  total=$(grep -vcx grub "$REPO/ORDER")
  while read -r p; do
    [[ $p == grub ]] && continue          # PMO Linux boots with limine
    n=$((n + 1)); log=$STATE/log/8-$p.log
    if ! is_done "8-$p"; then
      t0=$SECONDS; say "[$n/$total] pmo install $p"
      if [[ ! -d $LFS/var/lib/pmo/installed/$p ]]; then
        RUN_TESTS=0; if [[ $TESTS == 1 && " glibc binutils gcc " == *" $p "* ]]; then RUN_TESTS=1; fi
        if ! in_chroot /usr/bin/env PMO_TAKE=1 PMO_PACK=1 /usr/bin/pmo -y install "$p" < /dev/null > "$log" 2>&1; then
          cat "$LFS/var/log/pmo/$p"-*.log >> "$log" 2>/dev/null || true
          fail "$log" "$p"
        fi
        grep -E '^!!!' "$log" | grep -vE 'core system|make a backup' || true
      fi
      if [[ -f $HERE/bootstrap/after/$p.sh ]]; then
        { echo "set -eo pipefail; set +h; umask 022"; cat "$HERE/bootstrap/after/$p.sh"; } > "$STATE/step.sh"
        in_chroot /bin/bash /var/lib/pmo-bootstrap/step.sh < /dev/null > "$log.after" 2>&1 || fail "$log.after" "setup of $p"
      fi
      mark "8-$p"; say "[$n/$total] $p ok, $(timed $((SECONDS - t0)))"
    fi
  done < "$REPO/ORDER"
  if ! is_done 8-cleanup; then
    find "$LFS"/usr/lib "$LFS"/usr/libexec -name '*.la' -delete
    find "$LFS/usr" -depth -name "$LFS_TGT*" -exec rm -rf {} +
    in_chroot /usr/sbin/userdel -r tester >/dev/null 2>&1 || true
    mark 8-cleanup
    sync; snapshot base
  fi
}

# chapters 9-10: the answers, services and fstab
configure_system() {
  local f=$LFS/etc opts=noatime uuid pd esp swap fsck=0 log=$STATE/log/9-config.log t
  if is_done 9-config; then return; fi
  say "9-config: name, users, language, services, fstab"
  if ! is_done 9-services; then
    { echo "set -eo pipefail; umask 022"; cat "$HERE/bootstrap/config/services.sh"; } > "$STATE/step.sh"
    in_chroot /bin/bash /var/lib/pmo-bootstrap/step.sh < /dev/null > "$log" 2>&1 || fail "$log" services
    mark 9-services
  fi
  echo "$HOSTNAME_" > "$f/hostname"
  printf '127.0.0.1 localhost\n127.0.1.1 %s\n::1       localhost ip6-localhost ip6-loopback\nff02::1   ip6-allnodes\nff02::2   ip6-allrouters\n' "$HOSTNAME_" > "$f/hosts"
  ln -sfn "/usr/share/zoneinfo/$TZ_" "$f/localtime"
  cat > "$f/profile" <<EOF
# Begin /etc/profile

for i in \$(locale); do
  unset \${i%=*}
done

if [[ "\$TERM" = linux ]]; then
  export LANG=C.UTF-8
else
  export LANG=$LANG_
fi

# /usr/sbin for everyone: doas looks for commands in the PATH of the user
export PATH=/usr/bin:/usr/sbin
if [ -n "\$PS1" ]; then PS1='\\u@\\h:\\w\\\$ '; fi

for i in /etc/profile.d/*.sh; do
  [ -r "\$i" ] && . "\$i"
done
unset i

# End /etc/profile
EOF
  # keyboard and font: only if kbd really has them, otherwise login could get strange
  if [[ -n $(find "$LFS/usr/share/keymaps" -name "$KEYMAP_.map*" 2>/dev/null | head -1) ]]; then
    sed -i "s/^keymap=.*/keymap=\"$KEYMAP_\"/" "$f/conf.d/keymaps"
  else warn "kbd has no keymap $KEYMAP_, the console keyboard stays us"; fi
  if [[ -n $FONT_ ]]; then
    if [[ -n $(find "$LFS/usr/share/consolefonts" -name "$FONT_.psf*" 2>/dev/null | head -1) ]]; then
      sed -i "s/^consolefont=.*/consolefont=\"$FONT_\"/" "$f/conf.d/consolefont"
      in_chroot /usr/bin/rc-update add consolefont boot >> "$log" 2>&1 || fail "$log" consolefont
    else warn "kbd has no font $FONT_, the default one stays"; fi
  fi
  # fstab by UUID: names like nvme0n1p2 may change
  if [[ $FS == btrfs ]]; then opts="subvol=@,$opts"; if [[ $COMPRESS == 1 ]]; then opts+=,compress=zstd:1; fi; fi
  if [[ $FS == ext4 ]]; then fsck=1; fi
  uuid=$(blkid -p -o value -s UUID "$ROOTDEV")
  pd=$(part_of_root); esp=$(blkid -p -o value -s UUID "${pd%2}1"); swap=$(blkid -p -o value -s UUID "${pd%2}3" 2>/dev/null || true)
  [[ -n $uuid && -n $esp ]] || die "can't read partition UUIDs"
  { echo "# file system  mount-point  type  options  dump  fsck"
    echo "UUID=$uuid  /      $FS  $opts  0  $fsck"
    if [[ $FS == btrfs && -d $TOP/@home ]]; then echo "UUID=$uuid  /home  btrfs  ${opts/subvol=@/subvol=@home}  0  0"; fi
    echo "UUID=$esp  /boot  vfat  noatime,umask=0077  0  2"
    if [[ -n $swap ]]; then echo "UUID=$swap  swap   swap   pri=1  0  0"
    elif [[ -s $LFS/swap/swapfile ]]; then echo "/swap/swapfile  swap  swap  pri=1  0  0"; fi
  } > "$f/fstab"
  # without /etc/shadow the hashes would land in the world-readable /etc/passwd
  [[ -f $f/shadow ]] || die "/etc/shadow is missing: the setup of shadow didn't run"
  # users. hashes go through stdin, so they are not visible in the process list
  if [[ -n $ROOT_HASH ]]; then
    in_chroot /usr/sbin/chpasswd -e <<< "root:$ROOT_HASH" >> "$log" 2>&1 || fail "$log" "root password"
  fi
  # a clean login screen: no "No mail.", no computer name before "login:"
  sed -i 's/^MAIL_CHECK_ENAB.*/MAIL_CHECK_ENAB\t\tno/' "$f/login.defs"
  sed -i 's/^#*agetty_options=.*/agetty_options="--nohostname"/' "$f/conf.d/agetty"
  # no logind here, so the login shell makes the directory wayland programs need
  mkdir -p "$f/skel"
  cat > "$f/skel/.bash_profile" << "EOF"
export XDG_RUNTIME_DIR=/tmp/run-$(id -u)
mkdir -p -m 700 "$XDG_RUNTIME_DIR"
EOF
  if ! grep -q "^$USER_:" "$f/passwd"; then
    in_chroot /usr/sbin/useradd -m -s /bin/bash -G "$GROUPS_" "$USER_" < /dev/null >> "$log" 2>&1 || fail "$log" "user $USER_"
  fi
  if [[ -n $USER_HASH ]]; then
    in_chroot /usr/sbin/chpasswd -e <<< "$USER_:$USER_HASH" >> "$log" 2>&1 || fail "$log" "password of $USER_"
  fi
  mark 9-config
  ROOT_HASH="" USER_HASH=""; save_config
  say "9-config ok"
}

# ---------- what makes it boot ----------
EXTRAS="ca-certificates curl pmo pmo-release limine btrfs-progs dosfstools dhcpcd wpa-supplicant git pmo-install"
mount_boot() {
  mkdir -p "$LFS/boot"
  local pd; pd=$(part_of_root)
  if ! mountpoint -q "$LFS/boot"; then mount "${pd%2}1" "$LFS/boot"; fi
}
more_packages() {
  local log=$STATE/log/a-packages.log t0=$SECONDS p l
  if is_done a-packages; then return; fi
  if [[ $CRYPT == 1 ]]; then EXTRAS+=" cryptsetup"; fi
  case $FS in xfs) EXTRAS+=" xfsprogs" ;; f2fs) EXTRAS+=" f2fs-tools" ;; esac
  say "packages: $EXTRAS"
  cp -L /etc/resolv.conf "$LFS/etc/resolv.conf"
  # the new system can't download anything before it has curl: these two are fetched from here
  for p in ca-certificates curl; do
    l=$(awk -F= '/^version=/ {v = $2} /^url=/ {u = substr($0, 5); gsub(/\$version/, v, u); print u; exit}' "$(find "$REPO" -name "$p.pmo" | head -1)")
    [[ -s $LFS/sources/${l##*/} ]] || curl -fL -# --retry 5 -o "$LFS/sources/${l##*/}" "$l"
  done
  for p in $EXTRAS; do
    if [[ ! -d $LFS/var/lib/pmo/installed/$p || $p == pmo ]]; then
      if ! in_chroot /usr/bin/env PMO_TAKE=1 PMO_PACK=1 PMO_BIN=1 /usr/bin/pmo -y install "$p" < /dev/null > "$log" 2>&1; then
        for l in $(sed -n 's/^!!! .* failed, log: //p' "$log"); do tail -n 60 "$LFS$l"; done > "$log.2" 2>&1 || true
        cat "$log.2" >> "$log"; fail "$log" "$p"
      fi
      say "$p ok"
    fi
  done
  # a git clone, so that pmo sync works
  if [[ ! -d $LFS/var/db/pmo/recipes/.git ]]; then
    rm -rf "${LFS:?}/var/db/pmo/clone"
    in_chroot /usr/bin/git clone -q https://github.com/bezdari-txt/pmo /var/db/pmo/clone >> "$log" 2>&1 || fail "$log" "git clone"
    rm -rf "${LFS:?}/var/db/pmo/recipes"; mv "$LFS/var/db/pmo/clone" "$LFS/var/db/pmo/recipes"
  fi
  { echo "# settings of pmo. variables of the same name with PMO_ in front win over this file"
    echo "JOBS=$JOBS"; echo "CFLAGS=$CFLAGS_"; } > "$LFS/etc/pmo.conf"
  mark a-packages; say "packages ok, $(timed $((SECONDS - t0)))"
}
kernel_org() {   # <directory url> <file>: into /sources, checked against the list from kernel.org
  local f=$LFS/sources/$2 sum
  sum=$(curl -fsSL --retry 3 "$1/sha256sums.asc" | awk -v f="$2" '$2 == f {print $1}')
  [[ $sum =~ ^[0-9a-f]{64}$ ]] || die "no checksum for $2 on kernel.org. is there internet, and does this version exist?"
  if [[ -f $f ]] && sha256sum --status -c <<< "$sum  $f"; then return 0; fi
  say "downloading $2"; rm -f "$f"
  curl -fL -# --retry 5 -o "$f" "$1/$2"
  sha256sum --status -c <<< "$sum  $f" || { rm -f "$f"; die "$2: wrong checksum, start again"; }
}
build_kernel() {
  local log=$STATE/log/b-kernel.log t0=$SECONDS d=/usr/src/linux-$KVER
  if is_done "b-kernel-$KVER"; then return; fi
  if [[ $KERNEL == own ]]; then
    cp "$HERE/kernel.config" "$LFS/usr/src/pmo-universal.config"; cp "$HERE/OWN-KERNEL" "$LFS/root/OWN-KERNEL"
    return
  fi
  kernel_org "https://cdn.kernel.org/pub/linux/kernel/v${KVER%%.*}.x" "linux-$KVER.tar.xz"
  if [[ ! -f $LFS$d/.pmo-unpacked ]]; then
    rm -rf "${LFS:?}$d"; tar -xf "$LFS/sources/linux-$KVER.tar.xz" -C "$LFS/usr/src"; touch "$LFS$d/.pmo-unpacked"
  fi
  if [[ -f $TOP/kernel.config ]]; then cp "$TOP/kernel.config" "$LFS$d/pmo.config"; else cp "$HERE/kernel.config" "$LFS$d/pmo.config"; fi
  if [[ ! -f $LFS$d/.pmo-config ]]; then
    in_chroot /bin/bash -ec "cd $d; make x86_64_defconfig; scripts/kconfig/merge_config.sh -m .config pmo.config; make olddefconfig" < /dev/null > "$log" 2>&1 || fail "$log" "kernel config"
    touch "$LFS$d/.pmo-config"
  fi
  say "kernel $KVER, this is long"
  in_chroot /bin/bash -ec "cd $d; make; make INSTALL_MOD_STRIP=1 modules_install; v=\$(make -s kernelrelease); cp arch/x86/boot/bzImage /boot/vmlinuz-\$v; cp .config /boot/config-\$v" \
    < /dev/null > "$log" 2>&1 || fail "$log" "kernel"
  rm -rf "${LFS:?}$d"
  mark "b-kernel-$KVER"; say "kernel ok, $(timed $((SECONDS - t0)))"
}
get_firmware() {
  local u=https://cdn.kernel.org/pub/linux/kernel/firmware f d=$LFS/sources/linux-firmware t0=$SECONDS
  if [[ $FIRMWARE == 0 ]] || is_done "c-firmware-$KVER"; then return; fi
  f=$(curl -fsSL --retry 3 $u/sha256sums.asc | awk '$2 ~ /^linux-firmware-20[0-9]+\.tar\.xz$/ {print $2}' | sort -V | tail -1)
  [[ -n $f ]] || die "no list of firmware on kernel.org, start again"
  kernel_org $u "$f"
  say "firmware for the drivers of this kernel"
  rm -rf "${LFS:?}/sources/linux-firmware"; mkdir -p "$d"; tar -xf "$LFS/sources/$f" -C "$d" --strip-components=1
  python3 "$HERE/firmware.py" "$d" "$LFS/usr/lib/modules" "$LFS/usr/lib/firmware"
  mkdir -p "$LFS/usr/share/licenses/linux-firmware"; cp -r "$d"/LICEN[CS]E* "$d/WHENCE" "$LFS/usr/share/licenses/linux-firmware/" 2>/dev/null || true
  rm -rf "${LFS:?}/sources/linux-firmware"
  mark "c-firmware-$KVER"; say "firmware ok, $(timed $((SECONDS - t0)))"
}
boot_loader() {
  local log=$STATE/log/d-loader.log pu v opts
  if [[ $LOADER == none || $KERNEL == own ]] || is_done "d-$LOADER-$KVER"; then return; fi
  say "boot loader: $LOADER"
  if [[ $LOADER == limine ]]; then
    in_chroot /usr/bin/env EXTRA="$EXTRA" /usr/sbin/pmo-boot < /dev/null > "$log" 2>&1 || fail "$log" limine
  else
    pu=$(blkid -p -o value -s PART_ENTRY_UUID "$ROOTDEV")
    opts="root=PARTUUID=$pu rootfstype=$FS$( [[ $FS != btrfs ]] || echo " rootflags=subvol=@" ) rootwait ro${EXTRA:+ $EXTRA}"
    v=$(cd "$LFS/boot"; ls vmlinuz-* | sort -V | tail -1)
    if [[ $LOADER == grub ]]; then
      grub-install --target=x86_64-efi --efi-directory="$LFS/boot" --boot-directory="$LFS/boot" --removable --no-nvram > "$log" 2>&1 || fail "$log" grub
      printf 'set timeout=5\nmenuentry "PMO Linux" {\n  linux /%s %s\n}\nmenuentry "PMO Linux rescue shell" {\n  linux /%s %s rw init=/bin/bash\n}\n' "$v" "$opts" "$v" "$opts" > "$LFS/boot/grub/grub.cfg"
    else
      efibootmgr --create --disk "/dev/$(lsblk -dnro PKNAME "$ROOTDEV")" --part 1 --label "PMO Linux" --loader "\\$v" --unicode "$opts" > "$log" 2>&1 || fail "$log" efistub
    fi
  fi
  mark "d-$LOADER-$KVER"
}

# detailed mode: the files that are worth a look before the first start
review_files() {
  local f yes
  if [[ $MODE != detailed ]] || is_done e-review; then return; fi
  if [[ ! -t 0 ]]; then warn "no terminal, /etc files are left as they are"; return; fi
  pick_ui; section "Last look"
  for f in /etc/fstab /etc/hosts /etc/profile /etc/conf.d/keymaps /etc/pmo.conf /boot/limine.conf; do
    [[ -f $LFS$f ]] || continue
    ask_yes yes "open $f in $EDITOR_" 0
    if [[ $yes == 1 ]]; then edit "$LFS$f"; fi
  done
  if [[ $UI != text ]]; then clear; fi
  findmnt --verify --tab-file "$LFS/etc/fstab" 2>&1 | grep -E '\[E\]' | sed 's/^/    fstab: /' || true
  mark e-review
}
your_packages() {
  local p log=$STATE/log/f-packages.log failed="" s
  if is_done f-packages; then return; fi
  for p in $PACKAGES; do
    if [[ -d $LFS/var/lib/pmo/installed/$p ]]; then continue; fi
    if [[ -z $(find "$LFS/var/db/pmo/recipes" -name "$p.pmo" -print -quit) && ! -d $LFS/var/db/pmo/recipes/repos/pmo-extra ]]; then
      in_chroot /usr/bin/pmo -y repo add https://github.com/bezdari-txt/pmo-extra < /dev/null > "$log" 2>&1 || warn "pmo-extra is not added, see $log"
    fi
    say "$p and what it needs"
    # the system already boots, so a failure here doesn't stop the installation
    if ! in_chroot /usr/bin/pmo -y install "$p" < /dev/null > "$log.$p" 2>&1; then failed+="$p "; warn "$p failed, log: ${log#"$LFS"}.$p"; fi
  done
  for s in $SERVICES; do
    if [[ -x $LFS/etc/init.d/$s ]]; then in_chroot /usr/bin/rc-update add "$s" default >> "$log" 2>&1 || true; else warn "no service $s"; fi
  done
  if [[ -n $failed ]]; then warn "not installed: $failed- try again in the new system: pmo install $failed"; fi
  mark f-packages
}

status() {
  local s name d=0 t=0
  for s in "$HERE"/bootstrap/steps/*.sh; do
    name=$(basename "$s" .sh); t=$((t + 1)); if is_done "$name"; then d=$((d + 1)); fi
  done
  say "chapters 5-7: $d of $t"
  d=0; t=0
  while read -r name; do [[ $name == grub ]] && continue; t=$((t + 1)); if is_done "8-$name"; then d=$((d + 1)); fi; done < "$REPO/ORDER"
  say "chapter 8:    $d of $t"
  if is_done 9-config; then say "settings:     applied"; else say "settings:     not yet"; fi
}

case $CMD in
  build)
    check_host
    attach
    say "started $(date +%H:%M), $JOBS processes. no more questions, you can leave it alone"
    get_sources
    if ! is_done chown-root; then cross_tools; fi
    chroot_tools
    base_system
    configure_system
    mount_boot
    more_packages
    build_kernel
    get_firmware
    boot_loader
    review_files
    your_packages
    status
    sync
    if [[ $KERNEL == own ]]; then say "everything except the kernel is ready. how to add yours: cat /root/OWN-KERNEL in the shell of: pmo-install enter"
    elif [[ $LOADER == none ]]; then say "the system is ready, the boot loader is up to you. shell inside: pmo-install enter"
    else say "PMO Linux is installed. take the live drive out and reboot"; fi
    ;;
  enter)
    attach; [[ -x $LFS/usr/bin/bash ]] || die "nothing to enter yet, run pmo-install first"
    is_done 7-files || die "chapter 6 isn't finished yet, run pmo-install"
    kernfs; mount_boot; in_chroot /bin/bash --login
    ;;
  status) attach; status ;;
  config)
    attach; questions 0; save_config; rm -f "$STATE/done/9-config"
    if is_done 8-cleanup; then kernfs; mkdir -p "$STATE/log"; configure_system
    else say "saved. it will be applied when the build gets there"; fi
    ;;
esac
