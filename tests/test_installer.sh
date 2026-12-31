#!/bin/bash
# Offline harness for mykyosinstaller: stubs the whiptail UI layer and the
# disks, then unit-tests the logic extracted from the two shell files.
# NOTE: functions are extracted by awk ("func() {" up to a column-0 "}") -
# keep closing braces of sourced functions at column 0, inner blocks indented.
ROOT_DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "PASS: $1"; }
bad()  { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
assert_eq() {
    # $1 = expected, $2 = actual; trailing newlines are stripped (log
    # accumulators always end in one).
    if [[ "${1%$'\n'}" == "${2%$'\n'}" ]]; then ok "$3"
    else bad "$3"
        echo "  --- expected ---"; echo "${1%$'\n'}"
        echo "  --- actual ---"; echo "${2%$'\n'}"
    fi
}

extract() { # extract FILE NAME...
    local file="$1"; shift; local name
    for name in "$@"; do
        awk -v fn="$name" '
            BEGIN { f=0 }
            { if (!f && $0 ~ "^"fn"\\(\\)[ \t]*\\{") f=1 }
            f { print }
            f && $0 ~ /^\}$/ { f=0 }
        ' "$file"
    done
}

# ---------- stubs ----------
ui_input()      { INPUT_RESULT="${INPUT_CANNED:-}"; return 0; }
ui_menu()       { MENU_RESULT="${MENU_CANNED:-}"; return 0; }
ui_msg()        { MSG_LOG+="$2"$'\n'; }
ui_password()   { PASSWORD_RESULT="${ANSWER_PASSWORD:-}"; }
ui_yesno()      { [[ "${ANSWER_CANNED:-}" == "yes" ]]; }
ui_yesno_safe() { [[ "${ANSWER_CANNED:-}" == "yes" ]]; }
ask_password()  { printf -v "$2" '%s' "${ANSWER_PASSWORD:-}"; PASSWORD_RESULT="${ANSWER_PASSWORD:-}"; }
print_step()    { :; }
die()           { DIE_LOG+="$*"$'\n'; return 1; }

MOUNT_LOG=""; SWAP_LOG=""; DIE_LOG=""; MSG_LOG=""
# normalized record: "<target>|<source>|<opts>" (opts empty for binds)
mount() {
    local -a args=("$@")
    local i opts=""
    for ((i=0; i<${#args[@]}; i++)); do
        [[ "${args[$i]}" == "-o" ]] && { i=$((i+1)); opts="${args[$i]}"; }
    done
    MOUNT_LOG+="${args[${#args[@]}-1]}|${args[${#args[@]}-2]}|$opts"$'\n'
}
mountpoint() { return 0; }
swapon()     { SWAP_LOG+="$1"$'\n'; }

FAKE_LSBLK_DISKS=""; FAKE_LSBLK_MOUNTS=""
lsblk() {
    case "$*" in
        *"-o MOUNTPOINT"*) printf '%s\n' "${FAKE_LSBLK_MOUNTS:-}" ;;
        *"NAME,SIZE,TYPE"*) printf '%s\n' "${FAKE_LSBLK_DISKS:-}" ;;
        *"PKNAME"*)        printf '%s\n' "${FAKE_PKNAME:-sda}" ;;
        *) return 0 ;;
    esac
    return 0
}
CFDISK_LOG=""
cfdisk() { CFDISK_LOG+="$*"$'\n'; }
CHROOT_CALLS=()
arch-chroot() { CHROOT_CALLS+=("$(cat)"); return 0; }

# format_all instrumentation: cryptsetup records args + the exact stdin bytes
# it would have keyed with; everything else that touches disks is a no-op.
# NOTE: files, not variables - cryptsetup runs in the left side of a pipeline
# (printf | cryptsetup), so variable writes would be lost in the subshell.
CRYPT_STDIN_LOG=""; CRYPT_ARGS_LOG=""
cryptsetup() {
    local a
    for a in "$@"; do printf '%s ' "$a" >> "$CRYPT_ARGS_LOG"; done
    printf '\n' >> "$CRYPT_ARGS_LOG"
    cat >> "$CRYPT_STDIN_LOG"
    return 0
}
prepare_partition() { :; }
create_raid_arrays() { :; }
mkfs.ext4()  { :; }
mkfs.btrfs() { :; }
mkfs.f2fs()  { :; }
mkfs.fat()   { :; }
mkswap()     { :; }
wipefs()     { :; }
udevadm()    { :; }
sync()       { :; }
blockdev()   { echo 104857600; }

