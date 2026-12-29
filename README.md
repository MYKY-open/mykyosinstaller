# mykyosinstaller

An installer for arch that is meant to be minimal and reasonably flexible, may include warcrimes in bash scripts.

This project is meant to be my personal installer, and also is meant to teach me bit with git.

# Usage

1.  Boot into a CachyOS live environment. Pure Arch won't work (CachyOS repos/mirrors).
2.  Create the partitions you want with `cfdisk`, `gparted`, whatever - the installer does not partition,
    but it does wipe/format, LUKS-encrypt, assemble RAID and write fstab for them.
    *   **Note on partitioning:** For the boot partition (EFI System Partition), down to 90MB will do for single kernel install, but you should pick around 256MB.
3.  Clone this repo (with submodules):
    ```bash
    git clone --recursive https://github.com/MYKY-open/mykyosinstaller.git
    cd mykyosinstaller
    ```
4.  Run the script:
    ```bash
    sudo ./mykyosinstaller.sh
    ```
5.  Answer the questions. Two modes:
    *   **partitions** - TUI disk planner: assign partitions to `/`, `/boot`, `/home`, `swap`, custom
        mountpoints or bind mounts; per-partition filesystem (ext4/btrfs/f2fs, `/boot` is always FAT ESP),
        LUKS, format-or-keep; RAID 0/1/5/10 on top; save/load the plan to a file. Then kernel, bootloader
        (systemd-boot / GRUB EFI / GRUB 32-bit EFI / GRUB BIOS), desktop, zram and user setup.
    *   **archive** - build a rootfs `.tar.gz`/`.tar.xz`/`.tar.zst` instead of installing to disks.

# Requirements

`pacstrap`, `arch-chroot`, `whiptail`, `cryptsetup`, `mdadm`, `rsync`, `lsblk`/`blkid` (util-linux),
partition/filesystem tools (`e2fsprogs`, `btrfs-progs`, `f2fs-tools`, `dosfstools`) and network access.

# Tests

Offline harness in `tests/` stubs whiptail/disks and unit-tests the installer logic:

```bash
bash tests/test_installer.sh      # prints PASS/FAIL per check
```

# Attribution

This project includes [CachyOS-Settings](https://github.com/CachyOS/CachyOS-Settings)
by the CachyOS team, licensed under GPL-3.

# License

This project is licensed under GPL-3. See LICENSE file for details.
