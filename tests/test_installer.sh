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
ask_password()  { printf -v "$2" '%s' "${ANSWER_PASSWORD:-}"; }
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
INSTALL_POINT=""
MOUNTS=(); RAIDSETS=(); RAID_COUNT=0
root_device=""; root_partition=""; encryption="no"; filesystem="ext4"
CRYPTROOT_NAME="mykyos"; KEYFILE_DIR=""

# ---------- load code under test ----------
eval "$(extract "$ROOT_DIR/mykyosinstaller.sh" primary_of snap_raid_count plan_save plan_load validate_hostname validate_username validate_plan)"
eval "$(extract "$ROOT_DIR/archinstallfunctions.sh" real_dev crypt_name root_is_encrypted mount_opts_for mount_one mount_all generate_fstab)"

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

echo
echo "PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
