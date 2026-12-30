#!/bin/bash
# sync-rootfs-udev-rules.sh - push this repo's cachyos-settings udev rules into
# an already-extracted mykyos rootfs directory (offline edit; no chroot, no
# mkinitcpio rebuild - the installed system's udev reads these after
# switch_root, the omni-boot initramfs hook is independent of them).
#
# Usage: ./sync-rootfs-udev-rules.sh [ROOTFS_DIR]
#        ROOTFS_DIR defaults to the twink mykyos-rootfs.
# Re-runnable: only files that differ are touched; obsolete rules are removed
# (e.g. 99-kingston-dt100.rules -> 55-kingston-dt100.rules).
set -euo pipefail

ROOTFS="${1:-/run/media/myky/twink/images/mykyos-rootfs}"
SCRIPT_DIR=$(dirname "$(readlink -f "$0")")
SRC="$SCRIPT_DIR/cachyos-settings/usr/lib/udev/rules.d"
DST="$ROOTFS/usr/lib/udev/rules.d"

# root needed to write root-owned files with the right ownership/mode
if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    exec sudo -- "$(readlink -f "$0")" "$@"
fi

[[ -d "$SRC" ]] || { echo "error: rules source not found: $SRC" >&2; exit 1; }
[[ -f "$ROOTFS/etc/os-release" ]] || { echo "error: $ROOTFS does not look like a rootfs" >&2; exit 1; }
[[ -d "$DST" ]] || { echo "error: $DST not found - is the rootfs mounted?" >&2; exit 1; }

changed=0

# every rule shipped by cachyos-settings: update only what differs
for f in "$SRC"/*.rules; do
    name=$(basename "$f")
    if ! cmp -s "$f" "$DST/$name" 2>/dev/null; then
        install -o root -g root -m 644 "$f" "$DST/$name"
        echo "updated: $name"
        changed=$((changed + 1))
    fi
done

# rules renamed/dropped in the repo over time
for old in 99-kingston-dt100.rules; do
    if [[ -e "$DST/$old" ]]; then
        rm -f "$DST/$old"
        echo "removed obsolete: $old"
        changed=$((changed + 1))
    fi
done

# f2fs mounted with lazytime - flush before the user yanks the stick
sync

if (( changed == 0 )); then
    echo "already up to date: $DST"
else
    echo "$changed file(s) synced into $DST"
fi