# blkid -s UUID -o value <dev>
# fake device table: sda2 root (plain or LUKS-opened as /dev/mapper/mykyos),
# sdb1 LUKS container whose opened mapper is crypt-home, sdc1 plain swap.
blkid() {
    local want="" dev="" i
    local -a args=("$@")
    for ((i=0; i<${#args[@]}; i++)); do
        case "${args[$i]}" in
            -s) i=$((i+1)); want="${args[$i]}" ;;
            -o) i=$((i+1)) ;;
            *) dev="${args[$i]}" ;;
        esac
    done
    case "$want:$dev" in
        UUID:/dev/sda2|UUID:/dev/mapper/mykyos) echo "UUID_ROOT" ;;
        UUID:/dev/sdb1)                         echo "UUID_LUKS_HOME" ;;
        UUID:/dev/mapper/crypt-home)            echo "UUID_HOME_FS" ;;
        UUID:/dev/sdc1)                         echo "UUID_SWAP" ;;
        PARTUUID:/dev/sda2)                     echo "PARTUUID_SDA2" ;;
        UUID:/dev/md/md0)                       echo "UUID_MD0" ;;
    esac
    return 0
}
mdadm() { :; }

# constants the runtime file expects
BTRFS_MOUNT_OPTIONS="autodefrag,noatime,compress=zstd:3,space_cache=v2,ssd,discard=async"
BTRFS_MOUNT_OPTIONS_HDD="autodefrag,noatime,compress=zstd:3,space_cache=v2"
F2FS_MOUNT_OPTIONS="defaults,noatime"
F2FS_FORMAT_FEATURES="extra_attr"
EXT4_MOUNT_OPTIONS="noatime,commit=60,barrier=0"
TIMEZONE="Europe/Prague"; LOCALE="en_US.UTF-8"; KEYMAP="cz-qwertz"
SWAPPINESS="100"; KERNEL_PARAMS=""; TCP_CONGESTION_CONTROL=bbr3
CACHE_AGE="7d"
INSTALL_POINT=""
MOUNTS=(); RAIDSETS=(); RAID_COUNT=0
root_device=""; root_partition=""; encryption="no"; filesystem="ext4"
CRYPTROOT_NAME="mykyos"; KEYFILE_DIR=""

# ---------- load code under test ----------
eval "$(extract "$ROOT_DIR/mykyosinstaller.sh" primary_of snap_raid_count plan_save plan_load validate_hostname validate_username validate_plan cfdisk_disks run_cfdisk has_swap_partition)"
eval "$(extract "$ROOT_DIR/archinstallfunctions.sh" real_dev crypt_name root_is_encrypted mount_opts_for mount_one mount_all generate_fstab format_all resolve_root_ids)"

# =============================== tests ===============================

# --- validators ---
validate_hostname "mykyos-1" && ok "hostname ok1" || bad "hostname ok1"
validate_hostname "a" && ok "hostname ok2" || bad "hostname ok2"
! validate_hostname "-bad" && ok "hostname rejects leading dash" || bad "hostname rejects leading dash"
! validate_hostname "has space" && ok "hostname rejects space" || bad "hostname rejects space"
! validate_hostname "a$(printf '%.0sx' {1..70})" && ok "hostname rejects >63 chars" || bad "hostname rejects >63 chars"
validate_username "user_1" && ok "username ok1" || bad "username ok1"
validate_username "_a" && ok "username ok2" || bad "username ok2"
! validate_username "9bad" && ok "username rejects leading digit" || bad "username rejects leading digit"
! validate_username "" && ok "username rejects empty" || bad "username rejects empty"
! validate_username "root" && ok "username rejects root" || bad "username rejects root"
validate_username "u" && ok "username single char passes" || bad "username single char passes"

# --- snap_raid_count: counter must land above any existing md name ---
RAIDSETS=("md3|1|/dev/sda /dev/sdb" "md7|5|/dev/sdc /dev/sdd /dev/sde")
RAID_COUNT=1
snap_raid_count
assert_eq "8" "$RAID_COUNT" "snap_raid_count lands on max md name + 1"
RAIDSETS=()

# --- plan save/load round trip ---
MOUNTS=("/dev/sda2|/|ext4|yes|no" "/dev/sdb1|/home|btrfs|yes|no" "/dev/sdb1|/var|inherit|no|no")
RAIDSETS=("md0|1|/dev/sdd /dev/sde")
RAID_COUNT=1
TFILE=/tmp/mky-test-plan.$$
INPUT_CANNED="$TFILE"; ANSWER_CANNED="yes"; MSG_LOG=""
plan_save
[[ -f $TFILE ]] && ok "plan_save writes file" || bad "plan_save writes file"
[[ "$MSG_LOG" == *"Plan saved"* ]] && ok "plan_save reports success" || bad "plan_save reports success ($MSG_LOG)"
S_MOUNTS=("${MOUNTS[@]}"); S_RAIDSETS=("${RAIDSETS[@]}")
MOUNTS=(); RAIDSETS=(); RAID_COUNT=0
plan_load
assert_eq "$(printf '%s\n' "${S_MOUNTS[@]}")" "$(printf '%s\n' "${MOUNTS[@]}")" "plan_load restores mounts"
assert_eq "$(printf '%s\n' "${S_RAIDSETS[@]}")" "$(printf '%s\n' "${RAIDSETS[@]}")" "plan_load restores raid sets"
assert_eq "1" "$RAID_COUNT" "snap after load keeps counter at max (md0 only)"
assert_eq "/dev/sda2" "$(cut -d'|' -f1 <<<"${MOUNTS[0]}")" "plan_load field order sanity"
rm -f "$TFILE"

