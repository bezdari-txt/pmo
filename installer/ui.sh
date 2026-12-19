# shellcheck shell=bash
# the questions of the installer: windows with whiptail or dialog, plain text without them.
# sourced by install.sh. every function puts the answer into a variable, nothing is executed
UI=text
pick_ui() {
  if [[ ${PMO_UI:-} == text || ! -t 0 || ! -t 2 ]]; then UI=text
  elif command -v whiptail >/dev/null; then UI=whiptail
  elif command -v dialog >/dev/null; then UI=dialog
  else UI=text; fi
  # dark windows instead of the blue ones
  export NEWT_COLORS='root=white,black window=white,black border=cyan,black title=cyan,black textbox=white,black
label=white,black entry=black,cyan button=black,cyan actbutton=black,white compactbutton=white,black
listbox=white,black actlistbox=black,cyan actsellistbox=black,cyan checkbox=white,black actcheckbox=black,cyan'
}
quit_ui() {
  if "$UI" --title "PMO Linux" --yesno "Leave the installer? Nothing is changed yet." 8 56; then clear; die "left, nothing was changed"; fi
}
# answers of whiptail and dialog come through stderr
win() { "$UI" --backtitle "PMO Linux" --title "$TITLE" "$@" 3>&1 1>&2 2>&3; }
TITLE="PMO Linux"
declare -A HELP=()

section() { TITLE=$1; if [[ $UI == text ]]; then echo; echo "$1"; fi; }
note() { if [[ $UI == text ]]; then echo "    $1"; else win --msgbox "$1" 10 70 || true; fi; }

