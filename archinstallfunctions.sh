print_step() {
    local message="$1"
    echo -e "\n\033[1;32m=> $message\033[0m"
}

install_configs() {
    print_step "Installing system configurations..."
    # Copy system-wide configurations
    if [[ -d "./cachyos-settings" ]]; then
        # Only copy directories from CachyOS-Settings, ignore root-level files
        for item in ./cachyos-settings/*/; do
            if [[ -d "$item" ]]; then
                # Get the directory name without the path
                dirname=$(basename "$item")
                echo "Copying directory: $dirname"
                cp -r "$item" "$INSTALL_POINT/"
            fi
        done
    else
        echo "Warning: CachyOS-Settings directory not found, skipping system configs"
    fi

    # Ensure systemd-resolved Quad9 DoT configuration exists
    if [[ ! -f "$INSTALL_POINT/usr/lib/systemd/resolved.conf.d/10-quad9.conf" && ! -f "$INSTALL_POINT/etc/systemd/resolved.conf.d/10-quad9.conf" ]]; then
        mkdir -p "$INSTALL_POINT/etc/systemd/resolved.conf.d"
        cat > "$INSTALL_POINT/etc/systemd/resolved.conf.d/10-quad9.conf" <<'QUAD9_EOF'
[Resolve]
DNS=9.9.9.9#dns.quad9.net 149.112.112.112#dns.quad9.net 2620:fe::fe#dns.quad9.net 2620:fe::9#dns.quad9.net
FallbackDNS=149.112.112.112#dns.quad9.net 2620:fe::9#dns.quad9.net 9.9.9.9#dns.quad9.net 2620:fe::fe#dns.quad9.net
DNSOverTLS=yes
Domains=~.
QUAD9_EOF
    fi

    # Ensure NetworkManager delegates DNS to systemd-resolved
    if [[ ! -f "$INSTALL_POINT/usr/lib/NetworkManager/conf.d/dns.conf" && ! -f "$INSTALL_POINT/etc/NetworkManager/conf.d/dns.conf" ]]; then
        mkdir -p "$INSTALL_POINT/etc/NetworkManager/conf.d"
        cat > "$INSTALL_POINT/etc/NetworkManager/conf.d/dns.conf" <<'NM_DNS_EOF'
[main]
dns=systemd-resolved
NM_DNS_EOF
    fi


    # Copy user-specific configurations
    if [[ -d "./home" ]]; then
        print_step "Installing user configurations for $username..."
        # Ensure the user's home directory exists
        mkdir -p "$INSTALL_POINT/home/$username"
        # Copy the files
        rsync -a ./home/ "$INSTALL_POINT/home/$username/"
        # Fix ownership of the copied files
        arch-chroot "$INSTALL_POINT" chown -R "$username:$username" "/home/$username"
    else
        echo "Warning: ./home directory not found, skipping user configs"
    fi
}

# ---------------------------------------------------------------------------
# Generic multi-partition support.
# MOUNTS entries are "device|mountpoint|fstype|format(yes/no)|enc(yes/no)"
# and are built by the TUI disk planner in mykyosinstaller.sh.
# fstype "inherit" marks a BIND mount: same filesystem as the device's primary
# assignment, mounted at an additional mountpoint via mount --bind.
# enc "yes" = LUKS2 container. Root is unlocked by initramfs (rd.luks.uuid),
# everything else by systemd crypttab with a keyfile stored on encrypted root.
# ---------------------------------------------------------------------------

prepare_partition() {
    local part="$1"
    # Unmount any stale mounts held on this partition (live env automount, leftovers)
    if findmnt -rn -S "$part" >/dev/null 2>&1; then
        echo "Warning: $part has stale mount(s), unmounting..."
        findmnt -rn -S "$part" -o TARGET -n | while read -r m; do
            umount -R "$m" 2>/dev/null || umount -l "$m"
        done
    fi
    # Wipe old filesystem signatures so kernel/blkid can't mistake the old fs for the valid one
    wipefs -af "$part"
    sync
}

# Deterministic mapper name for a mountpoint: /mnt/data -> crypt-mnt-data
crypt_name() {
    local n="${1#/}"
    echo "crypt-${n//\//-}"
}

# RAID sets: entries are "name|level|dev1 dev2 ..." (built by the planner).
# A MOUNTS entry references an array with device field "md:<name>".
real_dev() {
    if [[ "$1" == md:* ]]; then
        echo "/dev/md/${1#md:}"
    else
        echo "$1"
    fi
}

create_raid_arrays() {
    local set name level members node d spec mdev mfmt keep
    [[ ${#RAIDSETS[@]} -gt 0 ]] || return 0
    for set in "${RAIDSETS[@]}"; do
        IFS='|' read -r name level members <<<"$set"
        local -a devs
        read -ra devs <<<"$members"
        node="/dev/md/$name"
        if [[ -e "$node" ]]; then
            echo "RAID array $node already exists, reusing it."
            continue
        fi
        # Plan says keep (fmt != yes) for this array -> assemble the existing
        # array instead of creating a new one (creating would wipe members).
        keep=""
        for spec in "${MOUNTS[@]}"; do
            IFS='|' read -r mdev _ _ mfmt _ <<<"$spec"
            [[ "$mdev" == "md:$name" && "$mfmt" != "yes" ]] && keep="yes"
        done
        if [[ -n "$keep" ]]; then
            print_step "Assembling existing RAID array $node (plan says keep)..."
            if ! mdadm --assemble "$node" "${devs[@]}"; then
                echo "Error: could not assemble $node - refusing to create (members would be wiped)."
                return 1
            fi
            continue
        fi
        print_step "Creating RAID$level array $node (${#devs[@]} disks: ${devs[*]})..."
        # stale md superblocks would block assembly
        for d in "${devs[@]}"; do
            wipefs -af "$d" >/dev/null 2>&1 || true
        done
        mdadm --create "$node" --level="$level" --raid-devices="${#devs[@]}" --run "${devs[@]}" || return 1
    done
    udevadm settle
}

# First regular (non-bind, non-swap) mountpoint of a device.
# (primary_of lives in mykyosinstaller.sh - shared with the planner UI.)

# Single-shot LUKS passphrase plumbing: captured once per partition via the TUI,
# then piped to cryptsetup so luksFormat/open/luksAddKey never prompt mid-run.
# Encrypted root? (drives the keyfile policy for secondary LUKS containers)
root_is_encrypted() {
    local spec mnt enc
    for spec in "${MOUNTS[@]}"; do
        IFS='|' read -r _ mnt _ _ enc <<<"$spec"
        [[ "$mnt" == "/" && "$enc" == "yes" ]] && return 0
    done
    return 1
}

mount_opts_for() {
    local fs="$1"
    case "$fs" in
        btrfs) echo "$BTRFS_MOUNT_OPTIONS" ;;
        f2fs)  echo "$F2FS_MOUNT_OPTIONS" ;;
        ext4)  echo "$EXT4_MOUNT_OPTIONS" ;;
        *)     echo "" ;;
    esac
}

format_all() {
    local spec dev mnt fs fmt enc
    create_raid_arrays || return 1
    for spec in "${MOUNTS[@]}"; do
        IFS='|' read -r dev mnt fs fmt enc <<<"$spec"
        if [[ "$fs" == "inherit" ]]; then
            echo "$dev bind-> $mnt shares the primary filesystem, nothing to format."
            continue
        fi
        if [[ "$fmt" != "yes" ]]; then
            echo "Skipping format of $dev ($mnt) as requested."
            continue
        fi
        dev=$(real_dev "$dev")
        prepare_partition "$dev"
        if [[ "$enc" == "yes" ]]; then
            local pass cname keyfile
            ask_password "LUKS passphrase for $dev ($mnt)" luks_pass
            pass="$PASSWORD_RESULT"
            if [[ "$mnt" == "/" ]]; then
                root_partition="$dev"
                print_step "Encrypting root partition $dev with LUKS..."
                # printf '%s', NOT <<<"$pass": a herestring appends a newline,
                # and --key-file=- takes stdin bytes literally -> the stored key
                # would be "pass\n" and the boot prompt (newline stripped)
                # could never unlock it.
                printf '%s' "$pass" | cryptsetup luksFormat "$dev" --key-file=- || die "LUKS format failed on $dev"
                printf '%s' "$pass" | cryptsetup open "$dev" "$CRYPTROOT_NAME" --key-file=- || die "LUKS open failed on $dev"
                root_device="/dev/mapper/$CRYPTROOT_NAME"
                dev="$root_device"
            else
                # Secondary LUKS container. Unlocked at boot via crypttab:
                # with an encrypted root, a keyfile auto-unlocks; without one,
                # the passphrase typed here is asked for at every boot.
                cname=$(crypt_name "$mnt")
                print_step "Encrypting $dev ($mnt) with LUKS as /dev/mapper/$cname..."
                printf '%s' "$pass" | cryptsetup luksFormat "$dev" --key-file=- || die "LUKS format failed on $dev"
                printf '%s' "$pass" | cryptsetup open "$dev" "$cname" --key-file=- || die "LUKS open failed on $dev"
                if root_is_encrypted; then
                    # Keyfile goes to a temp stash - INSTALL_POINT is not the
                    # mounted root yet; generate_fstab moves it into the target.
                    [[ -n "${KEYFILE_DIR:-}" ]] || KEYFILE_DIR=$(mktemp -d)
                    keyfile="$KEYFILE_DIR/$cname.key"
                    dd if=/dev/urandom of="$keyfile" bs=512 count=8
                    chmod 600 "$keyfile"
                    printf '%s' "$pass" | cryptsetup luksAddKey "$dev" "$keyfile" --key-file=- || die "luksAddKey failed on $dev"
                fi
                dev="/dev/mapper/$cname"
            fi
        elif [[ "$mnt" == "/" ]]; then
            root_partition="$dev"
            root_device="$dev"
        fi
        case "$fs" in
            ext4)
                print_step "Formatting $dev ($mnt) as ext4..."
                mkfs.ext4 -F "$dev"
                ;;
            btrfs)
                print_step "Formatting $dev ($mnt) as btrfs..."
                mkfs.btrfs -f "$dev"
                ;;
            f2fs)
                print_step "Formatting $dev ($mnt) as f2fs..."
                mkfs.f2fs -f -O "$F2FS_FORMAT_FEATURES" "$dev"
                ;;
            vfat)
                # ESP: FAT16 is the sane choice for typical small boot
                # partitions (less FAT overhead, trouble-free firmware).
                # FAT16 tops out around 2G - bigger ESPs fall back to FAT32.
                fat_bits=16
                if size_bytes=$(blockdev --getsize64 "$dev" 2>/dev/null); then
                    (( size_bytes > 2147483648 )) && fat_bits=32
                fi
                print_step "Formatting $dev ($mnt) as FAT$fat_bits..."
                if [[ $fat_bits == 16 ]]; then
                    mkfs.fat -F16 -n ESP "$dev"
                else
                    echo "Note: $dev is larger than 2G, FAT16 cannot hold it - using FAT32."
                    mkfs.fat -F32 -n ESP "$dev"
                fi
                ;;
            swap)
                print_step "Setting up swap on $dev..."
                mkswap -L mykyswap "$dev"
                ;;
            *)
                echo "Error: unknown filesystem '$fs' for $dev, skipping format."
                ;;
        esac
    done
    # Make sure all format writes hit the disk and udev re-scanned before mount
    sync
    udevadm settle
}

mount_one() {
    local dev="$1" mnt="$2" fs="$3"
    local target="$INSTALL_POINT$mnt"
    mkdir -p "$target"
    if [[ "$fs" == "inherit" ]]; then
        # Bind mount of a SUBDIRECTORY of the device's primary (container) mountpoint.
        # Subdir name = mountpoint path without leading slash: /var -> var,
        # /srv/docker -> srv/docker. Keeps each target's content isolated on the
        # shared filesystem instead of aliasing the whole fs root.
        local primary src_dir
        primary=$(primary_of "$dev") || {
            echo "Error: $dev bind-> $mnt has no primary assignment."
            return 1
        }
        src_dir="$INSTALL_POINT$primary/${mnt#/}"
        mkdir -p "$src_dir"
        print_step "Bind mounting $src_dir to $target..."
        mount --bind "$src_dir" "$target"
        if mountpoint -q "$target"; then
            echo "$src_dir bound successfully on $target."
        else
            echo "Error: failed to bind $src_dir on $target"
            return 1
        fi
        return 0
    fi
    dev=$(real_dev "$dev")
    local opts
    opts=$(mount_opts_for "$fs")
    print_step "Mounting $dev to $target${opts:+ ($opts)}..."
    if [[ -n "$opts" ]]; then
        mount -o "$opts" "$dev" "$target"
    else
        mount "$dev" "$target"
    fi
    if mountpoint -q "$target"; then
        echo "$dev mounted successfully on $target."
    else
        echo "Error: failed to mount $dev on $target"
        return 1
    fi
}

# fstab generator. genfstab cannot reliably express subdir bind mounts, so we
# write fstab ourselves from the planner plan: UUID lines for regular
# partitions and swaps, path-based "none bind" lines for bind mounts.
generate_fstab() {
    print_step "Generating fstab..."
    local spec dev mnt fs fmt enc uuid luks_uuid opts pass primary src cname
    local -a crypttab=()
    mkdir -p "$INSTALL_POINT/etc"
    # Keyfiles were stashed in a temp dir during format_all (root partition was
    # not mounted at INSTALL_POINT yet back then); move them into the target now
    if [[ -n "${KEYFILE_DIR:-}" && -n "$(ls -A "$KEYFILE_DIR" 2>/dev/null)" ]]; then
        mkdir -p "$INSTALL_POINT/etc/cryptsetup-keys.d"
        cp -a "$KEYFILE_DIR"/. "$INSTALL_POINT/etc/cryptsetup-keys.d/"
        chmod 600 "$INSTALL_POINT/etc/cryptsetup-keys.d/"*.key
    fi
    : > "$INSTALL_POINT/etc/fstab"

    local -a ordered
    # Safe order: root, regular mounts by depth, binds by depth, swaps
    mapfile -t ordered < <(printf '%s\n' "${MOUNTS[@]}" | awk -F'|' '
        $2 == "/"       { print "0 0", $0; next }
        $2 == "swap"    { print "3 0", $0; next }
        $3 == "inherit" { print "2", split($2, a, "/") - 1, $0; next }
        { print "1", split($2, a, "/") - 1, $0 }' \
        | sort -k1,1 -k2,2n | cut -d' ' -f3-)

    for spec in "${ordered[@]}"; do
        IFS='|' read -r dev mnt fs fmt enc <<<"$spec"
        if [[ "$fs" == "inherit" ]]; then
            primary=$(primary_of "$dev") || {
                echo "Error: no primary assignment for bind $mnt of $dev"
                return 1
            }
            # Bind source is a system path at boot: <primary>/<subdir>
            echo "$primary/${mnt#/}  $mnt  none  bind  0  0" >> "$INSTALL_POINT/etc/fstab"
            continue
        fi
        local src
        if [[ "$fs" == "swap" ]]; then
            uuid=$(blkid -s UUID -o value "$dev")
            echo "UUID=$uuid  none  swap  sw  0  0" >> "$INSTALL_POINT/etc/fstab"
            continue
        fi
        if [[ "$mnt" == "/" && "$enc" == "yes" ]]; then
            # fs UUID lives on the OPENED mapper, not on the raw LUKS container
            uuid=$(blkid -s UUID -o value "/dev/mapper/$CRYPTROOT_NAME")
            src="UUID=$uuid"
        elif [[ "$enc" == "yes" ]]; then
            cname=$(crypt_name "$mnt")
            src="/dev/mapper/$cname"
            luks_uuid=$(blkid -s UUID -o value "$(real_dev "$dev")")
            if root_is_encrypted; then
                crypttab+=("$cname  UUID=$luks_uuid  /etc/cryptsetup-keys.d/$cname.key  luks,discard")
            else
                # No keyfile (root is plaintext): crypttab passes - so systemd
                # asks for the passphrase typed at install time, every boot.
                crypttab+=("$cname  UUID=$luks_uuid  -  luks,discard")
            fi
        else
            uuid=$(blkid -s UUID -o value "$(real_dev "$dev")")
            if [[ -z "$uuid" ]]; then
                echo "Error: could not read UUID of $dev, fstab incomplete."
                return 1
            fi
            src="UUID=$uuid"
        fi
        opts=$(mount_opts_for "$fs")
        [[ -n "$opts" ]] && opts="$opts,"
        pass=0
        if [[ "$mnt" == "/" ]]; then
            pass=1
        else
            case "$fs" in ext4|f2fs) pass=2 ;; esac
        fi
        echo "$src  $mnt  $fs  ${opts}defaults  0  $pass" >> "$INSTALL_POINT/etc/fstab"
    done
    if [[ ${#crypttab[@]} -gt 0 ]]; then
        {
            echo "# <name>  <LUKS UUID>  <keyfile>  <options>"
            printf '%s\n' "${crypttab[@]}"
        } > "$INSTALL_POINT/etc/crypttab"
        echo "crypttab written:"
        cat "$INSTALL_POINT/etc/crypttab"
    fi
    if [[ ${#RAIDSETS[@]} -gt 0 ]]; then
        # udev rules of the mdadm package auto-assemble arrays listed here
        print_step "Writing mdadm.conf..."
        mdadm --detail --scan >> "$INSTALL_POINT/etc/mdadm.conf"
        cat "$INSTALL_POINT/etc/mdadm.conf"
    fi
    echo "fstab written:"
    cat "$INSTALL_POINT/etc/fstab"
}

mount_all() {
    local spec dev mnt fs fmt enc
    mkdir -p "$INSTALL_POINT"

    # Root first, everything else after it in mountpoint-depth order.
    # root_device is the opened mapper for LUKS; for a kept (not formatted)
    # root there is no mapper - fall back to the raw device from the plan.
    for spec in "${MOUNTS[@]}"; do
        IFS='|' read -r dev mnt fs fmt enc <<<"$spec"
        [[ "$mnt" == "/" ]] || continue
        local rdev="${root_device:-$dev}"
        mount_one "$rdev" "/" "$fs" || return 1
    done

    local -a _parts _binds
    mapfile -t _parts < <(printf '%s\n' "${MOUNTS[@]}" \
        | awk -F'|' '$2 != "/" && $2 != "swap" && $3 != "inherit" { print split($2, a, "/") - 1, $0 }' \
        | sort -n | cut -d' ' -f2-)
    # Bind mounts come last: their primary mountpoint must be mounted first
    mapfile -t _binds < <(printf '%s\n' "${MOUNTS[@]}" \
        | awk -F'|' '$3 == "inherit" { print split($2, a, "/") - 1, $0 }' \
        | sort -n | cut -d' ' -f2-)

    local _spec
    for _spec in "${_parts[@]}"; do
        IFS='|' read -r dev mnt fs fmt enc <<<"$_spec"
        # Secondary LUKS partitions must mount through their mapper; the raw
        # device holds no filesystem during install.
        if [[ "$enc" == "yes" ]]; then
            mount_one "/dev/mapper/$(crypt_name "$mnt")" "$mnt" "$fs" || return 1
        else
            mount_one "$dev" "$mnt" "$fs" || return 1
        fi
    done
    for _spec in "${_binds[@]}"; do
        IFS='|' read -r dev mnt fs fmt enc <<<"$_spec"
        mount_one "$dev" "$mnt" "$fs" || return 1
    done

    # Activate swap partitions
    for spec in "${MOUNTS[@]}"; do
        IFS='|' read -r dev mnt fs fmt enc <<<"$spec"
        [[ "$mnt" == "swap" ]] || continue
        if swapon "$dev" 2>/dev/null; then
            echo "Swap on $dev activated."
        else
            echo "Warning: could not activate swap on $dev (missing swap signature? choose format=yes)."
        fi
    done
}

install_base_system() {
    # Determine which mesa package to use
    local mesa_pkg="mesa"
    if [[ "$pacman_config" == *"V3"* ]] || [[ "$pacman_config" == *"V4"* ]]; then
        mesa_pkg="mesa-git"
    fi

    # Base packages including the chosen kernel and base-devel
    base_packages="base base-devel dhcpcd $kernel_package power-profiles-daemon pacman nano sudo linux-firmware wireless-regdb efibootmgr networkmanager bluez bluez-utils htop fastfetch wireplumber git mkinitcpio zsh zsh-theme-powerlevel10k cachyos-rate-mirrors $mesa_pkg"

    # Filesystem tools needed by ANY assigned partition (root or otherwise)
    local spec fs enc
    if [[ -n "${MOUNTS[*]:-}" ]]; then
        for spec in "${MOUNTS[@]}"; do
            fs=$(cut -d'|' -f3 <<<"$spec")
            enc=$(cut -d'|' -f5 <<<"$spec")
            case $fs in
                btrfs) base_packages="$base_packages btrfs-progs" ;;
                f2fs)  base_packages="$base_packages f2fs-tools" ;;
            esac
            if [[ "$enc" == "yes" || "$encryption" == "yes" ]]; then
                base_packages="$base_packages cryptsetup"
            fi
        done
        if [[ ${#RAIDSETS[@]} -gt 0 ]]; then
            base_packages="$base_packages mdadm"
        fi
    else
        case $filesystem in
            "btrfs") base_packages="$base_packages btrfs-progs" ;;
            "f2fs")  base_packages="$base_packages f2fs-tools" ;;
        esac
    fi

    # Desktop environment packages
    case $desktop_environment in
        "gnome")
            base_packages="$base_packages sddm gnome $adpackages"
            ;;
        "kde")
            # plasma-meta = full desktop (spectacle, widgets, wayland session) minus
            # group cruft: plasma-bigscreen/nano/sdk. X11 stack dropped.
            base_packages="$base_packages sddm wayland plasma-meta konsole dolphin ark $adpackages"
            ;;
        "xfce")
            base_packages="$base_packages sddm xfce4 $adpackages"
            ;;
        "mate")
            base_packages="$base_packages sddm mate $adpackages"
            ;;
        "mini")
            base_packages="cachyos-rate-mirrors base dhcpcd networkmanager sudo mkinitcpio $kernel_package $adpackages"
            ;;
        "lxqt")
            base_packages="$base_packages sddm lxqt xorg $adpackages"
            ;;
        "pico")
            # base is not optional: pacstrap without it gives no /etc/skel,
            # no filesystem/root dirs and a system that will not boot cleanly.
            base_packages="cachyos-rate-mirrors base mkinitcpio $adpackages $kernel_package"
            ;;
        "none")
            base_packages="$base_packages $adpackages"
            ;;
        *)
            base_packages="$base_packages $adpackages"
            echo "Unknown desktop environment '$desktop_environment' - base system only."
            ;;
    esac

    # CPU microcode: the mkinitcpio 'microcode' hook only embeds an
    # *ucode.img when the vendor package is actually installed.
    if grep -qm1 'vendor_id.*GenuineIntel' /proc/cpuinfo 2>/dev/null; then
        base_packages="$base_packages intel-ucode"
    elif grep -qm1 'vendor_id.*AuthenticAMD' /proc/cpuinfo 2>/dev/null; then
        base_packages="$base_packages amd-ucode"
    fi

    # zram-generator is the piece that actually CREATES /dev/zram0 - without it
    # the conf file written by configure_zram is decoration.
    if [[ "$enable_zram" == "yes" ]]; then
        base_packages="$base_packages zram-generator"
    fi

    # Use pacstrap to install the base system and additional packages
    print_step "Installing base system and additional packages with pacstrap..."
    pacstrap -P $pacman_config $INSTALL_POINT $base_packages
}

chroot_into_system() {
    # Generate fstab
    if [[ "$INSTALL_MODE" != "archive" ]]; then
        generate_fstab || return 1
    else
        print_step "Skipping fstab generation for archive mode..."
    fi

    # BBRv3 is a CachyOS kernel patch; stock/zen kernels ship plain BBR only.
    # Detect from the target's module tree so the sysctl + modules-load entry
    # match what is actually installed (a missing tcp_bbr3 would leave no
    # congestion control loaded at all while tcp_bbr is blacklisted).
    if compgen -G "$INSTALL_POINT/usr/lib/modules/*/kernel/net/ipv4/tcp_bbr3.ko*" >/dev/null; then
        bbr_module="tcp_bbr3"
        bbr_blacklist="blacklist tcp_bbr"
    else
        TCP_CONGESTION_CONTROL="bbr"
        bbr_module="tcp_bbr"
        bbr_blacklist=""
    fi

    # Chroot into the new system and execute commands
    print_step "Chrooting into the new system at $INSTALL_POINT..."
    arch-chroot $INSTALL_POINT /bin/bash <<EOF
# print_step does not exist inside the chroot shell - define it here
print_step() { echo -e "\n\033[1;32m=> \$1\033[0m"; }

# Basic setup
print_step "Setting up timezone and clock..."
ln -sf /usr/share/zoneinfo/$TIMEZONE /etc/localtime
hwclock --systohc
echo "$HOSTNAME" > /etc/hostname
cat > /etc/hosts <<EOL
127.0.0.1   localhost
::1         localhost
127.0.1.1   $HOSTNAME.localdomain $HOSTNAME
EOL

# setup locales and console keymap
echo "KEYMAP=$KEYMAP" > /etc/vconsole.conf

# Enable installer LOCALE plus cs_CZ (Plasma skeleton plasma-localerc forces
# LANG=cs_CZ.UTF-8, so it must exist or every setlocale() warns/fails)
sed -i -E "s/^#($LOCALE|cs_CZ\.UTF-8)( +UTF-8)/\1\2/" /etc/locale.gen
grep -q "^$LOCALE" /etc/locale.gen || echo "$LOCALE UTF-8" >> /etc/locale.gen
grep -q '^cs_CZ.UTF-8' /etc/locale.gen || echo 'cs_CZ.UTF-8 UTF-8' >> /etc/locale.gen

# Generate it
locale-gen

# Set the persistent configuration
echo "LANG=$LOCALE" > /etc/locale.conf

# Initramfs configuration
print_step "Configuring initramfs..."
if [ "$encryption" = yes ]; then
    if [ "$filesystem" = "btrfs" ]; then
        sed -i 's/^HOOKS=.*/HOOKS=(base systemd keyboard keymap modconf block sd-encrypt btrfs filesystems fsck autodetect microcode)/' /etc/mkinitcpio.conf
        sed -i 's/^MODULES=.*/MODULES=(btrfs)/' /etc/mkinitcpio.conf

    elif [ "$filesystem" = "f2fs" ]; then
        sed -i 's/^HOOKS=.*/HOOKS=(base systemd keyboard keymap modconf block sd-encrypt filesystems fsck autodetect microcode)/' /etc/mkinitcpio.conf
        sed -i 's/^MODULES=.*/MODULES=(f2fs)/' /etc/mkinitcpio.conf
    elif [ "$filesystem" = "ext4" ]; then
        sed -i 's/^HOOKS=.*/HOOKS=(base systemd keyboard keymap modconf block sd-encrypt filesystems fsck autodetect microcode)/' /etc/mkinitcpio.conf
        sed -i 's/^MODULES=.*/MODULES=(ext4)/' /etc/mkinitcpio.conf
    fi
else
    if [ "$filesystem" = "btrfs" ]; then
        sed -i 's/^HOOKS=.*/HOOKS=(base systemd keyboard keymap modconf block btrfs filesystems fsck autodetect microcode)/' /etc/mkinitcpio.conf
        sed -i 's/^MODULES=.*/MODULES=(btrfs)/' /etc/mkinitcpio.conf

    elif [ "$filesystem" = "f2fs" ]; then
        sed -i 's/^HOOKS=.*/HOOKS=(base systemd keyboard keymap modconf block filesystems fsck autodetect microcode)/' /etc/mkinitcpio.conf
        sed -i 's/^MODULES=.*/MODULES=(f2fs)/' /etc/mkinitcpio.conf
    elif [ "$filesystem" = "ext4" ]; then
        sed -i 's/^HOOKS=.*/HOOKS=(base systemd keyboard keymap modconf block filesystems fsck autodetect microcode)/' /etc/mkinitcpio.conf
        sed -i 's/^MODULES=.*/MODULES=(ext4)/' /etc/mkinitcpio.conf
    fi
fi
# Root on mdadm array: assemble the array in the initramfs before root mount
# (mdadm.conf is written before chroot, the mdadm_udev hook embeds it)
if [[ "$root_partition" == /dev/md/* || "$root_partition" == md:* ]]; then
    sed -i 's/modconf block /modconf block mdadm_udev /' /etc/mkinitcpio.conf
fi
mkinitcpio -P || { echo "FATAL: mkinitcpio -P failed - initramfs missing, system would not boot."; exit 1; }

# Passwords are set AFTER this chroot session (outside, via arch-chroot chpasswd
# on stdin) so they never pass through this heredoc as expanded shell text.

# Create user account
# in mini/pico installs zsh is not part of the package set - fall back to bash
echo "Creating user $username..."
if [ -x /usr/bin/zsh ]; then
    USERSHELL=/bin/zsh
else
    USERSHELL=/bin/bash
fi
useradd -m -G wheel -s \$USERSHELL $username || { echo "FATAL: useradd $username failed"; exit 1; }

# Configure sudo for the wheel group
echo "Configuring sudo for the wheel group..."
echo "%wheel ALL=(ALL) ALL" >> /etc/sudoers

# Enable services - gated on what this install mode actually ships, so
# none/mini/pico do not enable packages that were never installed.
print_step "Enabling services..."
command -v nmcli >/dev/null 2>&1 && systemctl enable NetworkManager
systemctl enable systemd-resolved
systemctl enable fstrim.timer
command -v cachyos-rate-mirrors >/dev/null 2>&1 && systemctl enable cachyos-rate-mirrors.timer
command -v power-profiles-daemon >/dev/null 2>&1 && systemctl enable power-profiles-daemon.service
command -v sddm >/dev/null 2>&1 && systemctl enable sddm
# Duplicate mirror ranker: reflector.timer + cachyos-rate-mirrors.timer do same job, keep CachyOS native only
systemctl disable reflector.timer 2>/dev/null || true
# NetworkManager-wait-online stalls boot ~8s, only needed for NFS-at-boot, off by default
systemctl disable NetworkManager-wait-online.service 2>/dev/null || true
systemctl disable systemd-networkd-wait-online.service 2>/dev/null || true
# Ensure dhcpcd and systemd-networkd do not clash with NetworkManager
systemctl disable dhcpcd 2>/dev/null || true
systemctl disable systemd-networkd 2>/dev/null || true
systemctl disable iwd 2>/dev/null || true

# Cache age cleanup (pacman package cache + user's ~/.cache). One managed
# tmpfiles file + the default age, both editable at runtime with:
#   mykyos cleanup status | set-age | add | run | disable
# tmpfiles.d type 'e' cleans the directory on systemd-tmpfiles-clean.timer,
# which is a static unit active by default (daily) - nothing to enable.
mkdir -p /etc/tmpfiles.d /etc/mykyos
cat > /etc/tmpfiles.d/mykyos-cleanup.conf <<EOL
# Managed by mykyos cleanup (mykyosinstaller): age-based cache pruning.
# Whole /var/cache (pacman pkg cache + ldconfig/fontconfig/man caches - all
# regenerable), not just /var/cache/pacman/pkg.
e /var/cache - - - $CACHE_AGE
e /home/$username/.cache - - - $CACHE_AGE
EOL
cat > /etc/mykyos/cleanup.conf <<EOL
# mykyos cleanup settings
AGE=$CACHE_AGE
EOL

# Performance tuning
print_step "Applying performance tweaks..."
cat << SYSCTL > /etc/sysctl.d/99-performance.conf
# improvements
vm.swappiness = $SWAPPINESS
vm.vfs_cache_pressure = 50
# vm.dirty_ratio/dirty_background_ratio intentionally NOT set here:
# cachyos-settings' 70-cachyos-settings.conf sets byte-based limits
# (dirty_background_bytes=64M, dirty_bytes=256M) and writing the *_ratio
# knobs would zero those out (same kernel state).
kernel.split_lock_mitigate=0

# Optimization: Reduce VM statistic update frequency
vm.stat_interval = 60

# Optimization: Restrict perf event monitoring
kernel.perf_event_paranoid = 3

# Network improvements
net.core.rmem_max = 33554432
net.core.wmem_max = 33554432
net.ipv4.tcp_rmem = 4096 1048576 33554432
net.ipv4.tcp_wmem = 4096 1048576 33554432
net.core.optmem_max = 65536
net.ipv4.tcp_congestion_control = $TCP_CONGESTION_CONTROL
net.core.default_qdisc = fq
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_notsent_lowat = 16384
net.ipv4.tcp_ecn = 1
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_tw_reuse = 1

# Sched bias to throughput and efficiency
kernel.sched_util_clamp_min = 0
kernel.sched_cfs_bandwidth_slice_us = 50000

# File system and app improvements
fs.file-max = 2097152
fs.inotify.max_user_watches = 524288
SYSCTL

# BBR: tcp_bbr (v1) and tcp_bbr3 conflict, load only the installed one
print_step "Setting up $bbr_module (congestion control)..."
mkdir -p /etc/modprobe.d /etc/modules-load.d
rm -f /etc/modprobe.d/tcp_bic.conf
# blacklist must end .conf to load
echo "$bbr_blacklist" > /etc/modprobe.d/blacklist-tcp-bbr.conf
echo "$bbr_module" > /etc/modules-load.d/bbr.conf

# Set up zsh for the user (p10k source line only when the theme was installed)
print_step "Setting up user environment..."
mkdir -p /home/$username/.config
if [ -f /usr/share/zsh-theme-powerlevel10k/powerlevel10k.zsh-theme ]; then
    echo "source /usr/share/zsh-theme-powerlevel10k/powerlevel10k.zsh-theme" >> /home/$username/.zshrc
fi
cat << ZSHRC >> /home/$username/.zshrc
# Basic zsh configuration
setopt autocd
setopt interactive_comments
setopt extended_glob

# History settings
HISTFILE=~/.zsh_history
HISTSIZE=10000
SAVEHIST=10000
setopt appendhistory
setopt hist_ignore_all_dups
setopt hist_ignore_space

# Basic completions
autoload -Uz compinit
compinit
zstyle ':completion:*' menu select
zstyle ':completion:*' matcher-list 'm:{a-zA-Z}={A-Za-z}'

# Key bindings
bindkey -e  # Use emacs key bindings
bindkey '^[[H' beginning-of-line                 # Home key
bindkey '^[[F' end-of-line                       # End key
bindkey '^[[3~' delete-char                      # Delete key
bindkey '^[[A' history-beginning-search-backward # Up arrow
bindkey '^[[B' history-beginning-search-forward  # Down arrow

# Aliases
alias ls='ls --color=auto'
alias ll='ls -la'
alias grep='grep --color=auto'
alias ip='ip -color=auto'
# alias sudo='sudo-rs'
# compdef sudo-rs=sudo

# Add colors to man pages
export LESS_TERMCAP_mb=$'\e[1;32m'
export LESS_TERMCAP_md=$'\e[1;32m'
export LESS_TERMCAP_me=$'\e[0m'
export LESS_TERMCAP_se=$'\e[0m'
export LESS_TERMCAP_so=$'\e[01;33m'
export LESS_TERMCAP_ue=$'\e[0m'
export LESS_TERMCAP_us=$'\e[1;4;31m'
ZSHRC

# Give user.slice higher CPU and IO weight so userspace beats kernel/system tasks
mkdir -p /etc/systemd/system/user.slice.d
cat > /etc/systemd/system/user.slice.d/99-resources.conf <<EOL
[Slice]
CPUWeight=800
IOWeight=800
EOL

# Fix ownership of user home directory and files
echo "Fixing ownership of user home directory..."
chown -R $username:$username /home/$username

localectl set-keymap $KEYMAP
journalctl --vacuum-size=100M 2>/dev/null || true
touch /etc/pacman.d/cachyos-mirrorlist
touch /etc/pacman.d/cachyos-v3-mirrorlist
touch /etc/pacman.d/cachyos-v4-mirrorlist
cachyos-rate-mirrors || echo "Warning: cachyos-rate-mirrors failed (no network?) - continuing."
chmod 644 /etc/pacman.conf
systemctl mask systemd-coredump.service
systemctl mask systemd-coredump.socket
exit 0
EOF
    local chroot_rc=$?
    if [[ "$chroot_rc" -ne 0 ]]; then
        echo "FATAL: chroot configuration failed (rc=$chroot_rc) - see log above."
        return 1
    fi
    # Set passwords via stdin piping (data, not heredoc shell text) so a
    # password containing quotes/backticks/$ cannot inject into a root shell.
    printf '%s:%s\n' root "$root_password" | arch-chroot "$INSTALL_POINT" chpasswd || die "Setting root password failed"
    printf '%s:%s\n' "$username" "$user_password" | arch-chroot "$INSTALL_POINT" chpasswd || die "Setting $username password failed"
    # Belt and braces: chpasswd's exit status is not a reliable user-exists
    # check, so verify the account really ended up in the target passwd.
    arch-chroot "$INSTALL_POINT" id -u "$username" >/dev/null 2>&1 || die "User $username was not created in $INSTALL_POINT/etc/passwd"
    # Set up resolv.conf symlink on target filesystem outside the chroot (avoids arch-chroot bind-mount collision)
    ln -sf /run/systemd/resolve/stub-resolv.conf "$INSTALL_POINT/etc/resolv.conf"
}

configure_zram() {
    print_step "Enabling zram swap..."
    mkdir -p "$INSTALL_POINT/usr/lib/systemd"
    cat > "$INSTALL_POINT/usr/lib/systemd/zram-generator.conf" <<EOL
[zram0]
compression-algorithm = zstd
zram-size = ram
swap-priority = 100
fs-type = swap
EOL
}

sysdboot() {
    resolve_root_ids || return 1
    arch-chroot "$INSTALL_POINT" /bin/bash <<EOF
# Bootloader (bootctl install runs LAST - it is this session's status)
# Create boot entry
mkdir -p /boot/loader/entries
if [ "$encryption" = "yes" ]; then
    cat << EOL > /boot/loader/entries/arch.conf
title   MYKYcorp ($kernel_package)
linux   /vmlinuz-$kernel_package
initrd  /initramfs-$kernel_package.img
options rd.luks.uuid=$LUKS_UUID rd.luks.name=$LUKS_UUID=$CRYPTROOT_NAME root=/dev/mapper/$CRYPTROOT_NAME rw $KERNEL_PARAMS
EOL
else
    cat << EOL > /boot/loader/entries/arch.conf
title   MYKYcorp ($kernel_package)
linux   /vmlinuz-$kernel_package
initrd  /initramfs-$kernel_package.img
options $ROOT_PARAM rw $KERNEL_PARAMS
EOL
fi

cat > /boot/loader/loader.conf <<EOL
timeout 0
console-mode max
editor yes
default @saved
EOL

print_step "Installing bootloader..."
bootctl install
EOF
}

# ============================================================================
# GRUB - one shared implementation, three entry points.
# resolve_root_ids sets LUKS_UUID (LUKS only), ROOT_PARAM (else) - it runs on
# the host where the devices are still visible. grub_run then does the chroot
# work: package install, grub.cfg surgery, grub-install, grub-mkconfig (last -
# the session's exit status is meaningful and checked by the caller).
# ============================================================================
resolve_root_ids() {
    LUKS_UUID=""
    ROOT_PARAM=""
    local rdev
    rdev=$(real_dev "${root_device:-$root_partition}")
    if [ "$encryption" = "yes" ]; then
        LUKS_UUID=$(blkid -s UUID -o value "$rdev")
        [ -n "$LUKS_UUID" ] || { echo "Error: could not determine UUID of LUKS container $root_partition"; return 1; }
    elif [[ "$root_partition" == /dev/md/* || "$root_partition" == md:* ]]; then
        # md arrays have no PARTUUID - use the filesystem UUID
        local root_uuid
        root_uuid=$(blkid -s UUID -o value "$rdev")
        [ -n "$root_uuid" ] || { echo "Error: could not determine UUID of $rdev"; return 1; }
        ROOT_PARAM="root=UUID=$root_uuid"
    else
        # kept (not reformatted) roots have no mapper: fall back to raw partition
        local root_partuuid
        root_partuuid=$(blkid -s PARTUUID -o value "$rdev")
        [ -n "$root_partuuid" ] || { echo "Error: could not determine PARTUUID of $rdev"; return 1; }
        ROOT_PARAM="root=PARTUUID=$root_partuuid"
    fi
    return 0
}

grub_run() { # grub_run KIND TARGET - efi: x86_64-efi/i386-efi, bios: i386-pc
    local kind="$1" target="$2" disk="" d
    resolve_root_ids || return 1

    if [[ "$kind" == "bios" ]]; then
        if [[ "$root_partition" == /dev/md/* || "$root_partition" == md:* ]]; then
            # BIOS boot on md: install to every member disk of the array
            local mdname="${root_partition#md:}" set
            mdname="${mdname#/dev/md/}"
            for set in "${RAIDSETS[@]}"; do
                if [[ "$(cut -d'|' -f1 <<<"$set")" == "$mdname" ]]; then
                    disk=$(cut -d'|' -f3 <<<"$set")
                fi
            done
            if [ -z "$disk" ]; then
                echo "Error: could not find members of $root_partition in RAIDSETS"
                return 1
            fi
        else
            # Resolve the parent disk properly (works for /dev/sda2 and /dev/nvme0n1p1)
            disk=$(lsblk -nro PKNAME "$root_partition" | head -n1)
            if [ -z "$disk" ]; then
                echo "Error: could not resolve parent disk of $root_partition (BIOS GRUB target)"
                return 1
            fi
            disk="/dev/$disk"
        fi
    fi

    arch-chroot "$INSTALL_POINT" /bin/bash <<EOF
    if [ "$kind" = "efi" ]; then
        pacman -S --noconfirm grub efibootmgr os-prober
    else
        pacman -S --noconfirm grub os-prober
    fi
    if [ "$encryption" = "yes" ]; then
        # systemd-based encryption parameter syntax for the sd-encrypt hook
        sed -i "s|^GRUB_CMDLINE_LINUX=.*|GRUB_CMDLINE_LINUX=\"root=/dev/mapper/${CRYPTROOT_NAME} rd.luks.name=${LUKS_UUID}=${CRYPTROOT_NAME} ${KERNEL_PARAMS}\"|" /etc/default/grub
        sed -i 's|^#GRUB_ENABLE_CRYPTODISK=y|GRUB_ENABLE_CRYPTODISK=y|' /etc/default/grub
        # Add cryptodisk modules to preload
        sed -i 's|^GRUB_PRELOAD_MODULES=.*|GRUB_PRELOAD_MODULES="part_gpt part_msdos luks cryptodisk"|' /etc/default/grub
    else
        # For unencrypted systems: PARTUUID, or UUID for md arrays (no PARTUUID)
        sed -i "s|^GRUB_CMDLINE_LINUX=.*|GRUB_CMDLINE_LINUX=\"${ROOT_PARAM} ${KERNEL_PARAMS}\"|" /etc/default/grub
    fi
    sed -i 's|^#GRUB_TIMEOUT=[0-9]\+|GRUB_TIMEOUT=3|' /etc/default/grub
    sed -i 's|^#GRUB_DISABLE_OS_PROBER=false|GRUB_DISABLE_OS_PROBER=false|' /etc/default/grub
    sed -i 's|^GRUB_TIMEOUT_STYLE=hidden|#GRUB_TIMEOUT_STYLE=hidden|' /etc/default/grub
    if [ "$kind" = "efi" ]; then
        grub-install \
          --target="$target" \
          --efi-directory=/boot \
          --bootloader-id=MYKYcorp_GRUB \
          --recheck $grubstate
    else
        for d in ${disk}; do
            grub-install \
              --target="$target" \
              --recheck \
              --boot-directory=/boot \
              \${d}
        done
    fi
    grub-mkconfig -o /boot/grub/grub.cfg
EOF
}

install_grub()      { grub_run efi x86_64-efi; }
install_grubcursed(){ grub_run efi i386-efi; }
install_grub_bios() { grub_run bios i386-pc; }

create_rootfs_archive() {
    print_step "Creating rootfs archive at $archive_output_path..."
    # Ensure the parent directory for the output path exists
    mkdir -p "$(dirname "$archive_output_path")"
    
    # Compress the INSTALL_POINT into the target archive
    # Support common extensions: tar.gz, tar.zst, tar.xz
    if [[ "$archive_output_path" == *.tar.zst ]]; then
        tar --numeric-owner -I 'zstd -T0' -cpf "$archive_output_path" -C "$INSTALL_POINT" .
    elif [[ "$archive_output_path" == *.tar.xz ]]; then
        tar --numeric-owner -I 'xz -T0' -cpf "$archive_output_path" -C "$INSTALL_POINT" .
    else
        # Default to gzip
        tar --numeric-owner -czpf "$archive_output_path" -C "$INSTALL_POINT" .
    fi
}