# --- plan_load refuses malformed lines, keeps plan intact ---
echo "garbage-no-dev|/|ext4|yes|no" > "$TFILE"
MSG_LOG=""; MOUNTS=("/dev/sda2|/|ext4|yes|no"); RAIDSETS=()
INPUT_CANNED="$TFILE"
plan_load
[[ "$MSG_LOG" == *"Unrecognized line"* ]] && ok "plan_load rejects garbage" || bad "plan_load rejects garbage ($MSG_LOG)"
assert_eq "/dev/sda2" "$(cut -d'|' -f1 <<<"${MOUNTS[0]}")" "plan kept intact on garbage"
rm -f "$TFILE"

# --- validate_plan: exactly one root required ---
RAIDSETS=()
MOUNTS=("/dev/sda2|/|ext4|yes|no" "/dev/sdb1|/home|ext4|yes|no")
MSG_LOG=""
validate_plan && ok "validate_plan ok with one root" || bad "validate_plan ok with one root ($MSG_LOG)"
MOUNTS=("/dev/sdb1|/home|ext4|yes|no")
validate_plan && bad "validate_plan rejects zero roots" || ok "validate_plan rejects zero roots"
# bind with dangling primary rejected
MOUNTS=("/dev/sda2|/|ext4|yes|no" "/dev/sdb1|/var|inherit|no|no")
validate_plan && bad "validate_plan rejects dangling bind" || ok "validate_plan rejects dangling bind"

# --- mount_one: bind resolution through primary_of ---
MOUNTS=("/dev/sda2|/|ext4|yes|no" "/dev/sdb1|/home|ext4|no|no" "/dev/sdb1|/srv/docker|inherit|no|no")
INSTALL_POINT=$(mktemp -d)
mkdir -p "$INSTALL_POINT/home"
MOUNT_LOG=""
mount_one "/dev/sdb1" "/srv/docker" "inherit"
assert_eq "$INSTALL_POINT/srv/docker|$INSTALL_POINT/home/srv/docker|" "$MOUNT_LOG" "mount_one bind mounts primary subdir"
rm -rf "$INSTALL_POINT"

# --- mount_all: kept (unformatted) root falls back to raw device + LUKS mapper ---
MOUNTS=("/dev/sda2|/|ext4|no|no" "/dev/sdb1|/home|btrfs|yes|yes" "/dev/sdb1|/var|inherit|no|no" "/dev/sdc1|swap|swap|yes|no")
RAIDSETS=()
root_device=""; root_partition="/dev/sda2"; encryption="no"
INSTALL_POINT=$(mktemp -d)
MOUNT_LOG=""; SWAP_LOG=""
mount_all
EXPECTED="$INSTALL_POINT/|/dev/sda2|noatime,commit=60,barrier=0
$INSTALL_POINT/home|/dev/mapper/crypt-home|autodefrag,noatime,compress=zstd:3,space_cache=v2,ssd,discard=async
$INSTALL_POINT/var|$INSTALL_POINT/home/var|"
assert_eq "$EXPECTED" "$MOUNT_LOG" "mount_all order: raw-kept root, LUKS mapper, bind"
assert_eq "/dev/sdc1" "$SWAP_LOG" "mount_all activates swap"
rm -rf "$INSTALL_POINT"

# --- generate_fstab: order + LUKS policy (plaintext root) ---
INSTALL_POINT=$(mktemp -d)
MOUNTS=("/dev/sda2|/|ext4|yes|no" "/dev/sdb1|/home|btrfs|yes|yes" "/dev/sdb1|/var|inherit|no|no" "/dev/sdc1|swap|swap|yes|no")
RAIDSETS=()
root_device=""; root_partition="/dev/sda2"; encryption="no"
generate_fstab
FSTAB=$(cat "$INSTALL_POINT/etc/fstab")
EXPECTED="UUID=UUID_ROOT  /  ext4  noatime,commit=60,barrier=0,defaults  0  1
/dev/mapper/crypt-home  /home  btrfs  autodefrag,noatime,compress=zstd:3,space_cache=v2,ssd,discard=async,defaults  0  0
/home/var  /var  none  bind  0  0
UUID=UUID_SWAP  none  swap  sw  0  0"
assert_eq "$EXPECTED" "$FSTAB" "generate_fstab line order/content"
CRYPTTAB=$(cat "$INSTALL_POINT/etc/crypttab")
assert_eq "# <name>  <LUKS UUID>  <keyfile>  <options>
crypt-home  UUID=UUID_LUKS_HOME  -  luks,discard" "$CRYPTTAB" "crypttab: no keyfile when root is plaintext"
rm -rf "$INSTALL_POINT"