ask() {   # <variable> <question> <default> <regex of a valid answer> <hint when invalid>
  local _in _v _err="" _rc
  local -a _items=()
  if [[ $4 =~ ^[a-z0-9-]+(\|[a-z0-9-]+)+$ ]]; then      # a plain list: a menu
    IFS='|' read -ra _items <<< "$4"
  fi
  while :; do
    if [[ $UI == text ]]; then
      for _v in "${_items[@]}"; do if [[ -n ${HELP[$_v]:-} ]]; then printf '    %-8s %s\n' "$_v" "${HELP[$_v]}"; fi; done
      read -r -p "  $2${3:+ [$3]}: " _in || die "no answer, nothing was changed"
      _in=${_in:-$3}
    elif (( ${#_items[@]} )); then
      local -a _m=(); for _v in "${_items[@]}"; do _m+=("$_v" "${HELP[$_v]:-}"); done
      _rc=0; _in=$(win --default-item "$3" --menu "$2" $(( ${#_items[@]} + 9 )) 76 ${#_items[@]} "${_m[@]}") || _rc=1
      if (( _rc )); then quit_ui; continue; fi
    else
      _rc=0; _in=$(win --inputbox "${_err:+$_err

}$2" 12 72 -- "$3") || _rc=1
      if (( _rc )); then quit_ui; continue; fi
    fi
    if [[ $_in =~ ^($4)$ ]]; then printf -v "$1" '%s' "$_in"; return; fi
    _err="Wrong: $5"; if [[ $UI == text ]]; then echo "    $5"; fi
  done
}
ask_yes() {   # <variable> <question> <default 1|0>
  local _yn _d=n _rc; [[ $3 == 1 ]] && _d=y
  if [[ $UI == text ]]; then
    ask _yn "$2 (y/n)" "$_d" '[yYnN]' "y or n"
    if [[ $_yn == [yY] ]]; then printf -v "$1" 1; else printf -v "$1" 0; fi
    return
  fi
  while :; do
    local -a _o=(); if [[ $3 != 1 ]]; then _o=(--defaultno); fi
    _rc=0; win "${_o[@]}" --yesno "$2?" $(( $(wc -l <<< "$2") + 9 )) 78 || _rc=$?
    case $_rc in 0) printf -v "$1" 1; return ;; 1) printf -v "$1" 0; return ;; *) quit_ui ;; esac
  done
}
ask_password() {   # <variable> <whose>
  local a b err="" rc
  while :; do
    if [[ $UI == text ]]; then
      read -r -s -p "  password for $2: " a || die "no answer, nothing was changed"; echo
      read -r -s -p "  again: " b || die "no answer, nothing was changed"; echo
    else
      rc=0; a=$(win --passwordbox "${err:+$err

}Password for $2" 11 60) || rc=1; if (( rc )); then quit_ui; continue; fi
      rc=0; b=$(win --passwordbox "Once more: password for $2" 11 60) || rc=1; if (( rc )); then quit_ui; continue; fi
    fi
    if [[ -z $a ]]; then err="It can't be empty."; elif [[ $a != "$b" ]]; then err="They differ, try again."; else break; fi
    if [[ $UI == text ]]; then echo "    $err"; fi
  done
  # only the hash is kept, and it is erased after use
  printf -v "$1" '%s' "$(openssl passwd -6 -stdin <<< "$a")"
}

# the keyboard is always english when the disk is being opened, so only what can be typed on it
ask_passphrase() {
  local a b err=""
  while :; do
    if [[ $UI == text ]]; then
      read -r -s -p "  passphrase for the disk (12 characters or more, english letters): " a || die "no answer, nothing was changed"; echo
      read -r -s -p "  again: " b || die "no answer, nothing was changed"; echo
    else
      if ! a=$(win --passwordbox "${err:+$err

}Passphrase for the disk: 12 characters or more, english letters, digits and signs. If you forget it, the data is lost" 12 66); then quit_ui; continue; fi
      if ! b=$(win --passwordbox "Once more: passphrase for the disk" 11 60); then quit_ui; continue; fi
    fi
    if [[ $a != "$b" ]]; then err="They differ, try again."
    elif (( ${#a} < 12 )); then err="Too short: at least 12 characters."
    elif [[ $(LC_ALL=C tr -d ' -~' <<< "$a" | tr -d '\n' | wc -c) != 0 ]]; then err="Only english letters, digits and signs: the keyboard is english at that moment."
    else PASSPHRASE=$a; return; fi
    if [[ $UI == text ]]; then echo "    $err"; fi
  done
}

# ---------- detailed mode: files in an editor ----------
edit() {   # <file>
  [[ -t 0 ]] || die "an editor needs a terminal"
  "$EDITOR_" "$1" < /dev/tty > /dev/tty || warn "$EDITOR_ ended with an error"
}
# name in the file | variable | valid values | what it is
settings_table() {
  if [[ ${1:-} == 1 ]]; then cat << 'EOF'
#|DISK
esp_mb|ESP_MB|25[6-9]|2[6-9][0-9]|[3-9][0-9]{2}|[1-9][0-9]{3}|boot partition for kernels, MB
root_gb|ROOT_GB|0|[3-9][0-9]|[1-9][0-9]{2,4}|system partition, GB. 0 = all the remaining space
swap_gb|SWAP_GB|0|[1-9][0-9]{0,2}|swap partition, GB. 0 = none
filesystem|FS|btrfs|ext4|xfs|f2fs|btrfs has snapshots and compression, the others are plain
encrypt|CRYPT|yes|no|encrypt the disk with LUKS2. a passphrase at every start, swap becomes a file, loader limine or none
compress|COMPRESS|yes|no|compress files with zstd, only btrfs
separate_home|SPLIT_HOME|yes|no|/home in its own subvolume, only btrfs
EOF
  fi
  cat << 'EOF'
#|SYSTEM
hostname|HOSTNAME_|[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?|name of the computer
user|USER_|[a-z_][a-z0-9_-]{0,30}|your user name
groups|GROUPS_|[a-z][a-z0-9,_-]*|groups of the user. video is needed for the screen, wheel for doas
timezone|TZ_|[A-Za-z0-9_+/-]+|for example Europe/Berlin
language|LANG_|en_US\.UTF-8|ru_RU\.UTF-8|en_US.UTF-8 or ru_RU.UTF-8
keymap|KEYMAP_|us|ruwin_alt_sh-UTF-8|console keyboard: us, or ruwin_alt_sh-UTF-8 (us + russian, Alt+Shift)
services|SERVICES|[a-z0-9_ -]*|started at boot: dhcpcd is the network, seatd is needed for wayland
packages|PACKAGES|[a-z0-9+_. -]*|installed at the end, also from pmo-extra. for example: doas nano hyprland kitty
#|KERNEL AND LOADER
init|INIT|openrc|only openrc for now
kernel|KERNEL|lts|newest|own|lts and newest: universal. own: you build it later, until then the system doesn't boot
kernel_version|KVER|auto|own|[0-9]+\.[0-9]+(\.[0-9]+)?|auto = the newest one from kernel.org
edit_kernel_config|KEDIT|yes|no|open the list of kernel options before the build
firmware|FIRMWARE|yes|no|for wi-fi, video, bluetooth, 650 MB to download
loader|LOADER|LOADERS|boot loader
kernel_parameters|EXTRA|[^"'\\]*|for example: quiet loglevel=3
#|BUILD
jobs|JOBS|[1-9][0-9]{0,2}|parallel compiler processes, about 1.5 GB of memory each
cflags|CFLAGS_|[A-Za-z0-9=_. -]*|for the compiler. -march=native is faster, but the system then works only on this processor. glibc, gcc and other core packages ignore it
tests|TESTS|yes|no|tests of glibc, binutils and gcc, adds hours
EOF
}
BOOLS=" CRYPT COMPRESS SPLIT_HOME KEDIT FIRMWARE TESTS "
# the last column is the description, the second is the variable, everything between is the regex
split_row() { R_KEY=${1%%|*}; local x=${1#*|}; R_VAR=${x%%|*}; x=${x#*|}; R_HELP=${x##*|}; R_RE=${x%|*}; if [[ $R_RE == LOADERS ]]; then R_RE=${LOADERS// /|}; R_HELP="$R_HELP: $LOADERS"; fi; }
edit_settings() {   # <1 = with the disk>
  local f row v k line errs
  f=$(mktemp /tmp/pmo-install.XXXXXX)
  { echo "# PMO Linux. change what you need, save and leave the editor. every line has a working value."
    echo "# passwords and the disk itself are asked separately."
    while IFS= read -r row; do
      if [[ $row == '#|'* ]]; then printf '\n# ===== %s =====\n' "${row#??}"; continue; fi
      split_row "$row"; v=${!R_VAR}
      if [[ $BOOLS == *" $R_VAR "* ]]; then if [[ $v == 1 ]]; then v=yes; else v=no; fi; fi
      printf '\n# %s\n%s="%s"\n' "$R_HELP" "$R_KEY" "$v"
    done < <(settings_table "$1")
  } > "$f"
  while :; do
    edit "$f"; errs=""
    while IFS= read -r row; do
      [[ $row != '#|'* ]] || continue
      split_row "$row"
      line=$(grep -E "^[[:space:]]*${R_KEY}[[:space:]]*=" "$f" | tail -1 || true)
      if [[ -z $line ]]; then errs+="$R_KEY: the line is missing"$'\n'; continue; fi
      v=${line#*=}; v=${v#"${v%%[![:space:]]*}"}; v=${v%"${v##*[![:space:]]}"}
      if [[ $v == \"*\" ]]; then v=${v:1:${#v}-2}; fi
      if ! [[ $v =~ ^($R_RE)$ ]]; then errs+="$R_KEY: wrong value \"$v\". $R_HELP"$'\n'; continue; fi
      if [[ $BOOLS == *" $R_VAR "* ]]; then if [[ $v == yes ]]; then v=1; else v=0; fi; fi
      printf -v "$R_VAR" '%s' "$v"
    done < <(settings_table "$1")
    if reserved_user "$USER_"; then errs+="user: the name \"$USER_\" is taken by the system"$'\n'; fi
    if [[ ! -f /usr/share/zoneinfo/$TZ_ ]]; then errs+="timezone: no such zone \"$TZ_\", see /usr/share/zoneinfo"$'\n'; fi
    if [[ $KERNEL == own && $LOADER != limine && $LOADER != none ]]; then errs+="loader: with your own kernel only limine or none"$'\n'; fi
    if [[ $CRYPT == 1 && $LOADER != limine && $LOADER != none ]]; then errs+="loader: with an encrypted disk only limine or none"$'\n'; fi
    if [[ -z $errs ]]; then break; fi
    TITLE="Fix these lines"; note "${errs}
The editor opens again."
    if [[ $UI == text ]]; then read -r -p "  Enter = editor " _ || die "no answer, nothing was changed"; fi
  done
  rm -f "$f"
  if [[ $KEYMAP_ == ru* ]]; then FONT_=LatArCyrHeb-16; else FONT_=""; fi
}
reserved_user() { case $1 in root|bin|daemon|messagebus|uuidd|nobody|tester|lfs|dhcpcd|sshd) return 0 ;; *) return 1 ;; esac; }
