#!/usr/bin/env bash
# vm.sh: a UEFI virtual machine for building PMO Linux. run as a normal user, no root needed.
# only files in this directory are used, real disks are never given to the machine.
#
#   bash vm.sh live mint.iso    boot a live iso (the first run creates pmo.qcow2)
#   bash vm.sh run              boot from the virtual disk
#
# optional: CPUS=8 RAM=12 (GB) SIZE=80G (only when the disk is created)
set -euo pipefail
cd "$(dirname "$0")"
die() { printf 'xxx %s\n' "$*" >&2; exit 1; }
mode=${1:-}; iso=${2:-}
case $mode in
  live) [[ -f $iso ]] || die "usage: bash vm.sh live file.iso (put the iso into $PWD)" ;;
  run)  [[ -f pmo.qcow2 ]] || die "no pmo.qcow2 yet, start with: bash vm.sh live file.iso" ;;
  *)    sed -n '2,9s/^# \?//p' "$0"; exit 1 ;;
esac
for t in qemu-system-x86_64 qemu-img; do command -v $t >/dev/null || die "$t is missing: emerge app-emulation/qemu"; done

ACCEL=${ACCEL:-kvm}
if [[ $ACCEL == kvm ]]; then
  [[ -e /dev/kvm ]] || die "no /dev/kvm: enable VT-x / AMD-V in the BIOS and load kvm_intel or kvm_amd"
  [[ -r /dev/kvm && -w /dev/kvm ]] || die "no access to /dev/kvm. as root: gpasswd -a $(id -un) kvm, then log in again"
fi

# UEFI firmware: the place differs between distros and versions
code="" vars=""
for d in ${OVMF_DIR:-} /usr/share/edk2/OvmfX64 /usr/share/edk2-ovmf /usr/share/OVMF; do
  for s in "" _4M; do
    if [[ -f $d/OVMF_CODE$s.fd && -f $d/OVMF_VARS$s.fd ]]; then code=$d/OVMF_CODE$s.fd vars=$d/OVMF_VARS$s.fd; break 2; fi
  done
done
[[ -n $code ]] || die "no UEFI firmware (OVMF_CODE.fd). gentoo: emerge sys-firmware/edk2-bin. or set OVMF_DIR"

CPUS=${CPUS:-$(nproc)}
total=$(awk '/MemTotal/ {print int($2 / 1048576)}' /proc/meminfo)
RAM=${RAM:-$(( total * 6 / 10 ))}
(( RAM >= 4 )) || die "only $RAM GB for the machine, at least 4 are needed. set RAM=4 if you are sure"

if [[ ! -f pmo.qcow2 ]]; then qemu-img create -f qcow2 pmo.qcow2 "${SIZE:-80G}"; fi
[[ -f vars.fd ]] || { cp "$vars" vars.fd; chmod u+w vars.fd; }

args=(-machine "q35,accel=$ACCEL" -smp "$CPUS" -m "${RAM}G"
  -drive "if=pflash,unit=0,format=raw,readonly=on,file=$code"
  -drive "if=pflash,unit=1,format=raw,file=vars.fd"
  -drive "if=none,id=disk,file=pmo.qcow2,format=qcow2,discard=unmap"
  -device virtio-blk-pci,drive=disk,bootindex=2
  -nic user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:2222-:22
  -device virtio-vga -device qemu-xhci -device usb-tablet -device virtio-rng-pci)
if [[ $ACCEL == kvm ]]; then args+=(-cpu host); else args+=(-cpu max); fi
if [[ $mode == live ]]; then
  args+=(-drive "if=none,id=cd,media=cdrom,readonly=on,format=raw,file=$iso" -device ide-cd,drive=cd,bootindex=1)
fi
echo ">>> $CPUS cpus, $RAM GB RAM, firmware $code"
exec qemu-system-x86_64 "${args[@]}" ${QEMU_EXTRA:-}