# --- generate_fstab: LUKS root (mapper UUID) + keyfile policy (encrypted root) ---
INSTALL_POINT=$(mktemp -d)
MOUNTS=("/dev/sda2|/|ext4|yes|yes" "/dev/sdb1|/home|btrfs|yes|yes")
RAIDSETS=()
root_device="/dev/mapper/mykyos"; root_partition="/dev/sda2"; encryption="yes"
generate_fstab
FSTAB=$(cat "$INSTALL_POINT/etc/fstab")
EXPECTED="UUID=UUID_ROOT  /  ext4  noatime,commit=60,barrier=0,defaults  0  1
/dev/mapper/crypt-home  /home  btrfs  autodefrag,noatime,compress=zstd:3,space_cache=v2,ssd,discard=async,defaults  0  0"
assert_eq "$EXPECTED" "$FSTAB" "generate_fstab with LUKS root (uuid of mapper)"
CRYPTTAB=$(cat "$INSTALL_POINT/etc/crypttab")
assert_eq "# <name>  <LUKS UUID>  <keyfile>  <options>
crypt-home  UUID=UUID_LUKS_HOME  /etc/cryptsetup-keys.d/crypt-home.key  luks,discard" "$CRYPTTAB" "crypttab: keyfile when root is encrypted"
rm -rf "$INSTALL_POINT"

# --- format_all: LUKS key material must NOT carry a trailing newline ---
# (a herestring/echo adds \n and --key-file=- takes stdin bytes literally,
#  so the boot prompt - which strips the newline - could never unlock it)
CRYPT_STDIN_LOG=$(mktemp); CRYPT_ARGS_LOG=$(mktemp)
MOUNTS=("/dev/sda2|/|ext4|yes|yes")
RAIDSETS=()
root_device=""; root_partition="/dev/sda2"; encryption="yes"; filesystem="ext4"
ANSWER_PASSWORD="secret"
format_all
assert_eq "12" "$(wc -c < "$CRYPT_STDIN_LOG")" "format_all pipes passphrase without trailing newline (2x6 bytes)"
assert_eq "0" "$(wc -l < "$CRYPT_STDIN_LOG")" "format_all stdin to cryptsetup has zero newline bytes"
ARGS=$(cat "$CRYPT_ARGS_LOG")
[[ "$ARGS" == luksFormat* && "$ARGS" == *"open /dev/sda2 mykyos --key-file=- "* ]] \
    && ok "format_all: luksFormat + open with expected args" \
    || bad "format_all: unexpected cryptsetup args ($ARGS)"
rm -f "$CRYPT_STDIN_LOG" "$CRYPT_ARGS_LOG"

# --- resolve_root_ids: kept (never formatted) RAID root ---
# planner stores md:md0, format_all only rewrites it when formatting, so
# both spellings must resolve to the filesystem UUID (md has no PARTUUID)
MOUNTS=(); RAIDSETS=(); encryption="no"
root_partition="/dev/md/md0"; root_device=""
resolve_root_ids
assert_eq "root=UUID=UUID_MD0" "$ROOT_PARAM" "resolve_root_ids: /dev/md/md0 root uses fs UUID"
root_partition="md:md0"; root_device=""
resolve_root_ids
assert_eq "root=UUID=UUID_MD0" "$ROOT_PARAM" "resolve_root_ids: md:md0 spelling also resolves"

