# PMO

**PMO Linux**, a personal distribution built from Linux From Scratch (OpenRC, Limine, btrfs):
the package manager `pmo`, the installer and the recipes of the base system.

## Installing

Any live Linux started in UEFI mode, with internet. **The chosen disk is erased.**

    curl -fLO https://raw.githubusercontent.com/bezdari-txt/pmo/main/pmo-install
    sudo bash pmo-install

It asks for the disk, kernel, boot loader, users and language, then builds everything from source.
File systems: btrfs, ext4, xfs, f2fs. The disk can be encrypted (LUKS2), then a passphrase is asked at every start.
Stopped halfway? Start it again: it offers to continue, or to erase everything and begin from zero.

## More programs

Hyprland, kitty, fish and the rest are in a separate repository:

    pmo repo add https://github.com/bezdari-txt/pmo-extra
    pmo install hyprland kitty

Something that is in neither: `pmo import crux <name>` takes a port from [CRUX](https://crux.nu),
`pmo new <link>` drafts a recipe from a source archive.

## What is where

- `<category>/<name>.pmo`: recipes
- `pmo-install`, `installer/`: the installer
- `src/`: pmo itself, its documentation (`PMO.md`) and tests
- `files/`: archives made by `release.py`, don't edit by hand
- `ORDER`: the order in which chapter 8 of the LFS book is built