# --- install_base_system: adpackages reach mini/none, microcode, pico base ---
eval "$(extract "$ROOT_DIR/archinstallfunctions.sh" install_base_system)"
pacstrap() { PACSTRAP_LOG="$*"; }
run_base() { # run_base <desktop> [kernel]
    desktop_environment="$1"; kernel_package="${2:-linux-cachyos}"
    pacman_config="-C ./pacmanconf/cachyV2.conf"; adpackages="vim htop"
    MOUNTS=("/dev/sda2|/|ext4|yes|no"); RAIDSETS=(); filesystem="ext4"; encryption="no"
    enable_zram="no"; INSTALL_POINT="/tmp/x"
    PACSTRAP_LOG=""; install_base_system
}
run_base mini
[[ " $PACSTRAP_LOG " == *" vim htop "* ]] && ok "mini keeps adpackages" || bad "mini drops adpackages ($PACSTRAP_LOG)"
run_base none
[[ " $PACSTRAP_LOG " == *" vim htop "* ]] && ok "none keeps adpackages" || bad "none drops adpackages ($PACSTRAP_LOG)"
run_base pico
[[ " $PACSTRAP_LOG " == *" base "* ]] && ok "pico includes base" || bad "pico missing base ($PACSTRAP_LOG)"
if grep -qm1 'vendor_id' /proc/cpuinfo; then
    if [[ "$PACSTRAP_LOG" == *intel-ucode* || "$PACSTRAP_LOG" == *amd-ucode* ]]; then
        ok "microcode package matches CPU vendor"
    else
        bad "microcode package missing ($PACSTRAP_LOG)"
    fi
fi

# --- create_raid_arrays: keep (fmt=no) assembles instead of wiping members ---
eval "$(extract "$ROOT_DIR/archinstallfunctions.sh" create_raid_arrays)"
MDADM_LOG=""
mdadm() {
    MDADM_LOG+="$*"$'\n'
    [[ "$1" == "--assemble" ]] && return "${MDADM_ASSEMBLE_RC:-0}"
    return 0
}
wipefs() { WIPEFS_LOG+="$*"$'\n'; }
WIPEFS_LOG=""
RAIDSETS=("md0|1|/dev/sdd /dev/sde")
MOUNTS=("/dev/sda2|/|ext4|yes|no" "md:md0|/home|btrfs|no|no")
MDADM_LOG=""; MDADM_ASSEMBLE_RC=0; create_raid_arrays
[[ "$MDADM_LOG" == "--assemble"* ]] && ok "create_raid_arrays: keep -> assemble" || bad "create_raid_arrays: keep did not assemble ($MDADM_LOG)"
[[ -z "$WIPEFS_LOG" ]] && ok "create_raid_arrays: keep path wipes nothing" || bad "create_raid_arrays: keep path wiped members ($WIPEFS_LOG)"
MDADM_LOG=""; MDADM_ASSEMBLE_RC=1; create_raid_arrays && bad "create_raid_arrays: failed assemble must fail" || ok "create_raid_arrays: failed assemble returns 1"
MOUNTS=("/dev/sda2|/|ext4|yes|no" "md:md0|/home|btrfs|yes|no")
MDADM_LOG=""; WIPEFS_LOG=""; MDADM_ASSEMBLE_RC=0; create_raid_arrays
[[ "$MDADM_LOG" == "--create"* && "$WIPEFS_LOG" == *"/dev/sdd"* ]] && ok "create_raid_arrays: format -> create + wipe" || bad "create_raid_arrays: format path wrong ($MDADM_LOG / $WIPEFS_LOG)"

# --- grep guard: no herestring-quoted key-file left in the installer ---
if grep -rn 'key-file=- <<<' "$ROOT_DIR"/archinstallfunctions.sh "$ROOT_DIR"/mykyosinstaller.sh >/dev/null 2>&1; then
    bad "herestring LUKS key still present"
else
    ok "no herestring key-file=- left"
fi

# --- swap strategy: zram when no swap partition, zswap when swap present ---
MOUNTS=("/dev/sda2|/|ext4|yes|no" "/dev/sdb1|/home|btrfs|yes|no")
has_swap_partition && bad "has_swap_partition: no swap in plan -> should be false" || ok "has_swap_partition: no swap in plan -> false"
MOUNTS=("/dev/sda2|/|ext4|yes|no" "/dev/sda3|swap|swap|yes|no")
has_swap_partition && ok "has_swap_partition: swap in plan -> true" || bad "has_swap_partition: swap in plan missed"
MOUNTS=()
! grep -q 'Enable zram swap' "$ROOT_DIR/mykyosinstaller.sh" && ok "installer: no manual zram question anymore" || bad "installer: zram question still there"
grep -q 'zswap.enabled=1' "$ROOT_DIR/mykyosinstaller.sh" && ok "installer: zswap.enabled=1 added for swap-partition installs" || bad "installer: zswap.enabled=1 missing"
grep -q 'swap_mode=' "$ROOT_DIR/mykyosinstaller.sh" && ok "installer: swap strategy set automatically" || bad "installer: swap strategy code missing"

# --- cfdisk support in the disk planner ---
FAKE_LSBLK_DISKS="sda 465.8G disk
sda1 465.8G part
loop0 1.2G loop
sr0 1024M rom
zram0 4G disk
nvme0n1 953.9G disk"
assert_eq "/dev/sda 465.8G disk
/dev/nvme0n1 953.9G disk" "$(cfdisk_disks)" "cfdisk_disks: only whole disks (no loop/sr/zram/part)"

CFDISK_LOG=""; MSG_LOG=""; MENU_CANNED="/dev/sda"; ANSWER_CANNED=""; FAKE_LSBLK_MOUNTS=""
run_cfdisk
assert_eq "/dev/sda" "$(printf '%s' "$CFDISK_LOG")" "run_cfdisk: opens cfdisk on the chosen disk"

CFDISK_LOG=""; ANSWER_CANNED="no"; FAKE_LSBLK_MOUNTS="/run/media/myky/twink"
run_cfdisk
assert_eq "" "$(printf '%s' "$CFDISK_LOG")" "run_cfdisk: mounted disk refused by default (live media protection)"
CFDISK_LOG=""; ANSWER_CANNED="yes"
run_cfdisk
assert_eq "/dev/sda" "$(printf '%s' "$CFDISK_LOG")" "run_cfdisk: mounted disk allowed after explicit yes"
FAKE_LSBLK_MOUNTS=""; ANSWER_CANNED=""

FAKE_LSBLK_DISKS=""; CFDISK_LOG=""; MSG_LOG=""
run_cfdisk
assert_eq "" "$(printf '%s' "$CFDISK_LOG")" "run_cfdisk: no disks -> cfdisk not started"
[[ "$MSG_LOG" == *"No whole disks"* ]] && ok "run_cfdisk: reports no disks" || bad "run_cfdisk: silent on no disks ($MSG_LOG)"
FAKE_LSBLK_DISKS="sda 465.8G disk"

# --- searchable pickers: locale/keymap candidates + search_pick (whiptail path) ---
SFILE=/tmp/mky-test-supported.$$
printf 'cs_CZ.UTF-8 UTF-8\ncs_CZ ISO-8859-2\nde_DE.UTF-8 UTF-8\nde_DE ISO-8859-1\nen_US.UTF-8 UTF-8\n' > "$SFILE"
LOCALE_SUPPORTED="$SFILE"
export MYKYOS_NO_FZF=1
eval "$(extract "$ROOT_DIR/mykyosinstaller.sh" search_pick locale_candidates keymap_candidates)"
assert_eq "cs_CZ.UTF-8
de_DE.UTF-8
en_US.UTF-8" "$(locale_candidates)" "locale_candidates: only UTF-8 entries, sorted"
rm -f "$SFILE"

# single match after filter -> returned straight away, menu not used
OUT=$(printf 'cs_CZ.UTF-8\nen_US.UTF-8\n' | INPUT_CANNED="cs" MENU_CANNED="SHOULD_NOT_BE_USED" search_pick "Locale" "System locale" "")
assert_eq "cs_CZ.UTF-8" "$OUT" "search_pick: unique filter match returned without menu"
# several matches -> ui_menu picks among them
OUT=$(printf 'en_GB.UTF-8\nen_US.UTF-8\n' | INPUT_CANNED="en" MENU_CANNED="en_GB.UTF-8" search_pick "Locale" "System locale" "")
assert_eq "en_GB.UTF-8" "$OUT" "search_pick: filtered list goes to the menu"
# empty filter lists everything
OUT=$(printf 'de_DE.UTF-8\nen_US.UTF-8\n' | INPUT_CANNED="" MENU_CANNED="en_US.UTF-8" search_pick "Locale" "System locale" "")
assert_eq "en_US.UTF-8" "$OUT" "search_pick: empty filter lists all candidates"
# no candidates -> failure
OUT=$(printf '' | search_pick "Locale" "System locale" "" 2>/dev/null; echo "rc=$?")
assert_eq "rc=1" "$OUT" "search_pick: no candidates fails"
# cancel at the filter prompt -> failure
OUT=$( ( ui_input() { return 1; }; printf 'a\nb\n' | search_pick "T" "P" ""; echo "rc=$?" ) )
assert_eq "rc=1" "$OUT" "search_pick: cancel at filter prompt fails"
# keymap candidates sorted from localectl
OUT=$( ( localectl() { printf 'us\ncz-qwerty\ncz-qwertz\n'; }; keymap_candidates ) )
assert_eq "cz-qwerty
cz-qwertz
us" "$OUT" "keymap_candidates: sorted localectl keymaps"
unset MYKYOS_NO_FZF

# --- ui_menu: focus starts in the list (--default-item = first tag) ---
# (real ui_menu extracted last: it replaces the ui_menu stub from here on)
WFILE=/tmp/mky-test-whiptail.$$
whiptail() { printf '%s\n' "$*" > "$WFILE"; printf 'alpha\n' >&2; return 0; }
eval "$(extract "$ROOT_DIR/mykyosinstaller.sh" ui_menu)"
MENU_RESULT=""
ui_menu "MyTitle" "MyPrompt" "alpha" "first entry" "beta" "second entry"
assert_eq "--title MyTitle --default-item alpha --menu MyPrompt 10 78 2 alpha first entry beta second entry" "$(cat "$WFILE")" "ui_menu: --default-item points at first tag, no --scrolltext"
assert_eq "alpha" "$MENU_RESULT" "ui_menu: captures the chosen tag"
[[ "$(cat "$WFILE")" != *--scrolltext* ]] && ok "ui_menu: --scrolltext absent (scrollbar no longer steals focus)" || bad "ui_menu: --scrolltext present"

# --- ui_msg: no --scrolltext, box height follows the message ---
eval "$(extract "$ROOT_DIR/mykyosinstaller.sh" ui_msg ui_text_height ui_yesno ui_yesno_safe)"
whiptail() { printf '%s\n' "$*" > "$WFILE"; return 0; }
ui_msg "MyTitle" $'line one\nline two\nline three'
assert_eq "$(printf '%s' "--title MyTitle --msgbox " ; printf '%s' $'line one\nline two\nline three'; printf '%s' " 9 80")" "$(cat "$WFILE")" "ui_msg: short message -> height 9, --msgbox, no --scrolltext"
ui_msg "MyTitle" $'l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nl10\nl11\nl12\nl13'
assert_eq "19" "$(awk 'END { print $(NF-1) }' "$WFILE")" "ui_msg: 13-line message -> height 19 (lines+6)"

# --- ui_text_height: covers wrapped text (fixes clipped confirm/msg text) ---
assert_eq "9" "$(ui_text_height "one line" 80)" "ui_text_height: single line floors at 9"
CONFIRM_TEXT_T="Proceed with installation?

This will FORMAT the partitions marked FORMAT above. Everything on them is destroyed."
assert_eq "10" "$(ui_text_height "$CONFIRM_TEXT_T" 70)" "ui_text_height: 4 wrapped lines at 66 cols -> 10 rows (not clipped)"
assert_eq "10" "$(ui_text_height "$(printf 'x%.0s' {1..200})" 70)" "ui_text_height: 200-char single line folded to 4 lines -> 10"

# --- ui_yesno / ui_yesno_safe: height follows the message, safe defaults No ---
ui_yesno "Confirm" "$CONFIRM_TEXT_T"
assert_eq "10 70" "$(awk 'END { print $(NF-1), $NF }' "$WFILE")" "ui_yesno: confirm box gets height 10 width 70"
[[ "$(cat "$WFILE")" == *"--yesno "* && "$(cat "$WFILE")" != *--defaultno* ]] && ok "ui_yesno: plain yesno, no --defaultno" || bad "ui_yesno: wrong flags"
ui_yesno_safe "Confirm" "$CONFIRM_TEXT_T"
[[ "$(cat "$WFILE")" == *"--yesno --defaultno"* ]] && ok "ui_yesno_safe: --defaultno present" || bad "ui_yesno_safe: missing --defaultno"
rm -f "$WFILE"

# the destructive confirm + cancel prompt + uarch warning ask with No as default
grep -q 'ui_yesno "Confirm"' "$ROOT_DIR/mykyosinstaller.sh" && bad "Confirm still defaults to Yes" || ok "final Confirm uses safe default (No)"
grep -q 'ui_yesno "Pacman"' "$ROOT_DIR/mykyosinstaller.sh" && bad "uarch warning still defaults to Yes" || ok "uarch warning uses safe default (No)"
grep -q 'ui_yesno "Disk planner" "Cancel installation?"' "$ROOT_DIR/mykyosinstaller.sh" && bad "Cancel prompt still defaults to Yes" || ok "Cancel prompt uses safe default (No)"

# --- grub_run BIOS: inner ${d} must survive OUTER heredoc expansion ---
eval "$(extract "$ROOT_DIR/archinstallfunctions.sh" grub_run)"
CHROOT_CALLS=(); FAKE_PKNAME="sda"
MOUNTS=(); RAIDSETS=(); encryption="no"; root_partition="/dev/sda2"; root_device=""
INSTALL_POINT=$(mktemp -d); grubstate=""; KERNEL_PARAMS="testparams"
grub_run bios i386-pc
BODY="${CHROOT_CALLS[0]:-}"
[[ "$BODY" == *'for d in /dev/sda; do'* ]] && ok "grub_run bios: loops over parent disk /dev/sda" || bad "grub_run bios: disk missing from loop"
[[ "$BODY" == *'${d}'* ]] && ok 'grub_run bios: ${d} left for the chroot shell' || bad 'grub_run bios: ${d} was eaten by outer expansion (grub-install gets no device)'
[[ "$BODY" == *'--target="i386-pc"'* ]] && ok "grub_run bios: target propagated" || bad "grub_run bios: target missing"

# --- chroot heredoc: inner vars (\$USERSHELL, \$1) must not be eaten by the outer shell ---
eval "$(extract "$ROOT_DIR/archinstallfunctions.sh" chroot_into_system)"
MOUNTS=("/dev/sda2|/|ext4|yes|no"); RAIDSETS=(); INSTALL_MODE=partitions
INSTALL_POINT=$(mktemp -d); mkdir -p "$INSTALL_POINT/etc" "$INSTALL_POINT/usr/lib/modules"
encryption="no"; filesystem=ext4; root_partition="/dev/sda2"; root_device=""
HOSTNAME=testhost; TIMEZONE=Europe/Prague; LOCALE=en_US.UTF-8; KEYMAP=us
username=testuser; root_password=rootpw; user_password=userpw
SWAPPINESS=100; TCP_CONGESTION_CONTROL=bbr3
CHROOT_CALLS=()
chroot_into_system
BODY="${CHROOT_CALLS[0]:-}"
[[ "$BODY" == *'useradd -m -G wheel -s $USERSHELL testuser'* ]] && ok 'chroot: useradd keeps $USERSHELL for the inner shell' || bad 'chroot: $USERSHELL eaten by outer expansion'
[[ "$BODY" == *'FATAL: useradd testuser failed'* ]] && ok 'chroot: useradd failure aborts the chroot (FATAL)' || bad 'chroot: useradd failure is silent'
grep -q 'id -u "$username" >/dev/null 2>&1 || die "User $username was not created' "$ROOT_DIR/archinstallfunctions.sh" && ok 'chroot_into_system: verifies the user exists after chroot' || bad 'chroot_into_system: no user-exists check'
[[ "$BODY" == *'=> $1'* ]] && ok 'chroot: inner print_step keeps $1' || bad 'chroot: inner print_step $1 eaten'
[[ "$BODY" == *'e /var/cache - - - 7d'* ]] && ok 'chroot: tmpfiles age rule written for /var/cache (7d)' || bad 'chroot: /var/cache age rule missing'
[[ "$BODY" == *'e /home/testuser/.cache - - - 7d'* ]] && ok 'chroot: tmpfiles age rule written for ~/.cache (7d)' || bad 'chroot: ~/.cache age rule missing'
[[ "$BODY" == *'/etc/tmpfiles.d/mykyos-cleanup.conf'* ]] && ok 'chroot: single managed tmpfiles file (mykyos-cleanup.conf)' || bad 'chroot: mykyos-cleanup.conf missing'
[[ "$BODY" == *'AGE=7d'* ]] && ok 'chroot: cleanup settings AGE=7d written' || bad 'chroot: /etc/mykyos/cleanup.conf AGE missing'

# --- udev rules: non-rotational family default = mq-deadline + 64KB; kingston only un-rotates ---
RULES="$ROOT_DIR/cachyos-settings/usr/lib/udev/rules.d"
IOS="$RULES/60-ioschedulers.rules"
K55="$RULES/55-kingston-dt100.rules"
[[ "$(grep -c 'ATTR{queue/scheduler}="mq-deadline", ATTR{queue/read_ahead_kb}="64"' "$IOS")" -ge 2 ]] \
    && ok "ioschedulers: mq-deadline + 64KB readahead rules present (sd/vd/mmcblk and nvme)" \
    || bad "ioschedulers: mq-deadline + 64KB rules missing"
grep -q 'KERNEL=="dm-\*|md\*|loop\*"' "$IOS" && grep -q 'ATTR{queue/read_ahead_kb}="64"' "$IOS" \
    && ok "ioschedulers: dm/md/loop get readahead 64" || bad "ioschedulers: dm/md/loop readahead missing"
! grep -q 'scheduler}="none"' "$IOS" && ok "ioschedulers: no scheduler=none left (nvme -> mq-deadline)" || bad "ioschedulers: scheduler=none still present"
[[ -f "$K55" && ! -e "$RULES/99-kingston-dt100.rules" ]] && ok "kingston rule renamed 55- (runs before 60-ioschedulers)" || bad "kingston rule file wrong"
grep -q 'ATTR{queue/rotational}="0"' "$K55" && ok "kingston rule: marks device non-rotational" || bad "kingston rule: rotational fix missing"
! grep -v '^[[:space:]]*#' "$K55" | grep -qE 'scheduler|read_ahead|max_sectors|nr_requests' && ok "kingston rule: nothing but rotational (generic rules do the rest)" || bad "kingston rule: still sets other attrs"

echo
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
